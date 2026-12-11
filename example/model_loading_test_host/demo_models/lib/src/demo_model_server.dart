/// A local HTTP server for the demo model files (`dart:io`, pure Dart).
///
/// `dart run tool/serve_models.dart` runs it for `download_models` and for
/// the web integration test; the native integration test starts it inside
/// the app. The first path segment chooses how a host behaves:
///
/// - `/primary/<file>`, `/mirror/<file>`: the right bytes. A request with
///   `Range: bytes=n-` gets the rest of the file (206).
/// - `/missing/<file>`: 404.
/// - `/corrupt/<file>`: wrong bytes of the right length.
/// - `/flaky/<file>`: 503 for the first two requests of a file, then the
///   right bytes.
/// - `/nocors/<file>`: the right bytes without CORS headers (a browser
///   refuses them).
/// - `/cutonce/<file>`: like primary, but the first request of a file is
///   cut halfway through the body, [DemoModelServer.cutDelay] after its
///   last bytes.
/// - `/cutalways/<file>`: every request is cut right after its headers.
/// - `/unpaced/<file>`: like primary, but never slowed down to
///   [DemoModelServer.realBytesPerSecond].
/// - `/requests`: the number of file requests per path, as JSON.
/// - `/ranges`: the `Range` header of every file request per path, `-` for
///   none, as JSON.
/// - `/sent`: the body bytes sent per path, as JSON.
/// - `/reset`: forgets the counts and the flaky and cut state.
/// - `/health`: `ok`.
/// - `/shutdown`: stops the server (how a script ends the one it started).
///
/// Besides the manifest's files, every host serves `synthetic_<size>.bin`
/// ([syntheticModelBytes]) and, when the server was given a
/// [DemoModelServer.realModel], that file under its own name, read from
/// disk in chunks, at most [DemoModelServer.realBytesPerSecond] when set.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'demo_model_bytes.dart';
import 'demo_model_manifest.dart';

/// The bytes of `synthetic_<size>.bin`: [demoModelBytes] of that name.
Uint8List syntheticModelBytes(int size) =>
    demoModelBytes('synthetic_$size.bin', size);

/// The size of a `synthetic_<size>.bin` name, or null.
int? syntheticModelSize(String name) {
  final match = RegExp(r'^synthetic_(\d+)\.bin$').firstMatch(name);
  return match == null ? null : int.parse(match.group(1)!);
}

/// The demo model server.
class DemoModelServer {
  DemoModelServer._(this._server, this.realModel, this.realBytesPerSecond) {
    _server.listen((request) {
      _handle(request).catchError((Object _) {});
    });
  }

