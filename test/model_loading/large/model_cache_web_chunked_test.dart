@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter_litert/model_loading.dart';
import 'package:flutter_litert/src/model_loading/model_cache_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

/// Core v3.3 on the web: a file larger than [ModelCache.maxEntryBytes] is
/// stored in Cache Storage as parts plus an index written last, read back
/// whole, and removed whole; a write the browser refuses is reported and the
/// file stays usable from memory.
void main() {
  const packageName = 'model_cache_chunked_test';
  const releaseTag = 'models-test';
  const cacheName = '$packageName-$releaseTag';
  final bytes = Uint8List.fromList(
    List.generate(3500, (i) => (i * 7 + (i >> 5)) & 0xff),
  );
  final failures = <(String, Object)>[];

  ModelCache newCache() => ModelCache(
    packageName: packageName,
    releaseTag: releaseTag,
    onWriteFailed: (file, error) => failures.add((file, error)),
  );

  Future<List<String>> keys() async {
    final storage = web.window.caches;
    if (!(await storage.has(cacheName).toDart).toDart) return [];
    final cache = await storage.open(cacheName).toDart;
    final requests = (await cache.keys().toDart).toDart;
    return [
      for (final r in requests) r.url.substring(r.url.lastIndexOf('/') + 1),
    ]..sort();
  }

  final cacheProto = globalContext
      .getProperty<JSObject>('Cache'.toJS)
      .getProperty<JSObject>('prototype'.toJS);
  JSAny? savedPut;

  /// Makes Cache.put reject once [after] puts have succeeded, as a full
  /// quota does.
  void failPutsAfter(int after) {
    savedPut = cacheProto.getProperty<JSAny?>('put'.toJS);
    final original = savedPut! as JSFunction;
    var count = 0;
    cacheProto.setProperty(
      'put'.toJS,
      ((JSObject self, JSAny request, JSAny response) {
        if (count++ >= after) {
          return Future<void>.error(StateError('QuotaExceededError')).toJS;
        }
        return original.callAsFunction(self, request, response) as JSPromise;
      }).toJSCaptureThis,
    );
  }

  void restorePut() {
    if (savedPut != null) {
      cacheProto.setProperty('put'.toJS, savedPut);
      savedPut = null;
    }
  }

  Future<void> clearAll() async {
    restorePut();
    await newCache().clear(['a.bin', 'b.bin']);
    await web.window.caches.delete(cacheName).toDart;
    failures.clear();
  }

  setUp(() async {
    ModelCache.maxEntryBytes = 1000;
    await clearAll();
  });

  tearDown(() async {
    await clearAll();
    ModelCache.maxEntryBytes = 128 << 20;
  });

  test('a large file is stored as parts plus an index', () async {
    await newCache().write('a.bin', bytes);
    expect(await keys(), [
      'a.bin',
      'a.bin?part=0',
      'a.bin?part=1',
      'a.bin?part=2',
      'a.bin?part=3',
    ]);
    expect(await newCache().read('a.bin'), bytes);
    expect(failures, isEmpty);
  });

  test('a small file is one entry, and replaces old parts', () async {
    await newCache().write('a.bin', bytes);
    await newCache().write('a.bin', bytes.sublist(0, 500));
    expect(await keys(), ['a.bin']);
    expect(await newCache().read('a.bin'), bytes.sublist(0, 500));
  });

  test('delete and clear remove every part', () async {
    await newCache().write('a.bin', bytes);
    await newCache().write('b.bin', bytes);
    await newCache().delete('a.bin');
    expect(await keys(), [
      'b.bin',
      'b.bin?part=0',
      'b.bin?part=1',
      'b.bin?part=2',
      'b.bin?part=3',
    ]);
    expect(await newCache().read('a.bin'), isNull);
    await newCache().clear(['b.bin']);
    expect(await keys(), isEmpty);
  });

  test('an index whose part is missing reads as not cached', () async {
    await newCache().write('a.bin', bytes);
    final cache = await web.window.caches.open(cacheName).toDart;
    final requests = (await cache.keys().toDart).toDart;
    final part2 = requests.firstWhere((r) => r.url.endsWith('a.bin?part=2'));
    await cache.delete(part2).toDart;
    expect(await newCache().read('a.bin'), isNull);
  });

  test('a refused write is reported; the file stays in memory', () async {
    failPutsAfter(2);
    await newCache().write('a.bin', bytes);
    restorePut();
    expect(failures, hasLength(1));
    expect(failures.single.$1, 'a.bin');
    // No partial entry is left, and the bytes are still served.
    expect(await keys(), isEmpty);
    expect(await newCache().read('a.bin'), bytes);
  });

  test('a provider loads a file whose cache write failed', () async {
    ModelProvider.debugRetryDelay = const Duration(milliseconds: 1);
    failPutsAfter(0);
    final reported = <String>[];
    final manifest = ModelManifest(
      package: packageName,
      modelsClass: 'ChunkedModels',
      bundledDirectory: 'assets/$packageName/models',
      files: [
        ModelFile(
          name: 'a.bin',
          sizeBytes: bytes.length,
          sha256: sha256Hex(bytes),
          description: 'Test file.',
          package: packageName,
          version: releaseTag,
          nativeHosts: const [],
          webHosts: const [
            ModelHost(id: 'github', label: 'GitHub', base: 'https://x.example'),
          ],
        ),
      ],
      usage: const ModelUsage(triggers: ['X'], baseFiles: ['a.bin']),
    );
    var requests = 0;
    final models = _Models(
      manifest,
      _Fetcher(() {
        requests++;
        return bytes;
      }),
      (file, _) => reported.add(file),
    );
    expect(await models.load('a.bin'), bytes);
    expect(reported, ['a.bin']);
    restorePut();
    expect(await models.load('a.bin'), bytes);
    expect(requests, 1);
    expect(() => models.loadFile('a.bin'), throwsUnsupportedError);
  });
}

class _Fetcher extends ModelFetcher {
  _Fetcher(this.bytes);

  final Uint8List Function() bytes;

  @override
  Future<ModelFetchResponse> get(Uri uri) async {
    final body = bytes();
    return ModelFetchResponse(
      statusCode: 200,
      contentLength: body.length,
      body: Stream.value(body),
    );
  }
}

class _Models extends ModelProvider {
  _Models(
    super.manifest,
    ModelFetcher fetcher,
    void Function(String, Object) onCacheWriteFailed,
  ) : super.download(fetcher: fetcher, onCacheWriteFailed: onCacheWriteFailed);

  @override
  ModelException createException({
    required ModelErrorReason reason,
    required String file,
    required List<ModelAttempt> attempts,
    required String message,
  }) => _Exception(reason: reason, file: file, message: message);
}

class _Exception extends ModelException {
  const _Exception({
    required super.reason,
    required super.file,
    required super.message,
  });
}
