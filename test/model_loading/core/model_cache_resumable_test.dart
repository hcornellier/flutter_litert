@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_litert/src/model_loading/model_cache_io.dart';
import 'package:flutter_litert/src/model_loading/model_fetch.dart'
    show ModelResumablePartSink;
import 'package:flutter_test/flutter_test.dart';

const _name = 'm.bin';
final _sha = 'ab' * 32;
const _size = 4 << 20;
final _partName = '$_name.${_sha.substring(0, 16)}.part';

ModelCache _cache(String directory) =>
    ModelCache(packageName: 'p', releaseTag: 't', directory: directory);

Future<ModelResumablePartSink?> _open(String directory) =>
    _cache(directory).openResumablePart(_name, sha256: _sha, size: _size);

/// An isolate that opens the resumable part of the folder it is sent, says
/// whether it got it (or the error), and gives it up when sent `release`.
Future<void> _worker(SendPort toMain) async {
  final inbox = ReceivePort();
  toMain.send(inbox.sendPort);
  ModelResumablePartSink? held;
  await for (final message in inbox) {
    final command = message as String;
    if (command == 'release') {
      await held?.discard();
      held = null;
      toMain.send(true);
    } else if (command == 'stop') {
      inbox.close();
    } else {
      try {
        held = await _open(command);
        toMain.send(held != null);
      } on Object catch (e) {
        toMain.send('$e');
      }
    }
  }
}

class _Worker {
  _Worker(this._toWorker, this._answers);

  static Future<_Worker> start() async {
    final port = ReceivePort();
    final answers = StreamIterator<Object?>(port);
    await Isolate.spawn(_worker, port.sendPort);
    await answers.moveNext();
    return _Worker(answers.current! as SendPort, answers);
  }

  final SendPort _toWorker;
  final StreamIterator<Object?> _answers;

  Future<Object?> ask(String command) async {
    _toWorker.send(command);
    await _answers.moveNext();
    return _answers.current;
  }

  Future<void> stop() async {
    _toWorker.send('stop');
    await _answers.cancel();
  }
}

