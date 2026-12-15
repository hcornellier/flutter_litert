@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_litert/model_loading_cli.dart';
import 'package:flutter_test/flutter_test.dart';

import 'model_cli_interrupted.dart';

/// `download_models` when it is interrupted: a second process (the Dart
/// SDK's `dart` running model_cli_interrupted.dart) stalls in the middle of
/// a download and gets a signal.
void main() {
  final sep = Platform.pathSeparator;

  /// The `dart` of the Flutter SDK whose `flutter_tester` runs this test.
  String? findDart() {
    final name = Platform.isWindows ? 'dart.exe' : 'dart';
    var folder = File(Platform.resolvedExecutable).parent;
    while (folder.parent.path != folder.path) {
      final dart = File('${folder.path}${sep}dart-sdk${sep}bin$sep$name');
      if (dart.existsSync()) return dart.path;
      folder = folder.parent;
    }
    return null;
  }

  late Directory app;
  late Directory models;

  setUp(() async {
    app = await Directory.systemTemp.createTemp('download_models_cut_');
    models = Directory('${app.path}${sep}assets${sep}pkg_cut${sep}models');
  });

  tearDown(() => app.delete(recursive: true));

  List<String> parts() => [
    for (final entity in models.listSync())
      if (entity.path.endsWith('.part')) entity.path.split(sep).last,
  ];

  /// Starts the command and waits until its download has stalled. Returns
  /// the process started and the id the command has for itself (where
  /// `dart` starts the VM as a child process, they are not the same).
  Future<(Process, int)?> startStalled() async {
    final dart = findDart();
    if (dart == null) {
      markTestSkipped('No dart-sdk above ${Platform.resolvedExecutable}.');
      return null;
    }
    final process = await Process.start(dart, [
      'test${sep}model_loading${sep}core${sep}model_cli_interrupted.dart',
      app.path,
    ]);
    addTearDown(process.kill);
    final errors = StringBuffer();
    process.stderr.transform(utf8.decoder).listen(errors.write);
    final said = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere(
          (line) => line.startsWith('stalled '),
          orElse: () => 'ended',
        )
        .timeout(const Duration(seconds: 90), onTimeout: () => 'nothing');
    expect(said, startsWith('stalled '), reason: '$errors');
    final commandPid = int.parse(said.split(' ').last);
    addTearDown(() => Process.killPid(commandPid, ProcessSignal.sigkill));
    expect(parts(), [
      matches(RegExp('^a\\.bin\\.$commandPid\\.[0-9a-f]{1,8}\\.part\$')),
    ]);
    return (process, commandPid);
  }

  for (final (signal, code) in [
    (ProcessSignal.sigint, 130),
    (ProcessSignal.sigterm, 143),
  ]) {
    test(
      '$signal deletes the .part file being written and exits with $code',
      () async {
        if (Platform.isWindows) {
          markTestSkipped('A test cannot send $signal to a process there.');
          return;
        }
        final started = await startStalled();
        if (started == null) return;
        final (process, commandPid) = started;
        Process.killPid(commandPid, signal);
        expect(await process.exitCode, code);
        expect(models.listSync(), isEmpty);
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }

  test('a .part file another running command is writing is not swept; one a '
      'killed command left is', () async {
    final started = await startStalled();
    if (started == null) return;
    final (process, commandPid) = started;
    final live = parts().single;
    final out = StringBuffer();
    Future<int> run() => runModelCli(
      ['--models', 'a.bin', '--no-pubspec'],
      interruptManifest,
      fetcher: _Serving(),
      out: out,
      err: out,
      workingDirectory: app.path,
      retryDelay: const Duration(milliseconds: 1),
    );
    expect(await run(), cliExitOk, reason: '$out');
    expect(parts(), [live]);
    expect(
      File('${models.path}${sep}a.bin').readAsBytesSync(),
      List.filled(1000, 1),
    );

    // Killed outright: nothing cleans up, and the next run sweeps.
    Process.killPid(commandPid, ProcessSignal.sigkill);
    await process.exitCode;
    expect(parts(), [live]);
    expect(await run(), cliExitOk, reason: '$out');
    expect(parts(), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}

class _Serving extends ModelFetcher {
  @override
  Future<ModelFetchResponse> get(Uri uri) async => ModelFetchResponse(
    statusCode: 200,
    contentLength: 1000,
    body: Stream.value(List.filled(1000, 1)),
  );
}
