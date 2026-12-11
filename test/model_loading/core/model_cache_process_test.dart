@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_litert/src/model_loading/model_cache_io.dart';
import 'package:flutter_test/flutter_test.dart';

import 'child_process.dart';

/// The resumable `.part` file between two processes: a second process (the
/// Dart SDK's `dart` running model_cache_holder.dart) holds it, then is
/// killed.
void main() {
  final sep = Platform.pathSeparator;
  final sha = 'ab' * 32;
  final partName = 'm.bin.${sha.substring(0, 16)}.part';

  test('a part another process holds is refused, also after an isolate of that '
      'process asked for it; once that process is killed, its bytes are '
      'continued', () async {
    final directory = await Directory.systemTemp.createTemp('model_process_');
    addTearDown(() => directory.delete(recursive: true));
    List<String> folder() =>
        directory.listSync().map((e) => e.path.split(sep).last).toList()
          ..sort();

    final holder = await ChildProcess.start('model_cache_holder.dart', [
      directory.path,
      sha,
    ]);
    if (holder == null) return;
    // A second isolate of the holder asked for the part and was refused.
    // It did not open the record: closing it would have dropped the lock
    // of the whole process on Android, iOS, macOS and Linux.
    expect(
      await holder.firstLine('held '),
      'held ${holder.pid} refused',
      reason: holder.errors,
    );

    final cache = ModelCache(
      packageName: 'p',
      releaseTag: 't',
      directory: directory.path,
    );
    final claim = RegExp(
      '^${RegExp.escape(partName)}\\.${holder.pid}\\.[0-9]+\\.lock\$',
    );
    final held = [
      partName,
      if (!Platform.isWindows) matches(claim),
      '$partName.json',
    ];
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

    holder.kill();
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
    // A moment later (its claim is too new to be told from one of a
    // process that is about to lock the record).
    for (final entity in directory.listSync()) {
      if (claim.hasMatch(entity.path.split(sep).last)) {
        (entity as File).setLastModifiedSync(
          DateTime.now().subtract(const Duration(minutes: 1)),
        );
      }
    }
    await cache.clear(['m.bin']);
    expect(folder(), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
