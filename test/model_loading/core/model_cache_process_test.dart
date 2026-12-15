@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_litert/src/model_loading/model_cache_io.dart';
import 'package:flutter_test/flutter_test.dart';

/// The resumable `.part` file between two processes: a second process (the
/// Dart SDK's `dart` running model_cache_holder.dart) holds it, then is
/// killed.
void main() {
  final sep = Platform.pathSeparator;
  final sha = 'ab' * 32;
  final partName = 'm.bin.${sha.substring(0, 16)}.part';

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

  test('a part another process holds is refused; once that process is '
      'killed, its bytes are continued', () async {
    final dart = findDart();
    if (dart == null) {
      markTestSkipped('No dart-sdk above ${Platform.resolvedExecutable}.');
      return;
    }
    final directory = await Directory.systemTemp.createTemp('model_process_');
    addTearDown(() => directory.delete(recursive: true));
    List<String> folder() =>
        directory.listSync().map((e) => e.path.split(sep).last).toList()
          ..sort();

    final holder = await Process.start(dart, [
      'test${sep}model_loading${sep}core${sep}model_cache_holder.dart',
      directory.path,
      sha,
    ]);
    addTearDown(holder.kill);
    final errors = StringBuffer();
    holder.stderr.transform(utf8.decoder).listen(errors.write);
    final said = await holder.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 60), onTimeout: () => 'nothing');
    expect(said, startsWith('held '), reason: '$errors');
    // The id the holder has for itself: where `dart` starts the VM as a
    // child process, it is not the id of the process started here.
    final holderPid = int.parse(said.split(' ').last);
    addTearDown(() => Process.killPid(holderPid, ProcessSignal.sigkill));

    final cache = ModelCache(
      packageName: 'p',
      releaseTag: 't',
      directory: directory.path,
    );
    final held = [partName, '$partName.$holderPid.lock', '$partName.json'];
    expect(folder(), held);
    // Refused, and neither a clean-up nor a clear touches it.
    expect(
      await cache.openResumablePart('m.bin', sha256: sha, size: 4 << 20),
      isNull,
    );
    expect(
      await cache.removeStaleParts('m.bin', Duration.zero, sha256: 'cd' * 32),
      0,
    );
    await cache.clear(['m.bin']);
    expect(folder(), held);

    Process.killPid(holderPid, ProcessSignal.sigkill);
    await holder.exitCode;
    // Its record still names it and its claim is still there.
    expect(folder(), held);
    final part = (await cache.openResumablePart(
      'm.bin',
      sha256: sha,
      size: 4 << 20,
    ))!;
    expect(part.length, 1 << 20);
    expect(part.origin?.validator, '"v1"');
    await part.keep();
    await cache.clear(['m.bin']);
    expect(folder(), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
