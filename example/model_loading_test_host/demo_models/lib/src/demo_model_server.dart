/// A local HTTP server for the demo model files (`dart:io`, pure Dart).
///
/// `dart run tool/serve_models.dart` runs it for `download_models` and for
/// the web integration test; the native integration test starts it inside
/// the app. The first path segment chooses how a host behaves:
///
/// - `/primary/<file>`, `/mirror/<file>`: the right bytes.
/// - `/missing/<file>`: 404.
/// - `/corrupt/<file>`: wrong bytes of the right length.
/// - `/flaky/<file>`: 503 for the first two requests of a file, then the
///   right bytes.
/// - `/nocors/<file>`: the right bytes without CORS headers (a browser
///   refuses them).
/// - `/requests`: the number of file requests per path, as JSON.
/// - `/reset`: forgets the counts and the flaky state.
/// - `/health`: `ok`.
/// - `/shutdown`: stops the server (how a script ends the one it started).
library;

import 'dart:convert';
import 'dart:io';

import 'demo_model_bytes.dart';
import 'demo_model_manifest.dart';

/// The demo model server.
class DemoModelServer {
  DemoModelServer._(this._server) {
    _server.listen(_handle);
  }

  /// Starts the server on the loopback interface.
  static Future<DemoModelServer> start({int port = demoModelPort}) async =>
      DemoModelServer._(
        await HttpServer.bind(InternetAddress.loopbackIPv4, port),
      );

  final HttpServer _server;
  final Map<String, int> _requests = {};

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
    }
    response.headers.set('Cache-Control', 'no-store');
    try {
      if (request.method == 'OPTIONS') {
        response.headers.set('Access-Control-Allow-Methods', 'GET, OPTIONS');
        response.statusCode = HttpStatus.noContent;
      } else if (segments.length == 1) {
        switch (behaviour) {
          case 'health':
            response.write('ok');
          case 'requests':
            response.headers.contentType = ContentType.json;
            response.write(jsonEncode(_requests));
          case 'reset':
            _requests.clear();
            response.write('ok');
          case 'shutdown':
            response.write('ok');
            shutDown = true;
          default:
            response.statusCode = HttpStatus.notFound;
        }
      } else if (segments.length == 2) {
        _serveFile(response, behaviour, segments[1], request.uri.path);
      } else {
        response.statusCode = HttpStatus.notFound;
      }
    } finally {
      await response.close();
      // Once the answer is sent, so the caller sees it.
      if (shutDown) await close();
    }
  }

  void _serveFile(
    HttpResponse response,
    String behaviour,
    String name,
    String path,
  ) {
    final count = _requests[path] = (_requests[path] ?? 0) + 1;
    final file = demoModelManifest.file(name);
    const serving = {'primary', 'mirror', 'corrupt', 'flaky', 'nocors'};
    if (file == null || !serving.contains(behaviour)) {
      response.statusCode = HttpStatus.notFound;
      return;
    }
    if (behaviour == 'flaky' && count <= 2) {
      response.statusCode = HttpStatus.serviceUnavailable;
      return;
    }
    final bytes = demoModelBytes(name, file.sizeBytes);
    if (behaviour == 'corrupt') {
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] ^= 0xff;
      }
    }
    response.headers.contentType = ContentType.binary;
    response.contentLength = bytes.length;
    response.add(bytes);
  }
}