  /// Starts the server on the loopback interface, also serving
  /// [realModel] when given, at most [realBytesPerSecond] per request.
  static Future<DemoModelServer> start({
    int port = demoModelPort,
    File? realModel,
    int? realBytesPerSecond,
  }) async => DemoModelServer._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, port),
    realModel,
    realBytesPerSecond,
  );

  final HttpServer _server;

  /// A file on disk the hosts also serve, under its own name.
  final File? realModel;

  /// The most bytes per second one request of [realModel] gets, or null
  /// for as fast as the connection goes.
  final int? realBytesPerSecond;

  /// How long a cut connection stays open after its last bytes.
  static const Duration cutDelay = Duration(seconds: 1);

  final Map<String, int> _requests = {};
  final Map<String, List<String>> _ranges = {};
  final Map<String, int> _sent = {};
  final Set<String> _cut = {};
  final Map<int, Uint8List> _synthetic = {};

  /// The port the server listens on.
  int get port => _server.port;

  /// Stops the server.
  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    var shutDown = false;
    final response = request.response;
    final segments = request.uri.pathSegments;
    final behaviour = segments.isEmpty ? '' : segments.first;
    if (behaviour != 'nocors') {
      response.headers.set('Access-Control-Allow-Origin', '*');
      response.headers.set(
        'Access-Control-Expose-Headers',
        'Content-Length, Content-Range',
      );
    }
    response.headers.set('Cache-Control', 'no-store');
    try {
      if (request.method == 'OPTIONS') {
        response.headers.set('Access-Control-Allow-Methods', 'GET, OPTIONS');
        response.headers.set('Access-Control-Allow-Headers', 'Range');
        response.statusCode = HttpStatus.noContent;
      } else if (segments.length == 1) {
        switch (behaviour) {
          case 'health':
            response.write('ok');
          case 'requests':
            response.headers.contentType = ContentType.json;
            response.write(jsonEncode(_requests));
          case 'ranges':
            response.headers.contentType = ContentType.json;
            response.write(jsonEncode(_ranges));
          case 'sent':
            response.headers.contentType = ContentType.json;
            response.write(jsonEncode(_sent));
          case 'reset':
            _requests.clear();
            _ranges.clear();
            _sent.clear();
            _cut.clear();
            response.write('ok');
          case 'shutdown':
            response.write('ok');
            shutDown = true;
          default:
            response.statusCode = HttpStatus.notFound;
        }
      } else if (segments.length == 2) {
        // Answers and closes the response itself.
        if (await _serveFile(request, behaviour, segments[1])) return;
      } else {
        response.statusCode = HttpStatus.notFound;
      }
    } finally {
      try {
        await response.close();
      } on Object {
        // Already detached or closed by _serveFile.
      }
      // Once the answer is sent, so the caller sees it.
      if (shutDown) await close();
    }
  }

  /// Serves a file request; true when it wrote the whole answer itself.
  Future<bool> _serveFile(
    HttpRequest request,
    String behaviour,
    String name,
  ) async {
    final response = request.response;
    final path = request.uri.path;
    final count = _requests[path] = (_requests[path] ?? 0) + 1;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    (_ranges[path] ??= []).add(rangeHeader ?? '-');
    const serving = {
      'primary',
      'mirror',
      'corrupt',
      'flaky',
      'nocors',
      'cutonce',
      'cutalways',
      'unpaced',
    };
    final real = realModel;
    final isReal = real != null && name == real.uri.pathSegments.last;
    final synthetic = syntheticModelSize(name);
    final file = demoModelManifest.file(name);
    final size = isReal ? await real.length() : synthetic ?? file?.sizeBytes;
    if (size == null || !serving.contains(behaviour)) {
      response.statusCode = HttpStatus.notFound;
      return false;
    }
    if (behaviour == 'flaky' && count <= 2) {
      response.statusCode = HttpStatus.serviceUnavailable;
      return false;
    }
    final match = rangeHeader == null
        ? null
        : RegExp(r'^bytes=(\d+)-$').firstMatch(rangeHeader);
    final start = match == null ? 0 : int.parse(match.group(1)!);
    if (start >= size && start > 0) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set('Content-Range', 'bytes */$size');
      return false;
    }
    response.headers.contentType = ContentType.binary;
    if (start > 0) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set('Content-Range', 'bytes $start-${size - 1}/$size');
    }
    response.contentLength = size - start;

    var end = size;
    if (behaviour == 'cutalways') end = start;
    if (behaviour == 'cutonce' && _cut.add(path)) end = size ~/ 2;

    Future<Uint8List> read(int from, int to) async {
      if (isReal) {
        final raf = await real.open();
        try {
          await raf.setPosition(from);
          return await raf.read(to - from);
        } finally {
          await raf.close();
        }
      }
      final bytes = synthetic != null
          ? _synthetic[synthetic] ??= syntheticModelBytes(synthetic)
          : demoModelBytes(name, size);
      final out = Uint8List.sublistView(bytes, from, to);
      if (behaviour == 'corrupt') {
        final copy = Uint8List.fromList(out);
        for (var i = 0; i < copy.length; i++) {
          copy[i] ^= 0xff;
        }
        return copy;
      }
      return out;
    }

    final rate = isReal && behaviour != 'unpaced' ? realBytesPerSecond : null;
    final clock = Stopwatch()..start();
    Future<void> pace(int sent) async {
      if (rate == null) return;
      final due = sent * 1000 ~/ rate - clock.elapsedMilliseconds;
      if (due > 0) await Future<void>.delayed(Duration(milliseconds: due));
    }

    if (end == size) {
      response.bufferOutput = false;
      const chunk = 1 << 20;
      for (var at = start; at < size; at += chunk) {
        final stop = at + chunk < size ? at + chunk : size;
        response.add(await read(at, stop));
        _sent[path] = (_sent[path] ?? 0) + (stop - at);
        await response.flush();
        await pace(stop - start);
      }
      return false;
    }
    // A cut: the announced length, part of the body, then the connection
    // closes.
    final socket = await response.detachSocket(writeHeaders: true);
    try {
      const chunk = 1 << 20;
      for (var at = start; at < end; at += chunk) {
        final stop = at + chunk < end ? at + chunk : end;
        socket.add(await read(at, stop));
        _sent[path] = (_sent[path] ?? 0) + (stop - at);
        await socket.flush();
        await pace(stop - start);
      }
      // A connection drops some time after its last bytes arrived. Chrome
      // discards body bytes it has received but not yet given to the page
      // when the connection breaks right after them (in CI the retry then
      // asked for the whole file again), so the page gets time to read them.
      if (end > start) await Future<void>.delayed(cutDelay);
    } finally {
      socket.destroy();
    }
    return true;
  }
}
