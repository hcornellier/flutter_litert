import 'dart:io';
import 'dart:isolate';

import 'package:flutter_litert/src/model_loading/model_cache_io.dart';

Future<bool> _take(String directory, String sha256) async {
  final cache = ModelCache(
    packageName: 'p',
    releaseTag: 't',
    directory: directory,
  );
  final part = await cache.openResumablePart(
    'm.bin',
    sha256: sha256,
    size: 4 << 20,
  );
  return part != null;
}

/// A process that holds the resumable `.part` file of `m.bin` in the folder
/// `arguments[0]` for the SHA-256 `arguments[1]`, with 1 MiB written. A
/// second isolate of it then asks for the same part. It prints
/// `held <its process id> <refused or taken, what the second isolate got>`
/// and waits to be killed. Run by model_cache_process_test.dart with the
/// Dart SDK's `dart`.
Future<void> main(List<String> arguments) async {
  final directory = arguments[0];
  final sha256 = arguments[1];
  final cache = ModelCache(
    packageName: 'p',
    releaseTag: 't',
    directory: directory,
  );
  final part = await cache.openResumablePart(
    'm.bin',
    sha256: sha256,
    size: 4 << 20,
  );
  if (part == null) {
    stdout.writeln('refused');
    return;
  }
  await part.recordStart(Uri.parse('https://x.example/m.bin'), '"v1"');
  // One full buffer reaches the file; the 10 bytes after it do not.
  await part.add(List.filled((1 << 20) + 10, 7));
  final second = await Isolate.run(() => _take(directory, sha256));
  stdout.writeln('held $pid ${second ? 'taken' : 'refused'}');
  await stdout.flush();
  await Future<void>.delayed(const Duration(days: 1));
}