/// Only one download at a time holds the resumable `.part` file of a file:
/// in one isolate, between the isolates of a process, and after an owner
/// died.
void main() {
  late Directory directory;
  final sep = Platform.pathSeparator;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('model_cache_hold_');
  });

  tearDown(() => directory.delete(recursive: true));

  File inFolder(String name) => File('${directory.path}$sep$name');
  File part() => inFolder(_partName);
  File record() => inFolder('$_partName.json');
  File claim([int? owner]) => inFolder('$_partName.${owner ?? pid}.lock');

  List<String> folder() =>
      directory.listSync().map((e) => e.path.split(sep).last).toList()..sort();

  final longAgo = DateTime.now().subtract(const Duration(hours: 2));

  /// A part and its record as a killed download leaves them.
  void leave({
    String? owner,
    List<int> bytes = const [1, 2, 3],
    bool old = false,
  }) {
    part().writeAsBytesSync(bytes);
    record().writeAsStringSync(
      jsonEncode({
        'owner': ?owner,
        'sha256': _sha,
        'size': _size,
        'url': 'https://x.example/$_name',
        'validator': '"v1"',
      }),
    );
    if (old) {
      part().setLastModifiedSync(longAgo);
      record().setLastModifiedSync(longAgo);
    }
  }

  group('in one isolate', () {
    test(
      'two opens started in the same turn: only one gets the part',
      () async {
        final both = await Future.wait([
          _open(directory.path),
          _open(directory.path),
        ]);
        expect(both.where((p) => p != null), hasLength(1));
        // The other download is told at once; it takes a part of its own.
        expect(await _open(directory.path), isNull);
        await both.firstWhere((p) => p != null)!.discard();
        expect(folder(), isEmpty);
      },
    );

    test('many opens at once, again and again: one holder each time', () async {
      for (var round = 0; round < 20; round++) {
        final all = await Future.wait([
          for (var i = 0; i < 8; i++) _open(directory.path),
        ]);
        final got = all.whereType<ModelResumablePartSink>().toList();
        expect(got, hasLength(1), reason: 'round $round');
        await got.single.add([round]);
        round.isEven ? await got.single.keep() : await got.single.discard();
      }
    });

    test('kept, discarded or finished: the part is free again', () async {
      final first = (await _open(directory.path))!;
      await first.recordStart(Uri.parse('https://x.example/$_name'), null);
      await first.add([1, 2, 3]);
      await first.keep();
      expect(folder(), [_partName, '$_partName.json']);

      final second = (await _open(directory.path))!;
      expect(second.length, 3);
      await second.discard();
      expect(folder(), isEmpty);

      final third = (await _open(directory.path))!;
      await third.close();
      await third.finish();
      expect(folder(), isEmpty);
      await (await _open(directory.path))!.discard();
    });

    test('an open that fails gives the part up', () async {
      // The part cannot be opened: a folder is in its place.
      Directory(part().path).createSync();
      await expectLater(
        _open(directory.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(claim().existsSync(), isFalse);
      Directory(part().path).deleteSync();
      final again = await _open(directory.path);
      expect(again, isNotNull);
      await again!.discard();
    });

    test(
      'a clean-up running at the same time never takes a held part',
      () async {
        leave(old: true);
        final cache = _cache(directory.path);
        final results = await Future.wait<Object?>([
          _open(directory.path),
          cache.removeStaleParts(_name, Duration.zero, sha256: 'cd' * 32),
          cache.clear([_name]),
        ]);
        final held = results[0] as ModelResumablePartSink?;
        if (held != null) {
          // The open won: its part, record and claim are all still there.
          expect(folder(), [
            _partName,
            '$_partName.$pid.lock',
            '$_partName.json',
          ]);
          await held.add([4]);
          await held.keep();
          expect(part().existsSync(), isTrue);
        } else {
          expect(folder(), isEmpty);
        }
      },
    );
  });

  group('between isolates', () {
    late _Worker a;
    late _Worker b;

    setUp(() async {
      a = await _Worker.start();
      b = await _Worker.start();
    });

    tearDown(() async {
      await a.stop();
      await b.stop();
    });

    test(
      'two isolates open at once, 100 times: one holder each time',
      () async {
        for (var round = 0; round < 100; round++) {
          final got = await Future.wait([
            a.ask(directory.path),
            b.ask(directory.path),
          ]);
          expect(got, unorderedEquals([true, false]), reason: 'round $round');
          // This isolate is refused too while one of them holds it.
          expect(await _open(directory.path), isNull, reason: 'round $round');
          await Future.wait([a.ask('release'), b.ask('release')]);
          expect(folder(), isEmpty, reason: 'round $round');
        }
      },
    );

    test('two isolates find a dead owner\'s claim at once, 50 times: one '
        'takes the part', () async {
      for (var round = 0; round < 50; round++) {
        leave(owner: '$pid 1', old: true);
        claim()
          ..writeAsStringSync('$pid 1')
          ..setLastModifiedSync(longAgo);
        final got = await Future.wait([
          a.ask(directory.path),
          b.ask(directory.path),
        ]);
        expect(got, unorderedEquals([true, false]), reason: 'round $round');
        await Future.wait([a.ask('release'), b.ask('release')]);
        expect(folder(), isEmpty, reason: 'round $round');
      }
    });

    test('a part another isolate holds is not cleaned up', () async {
      expect(await a.ask(directory.path), isTrue);
      final cache = _cache(directory.path);
      expect(
        await cache.removeStaleParts(_name, Duration.zero, sha256: 'cd' * 32),
        0,
      );
      await cache.clear([_name]);
      expect(folder(), [_partName, '$_partName.$pid.lock', '$_partName.json']);
      await a.ask('release');
      expect(folder(), isEmpty);
    });
  });

  group('after an owner died', () {
    test('a killed process (another id) does not block the next run', () async {
      leave(owner: '999999999 5');
      claim(999999999).writeAsStringSync('999999999 5');
      final held = (await _open(directory.path))!;
      expect(held.length, 3);
      expect(held.origin?.validator, '"v1"');
      await held.keep();
      // Its claim is swept once it has gone unwritten for an hour ...
      expect(
        await _cache(
          directory.path,
        ).removeStaleParts(_name, const Duration(hours: 1), sha256: _sha),
        0,
      );
      expect(claim(999999999).existsSync(), isTrue);
      claim(999999999).setLastModifiedSync(longAgo);
      part().setLastModifiedSync(longAgo);
      await _cache(directory.path).removeStaleParts(
        _name,
        const Duration(hours: 1),
        sha256: _sha,
        resumableAge: const Duration(days: 7),
      );
      expect(folder(), [_partName, '$_partName.json']);
      // ... and at once by a clear.
      claim(999999999).writeAsStringSync('999999999 5');
      await _cache(directory.path).clear([_name]);
      expect(folder(), isEmpty);
    });

    test('an owner with this process id is live while the part is written, '
        'dead an hour later (record)', () async {
      leave(owner: '$pid 77');
      expect(await _open(directory.path), isNull);
      final cache = _cache(directory.path);
      await cache.clear([_name]);
      expect(
        await cache.removeStaleParts(_name, Duration.zero, sha256: 'cd' * 32),
        0,
      );
      expect(folder(), [_partName, '$_partName.json']);
      expect(part().readAsBytesSync(), [1, 2, 3]);

      part().setLastModifiedSync(longAgo);
      record().setLastModifiedSync(longAgo);
      final held = (await _open(directory.path))!;
      expect(held.length, 3);
      await held.keep();
      expect(record().readAsStringSync(), isNot(contains('owner')));
    });

    test('an owner with this process id is live while the part is written, '
        'dead an hour later (claim)', () async {
      leave();
      claim().writeAsStringSync('$pid 77');
      expect(await _open(directory.path), isNull);
      await _cache(directory.path).clear([_name]);
      expect(folder(), [_partName, '$_partName.$pid.lock', '$_partName.json']);

      // The claim is old, but its owner wrote to the part a moment ago.
      claim().setLastModifiedSync(longAgo);
      expect(await _open(directory.path), isNull);
      // Nothing written for two hours: dead.
      part().setLastModifiedSync(longAgo);
      final held = (await _open(directory.path))!;
      expect(held.length, 3);
      await held.discard();
      expect(folder(), isEmpty);
    });

    test('clear and removeStaleParts remove a dead owner\'s part', () async {
      final cache = _cache(directory.path);
      for (final clear in [true, false]) {
        leave(owner: '$pid 77', old: true);
        claim()
          ..writeAsStringSync('$pid 77')
          ..setLastModifiedSync(longAgo);
        File('${claim().path}.new')
          ..writeAsStringSync('$pid 78')
          ..setLastModifiedSync(longAgo);
        if (clear) {
          await cache.clear([_name]);
        } else {
          expect(
            await cache.removeStaleParts(
              _name,
              Duration.zero,
              sha256: 'cd' * 32,
            ),
            1,
          );
        }
        expect(folder(), isEmpty, reason: clear ? 'clear' : 'removeStaleParts');
      }
    });
  });

  group('a part that was taken over', () {
    test(
      'the old holder stops before it writes, and deletes nothing',
      () async {
        final old = (await _open(directory.path))!;
        await old.recordStart(Uri.parse('https://x.example/$_name'), null);
        await old.add(List.filled(100, 1));
        // Another isolate took its owner for dead and made the claim its own.
        claim().writeAsStringSync('$pid 4242');
        final before = part().lengthSync();
        await expectLater(
          Future.sync(() => old.add(List.filled(2 << 20, 2))),
          throwsA(isA<FileSystemException>()),
        );
        await expectLater(old.reset(), throwsA(isA<FileSystemException>()));
        await expectLater(old.close(), throwsA(isA<FileSystemException>()));
        expect(part().lengthSync(), before);
        await old.discard();
        expect(folder(), [
          _partName,
          '$_partName.$pid.lock',
          '$_partName.json',
        ]);
        expect(claim().readAsStringSync(), '$pid 4242');
      },
    );

    test('keep and finish leave the new holder\'s files alone too', () async {
      for (final finish in [true, false]) {
        final old = (await _open(directory.path))!;
        await old.add([1]);
        await old.close();
        claim().deleteSync();
        final recorded = record().readAsStringSync();
        finish ? await old.finish() : await old.keep();
        expect(folder(), [_partName, '$_partName.json']);
        expect(record().readAsStringSync(), recorded);
        // The record names the old owner, which is this isolate.
        await (await _open(directory.path))!.discard();
        expect(folder(), isEmpty);
      }
    });
  });

  group('links', () {
    late File victim;

    /// Puts a link to [victim] at [path]; false where links need a right
    /// the test does not have (Windows).
    bool link(String path) {
      victim = File('${directory.path}${sep}victim')
        ..writeAsStringSync('precious');
      try {
        Link(path).createSync(victim.path);
        return true;
      } on FileSystemException {
        markTestSkipped('This platform does not let the test create a link.');
        return false;
      }
    }

    for (final what in ['part', 'record', 'claim']) {
      test('a link at the name of the $what: no resumable part', () async {
        final path = switch (what) {
          'part' => part().path,
          'record' => record().path,
          _ => claim().path,
        };
        if (!link(path)) return;
        expect(await _open(directory.path), isNull);
        expect(victim.readAsStringSync(), 'precious');
        final cache = _cache(directory.path);
        await cache.removeStaleParts(_name, Duration.zero, sha256: 'cd' * 32);
        await cache.clear([_name]);
        expect(victim.readAsStringSync(), 'precious');
      });
    }

    test('a link at the name of the stamp: no stamp', () async {
      final cache = _cache(directory.path);
      final target = inFolder(_name)..writeAsBytesSync([1, 2, 3]);
      target.setLastModifiedSync(longAgo);
      if (!link('${target.path}.verified')) return;
      final hashed = (await cache.hashOf(target.path))!;
      await cache.stamp(_name, hashed.$2);
      expect(victim.readAsStringSync(), 'precious');
      expect(await cache.isStamped(_name, hashed.$2, 3), isFalse);
    });
  });
}
