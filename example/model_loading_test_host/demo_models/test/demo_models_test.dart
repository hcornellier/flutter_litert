@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:demo_models/demo_models.dart';
import 'package:demo_models/testing.dart';
import 'package:flutter_litert/model_loading_manifest.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// The demo package the model loading host tests with: its manifest matches
/// its generated files, its usage map matches its detector, and its server
/// behaves as the integration test assumes.
void main() {
  test('the manifest has the size and SHA-256 of every generated file', () {
    expect(demoModelManifest.files, hasLength(5));
    for (final file in demoModelManifest.files) {
      final bytes = demoModelBytes(file.name, file.sizeBytes);
      expect(bytes, hasLength(file.sizeBytes));
      expect(sha256.convert(bytes).toString(), file.sha256, reason: file.name);
    }
  });

  test('the usage map agrees with DemoDetector.modelFilesFor', () {
    for (final variant in DemoVariant.values) {
      for (final mode in DemoMode.values) {
        for (final enableExtra in [true, false]) {
          final call =
              'DemoDetector(variant: DemoVariant.${variant.name}, '
              'mode: DemoMode.${mode.name}, enableExtra: $enableExtra)';
          final scan = scanModelUsage(demoModelManifest, {
            'lib/main.dart': 'final detector = $call;',
          });
          expect(scan.used, isTrue);
          expect(
            scan.files,
            unorderedEquals(
              DemoDetector.modelFilesFor(
                variant: variant,
                mode: mode,
                enableExtra: enableExtra,
              ),
            ),
            reason: call,
          );
        }
      }
    }
  });

  test('a bare DemoDetector() needs the base and the small model', () {
    final scan = scanModelUsage(demoModelManifest, {
      'lib/main.dart': 'final detector = DemoDetector();',
    });
    expect(scan.files, ['demo_base.bin', 'demo_small.bin']);
    expect(DemoDetector.modelFilesFor(), ['demo_base.bin', 'demo_small.bin']);
  });

  group('server', () {
    late DemoModelServer server;
    late String origin;

    setUp(() async {
      server = await DemoModelServer.start(port: 0);
      origin = 'http://127.0.0.1:${server.port}';
    });
    tearDown(() => server.close());

    Future<http.Response> get(String path) =>
        http.get(Uri.parse('$origin$path'));

    test(
      'primary and mirror serve the right bytes with CORS headers',
      () async {
        final file = demoModelManifest.require('demo_small.bin');
        for (final host in ['primary', 'mirror']) {
          final response = await get('/$host/${file.name}');
          expect(response.statusCode, 200);
          expect(response.headers['access-control-allow-origin'], '*');
          expect(sha256.convert(response.bodyBytes).toString(), file.sha256);
        }
      },
    );

    test('corrupt serves wrong bytes of the right length', () async {
      final file = demoModelManifest.require('demo_small.bin');
      final response = await get('/corrupt/${file.name}');
      expect(response.statusCode, 200);
      expect(response.bodyBytes, hasLength(file.sizeBytes));
      expect(sha256.convert(response.bodyBytes).toString(), isNot(file.sha256));
    });

    test('missing and unknown files are 404', () async {
      expect((await get('/missing/demo_small.bin')).statusCode, 404);
      expect((await get('/primary/nope.bin')).statusCode, 404);
      expect((await get('/elsewhere/demo_small.bin')).statusCode, 404);
    });

    test('flaky answers 503 twice per file, then serves it', () async {
      final statuses = [
        for (var i = 0; i < 3; i++)
          (await get('/flaky/demo_small.bin')).statusCode,
      ];
      expect(statuses, [503, 503, 200]);
    });

    test('nocors serves the bytes without the CORS header', () async {
      final response = await get('/nocors/demo_small.bin');
      expect(response.statusCode, 200);
      expect(
        response.headers.containsKey('access-control-allow-origin'),
        isFalse,
      );
    });

    test('requests counts file requests per path until reset', () async {
      await get('/primary/demo_small.bin');
      await get('/primary/demo_small.bin');
      await get('/missing/demo_base.bin');
      expect((await get('/health')).body, 'ok');
      expect(jsonDecode((await get('/requests')).body), {
        '/primary/demo_small.bin': 2,
        '/missing/demo_base.bin': 1,
      });
      await get('/reset');
      expect(jsonDecode((await get('/requests')).body), isEmpty);
    });

    test('a Range request gets the rest of the file', () async {
      final file = demoModelManifest.require('demo_large.bin');
      final whole = (await get('/primary/${file.name}')).bodyBytes;
      final response = await http.get(
        Uri.parse('$origin/primary/${file.name}'),
        headers: {'Range': 'bytes=1000-'},
      );
      expect(response.statusCode, 206);
      expect(
        response.headers['content-range'],
        'bytes 1000-${file.sizeBytes - 1}/${file.sizeBytes}',
      );
      expect(response.bodyBytes, whole.sublist(1000));
      expect(
        (await http.get(
          Uri.parse('$origin/primary/${file.name}'),
          headers: {'Range': 'bytes=${file.sizeBytes}-'},
        )).statusCode,
        416,
      );
    });

    test('cutonce cuts the first request halfway, then serves', () async {
      const name = 'synthetic_100000.bin';
      final client = HttpClient();
      addTearDown(client.close);
      Future<(int, int, bool)> fetch() async {
        final request = await client.getUrl(Uri.parse('$origin/cutonce/$name'));
        final response = await request.close();
        var received = 0;
        var cut = false;
        try {
          await for (final chunk in response) {
            received += chunk.length;
          }
        } on HttpException {
          cut = true;
        }
        return (response.contentLength, received, cut);
      }

      expect(await fetch(), (100000, 50000, true));
      expect(await fetch(), (100000, 100000, false));
      expect(jsonDecode((await get('/sent')).body), {'/cutonce/$name': 150000});
      expect(
        (await get('/primary/$name')).bodyBytes,
        syntheticModelBytes(100000),
      );
    });

    test('cutalways sends no body', () async {
      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.getUrl(
        Uri.parse('$origin/cutalways/demo_small.bin'),
      );
      final response = await request.close();
      await expectLater(response.drain<void>(), throwsA(isA<HttpException>()));
      expect(jsonDecode((await get('/ranges')).body), {
        '/cutalways/demo_small.bin': ['-'],
      });
    });

    test('a real model file is served from disk', () async {
      final dir = await Directory.systemTemp.createTemp('demo_real');
      addTearDown(() => dir.delete(recursive: true));
      final real = File('${dir.path}/real.tflite')
        ..writeAsBytesSync(List.generate(3000000, (i) => i * 13 & 0xff));
      final withReal = await DemoModelServer.start(port: 0, realModel: real);
      addTearDown(withReal.close);
      final response = await http.get(
        Uri.parse('http://127.0.0.1:${withReal.port}/primary/real.tflite'),
      );
      expect(response.bodyBytes, real.readAsBytesSync());
    });

    test('shutdown stops the server', () async {
      expect((await get('/shutdown')).body, 'ok');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await expectLater(get('/health'), throwsA(isA<http.ClientException>()));
    });
  });
}
