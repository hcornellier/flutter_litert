import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'model_app_folder.dart';
import 'model_fetch.dart' show ModelPartSink, ModelResumablePartSink;
import 'model_sha256.dart';
import 'model_windows_version.dart';

/// File-system model cache for Android, iOS, macOS, Linux and Windows.
///
/// Files live in [directory] when given, otherwise in
/// `<app folder>/<packageName>/<releaseTag>/`, where the app folder is the
/// one [resolveModelAppFolder] finds (on Android and iOS, the folder
/// `path_provider`'s `getApplicationSupportDirectory()` returns).
class ModelCache {
  /// Creates a cache. Nothing touches the disk until the first operation.
  ///
  /// [onWriteFailed] is for the web cache, which keeps a file in memory
  /// when the browser refuses to store it; here a failed write throws, so it
  /// is never called.
  ModelCache({
    required this.packageName,
    required this.releaseTag,
    String? directory,
    void Function(String fileName, Object error)? onWriteFailed,
  }) : _customDirectory = directory;

  /// Whether this cache stores real files, so a download can stream into
  /// one ([openPart], [commit]) and its path can be handed out. True on
  /// every native platform.
  static const bool supportsFiles = true;

  /// The Dart package whose models are cached.
  final String packageName;

  /// The release tag the cached files belong to.
  final String releaseTag;

  final String? _customDirectory;
  Future<Directory>? _directory;

  static final Random _random = Random();

  /// Returns the cached bytes of [fileName], or null when not cached.
  Future<Uint8List?> read(String fileName) async {
    try {
      return await (await _file(fileName)).readAsBytes();
    } on PathNotFoundException {
      return null;
    }
  }

  /// Stores [bytes] as [fileName].
  ///
  /// The bytes go to a uniquely named `.part` file that is then renamed into
  /// place, so a crash never leaves a truncated file under the final name and
  /// two processes writing the same file never share a `.part` file.
  Future<void> write(String fileName, Uint8List bytes) async {
    final directory = await _resolveDirectory();
    await directory.create(recursive: true);
    final target = await _file(fileName);
    final suffix = _random.nextInt(1 << 32).toRadixString(16);
    final part = File('${target.path}.$pid.$suffix.part');
    try {
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(target.path);
    } on FileSystemException {
      if (await part.exists()) await part.delete();
      // Another writer may have renamed its copy into place first.
      if (!await target.exists()) rethrow;
    }
  }

  /// Removes [fileName] (and its verification stamp) from the cache, if
  /// present.
  Future<void> delete(String fileName) async {
    _hashed.remove(canonicalPath((await _file(fileName)).path));
    for (final name in [fileName, '$fileName$_stampSuffix']) {
      try {
        await (await _file(name)).delete();
      } on PathNotFoundException {
        // Already gone.
      }
    }
  }

  /// The suffix of the stamp file `<name>.verified` that [commit] writes
  /// next to a verified file: its SHA-256, size and modification time.
  static const String _stampSuffix = '.verified';

  /// The `.part` files this isolate has open, which [removeStaleParts] and
  /// [clear] leave alone, each as its [canonicalPath].
  static final Set<String> _openParts = {};

  /// [path] in the one form paths are compared in ([_openParts],
  /// [_heldResumables]): absolute, with `.` and `..` segments resolved and
  /// no doubled or trailing separator; on Windows also with `\` for `/` and
  /// in lower case, since file names there ignore case. So a folder passed
  /// as `dir/`, `dir/.` or `sub/../dir` is the same folder as `dir`. Links
  /// are not resolved.
  ///
  /// [windows] and [current] (the folder a relative path starts from)
  /// default to this platform's; tests pass them.
  static String canonicalPath(String path, {bool? windows, String? current}) {
    final onWindows = windows ?? Platform.isWindows;
    final separator = onWindows ? r'\' : '/';
    String native(String p) => onWindows ? p.replaceAll('/', r'\') : p;
    var full = native(path);
    final rooted = onWindows
        ? RegExp(r'^(\\|[A-Za-z]:)').hasMatch(full)
        : full.startsWith('/');
    if (!rooted) {
      full = '${native(current ?? Directory.current.path)}$separator$full';
    }
    // The drive or the share of a Windows path is kept as it is.
    final root = onWindows
        ? RegExp(r'^(\\\\[^\\]+\\[^\\]+|[A-Za-z]:)?').stringMatch(full)!
        : '';
    final segments = <String>[];
    for (final segment in full.substring(root.length).split(separator)) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        if (segments.isNotEmpty) segments.removeLast();
      } else {
        segments.add(segment);
      }
    }
    final joined = '$root$separator${segments.join(separator)}';
    return onWindows ? joined.toLowerCase() : joined;
  }

  /// The name of the file at [path], which a folder listing returned: what
  /// follows its last separator (on Windows, `\` or `/`).
  static String _nameOf(String path) => path.substring(
    path.lastIndexOf(Platform.isWindows ? RegExp(r'[\\/]') : '/') + 1,
  );

  /// The path [fileName] has (or will have) in the cache.
  Future<String> pathOf(String fileName) async => (await _file(fileName)).path;

  /// A new, uniquely named `.part` file for [fileName], open for writing.
  ///
  /// It is named `<fileName>.<pid>.<hex>.part`, as the parts of [write].
  Future<ModelPartSink> openPart(String fileName) async {
    final directory = await _resolveDirectory();
    await directory.create(recursive: true);
    final target = await _file(fileName);
    final suffix = _random.nextInt(1 << 32).toRadixString(16);
    final part = File('${target.path}.$pid.$suffix.part');
    final raf = await part.open(mode: FileMode.write);
    _openParts.add(canonicalPath(part.path));
    return _FileSink(part, raf);
  }

  /// The `.part` file of [fileName] that outlives the app, open for
  /// writing after the bytes it already holds, or null when another
  /// download (in this isolate, another isolate or another process) holds
  /// it, or when it cannot be used (see below).
  ///
  /// It is named `<fileName>.<first 16 hex digits of sha256>.part`, so a
  /// new version of the file in the manifest never continues an old one,
  /// and a small `<part>.json` next to it records the source and server
  /// validator of its bytes ([ModelResumablePartSink.origin]). Bytes
  /// recorded for another [sha256] or [size], bytes with no record, and a
  /// file longer than [size] are dropped.
  ///
  /// Only one holder at a time, in three layers:
  ///
  /// - In this isolate, [_heldResumables]: checked and set in one step.
  /// - Between the isolates of a process, the claim file
  ///   `<part>.<pid>.lock`. It is created with an exclusive create, which
  ///   only one isolate can win, holds the winner's [_owner] and is deleted
  ///   when the part is kept, discarded or finished. A file lock cannot do
  ///   this: on Android, iOS, macOS and Linux it belongs to the process.
  /// - Between processes, an exclusive lock on the record file for as long
  ///   as the part is open. Only the isolate that has the claim opens the
  ///   record: on those platforms, closing any handle of a file drops the
  ///   lock the whole process has on it.
  ///
  /// The operating system drops the lock of a process that dies, so a part
  /// left by a killed app is free again for any process with another id,
  /// and it has finished writing it. A claim (or a record) that names an
  /// owner with this process's id cannot be told from a live isolate's
  /// that way (a killed app's next run may get the same id; in a container
  /// it often does), so it counts as live until neither it nor the part
  /// has been written for [_ownerLife]: a live download writes to its part
  /// all the time. After that the part is taken over. A holder that was
  /// silent for that long after all (a suspended app) finds that the claim
  /// is no longer its own before its next write, stops with a
  /// [FileSystemException] and leaves every file to the new holder.
  ///
  /// The part, its record and its claim are never opened through a link:
  /// with a link at one of those names this returns null.
  Future<ModelResumablePartSink?> openResumablePart(
    String fileName, {
    required String sha256,
    required int size,
  }) async {
    final directory = await _resolveDirectory();
    await directory.create(recursive: true);
    final target = await _file(fileName);
    final sha = sha256.toLowerCase();
    final part = File('${target.path}.${sha.substring(0, 16)}.part');
    final hold = await _hold(part.path);
    if (hold == null) return null;
    try {
      final recorded = hold.recorded;
      final url = recorded['url'];
      final uri = url is String ? Uri.tryParse(url) : null;
      final validator = recorded['validator'];
      final origin =
          uri != null &&
              recorded['sha256'] == sha &&
              recorded['size'] == size &&
              (validator == null || validator is String)
          ? (uri: uri, validator: validator as String?)
          : null;
      final raf = await part.open(mode: FileMode.append);
      try {
        var length = await raf.length();
        if (origin == null || length > size) {
          await raf.truncate(0);
          length = 0;
        }
        await raf.setPosition(length);
        final sink = _ResumablePart(
          part,
          raf,
          length,
          hold,
          sha,
          size,
          length == 0 ? null : origin,
        );
        await sink._writeRecord();
        if (!await hold.stillHeld()) {
          // The claim went while the part was opened (a clean-up took it
          // for a dead owner's): the part is another download's now.
          await raf.close();
          await hold.release(keep: true);
          return null;
        }
        _openParts.add(hold.key);
        return sink;
      } catch (_) {
        await raf.close();
        rethrow;
      }
    } catch (_) {
      await hold.release(keep: true);
      rethrow;
    }
  }

  /// The resumable parts this isolate holds or is taking, each as its
  /// [canonicalPath]: from the start of [openResumablePart] (or of a
  /// clean-up of the part) until they are kept, discarded or finished.
  static final Set<String> _heldResumables = {};

  /// The suffix of the record next to a resumable part: `<part>.json`.
  static const String _recordSuffix = '.json';

  /// The suffix of the claim next to a resumable part, after the process
  /// id: `<part>.<pid>.lock`.
  static const String _claimSuffix = '.lock';

  /// The suffix of a claim that is being put in the place of a dead
  /// owner's: `<part>.<pid>.lock.new`.
  static const String _pendingSuffix = '.new';

  /// How long after the last write to a part (or to its claim or record) an
  /// owner with this process's id still counts as live.
  static const Duration _ownerLife = Duration(hours: 1);

  /// Where the lock of a record file sits: one byte far past its content,
  /// so on Windows (where a lock is mandatory) the content stays readable.
  static const int _lockAt = 1 << 30;

  /// This isolate's name in the claim and the record of a part it holds:
  /// the process id, then a number that tells its isolates apart.
  static final String _owner = '$pid ${_random.nextInt(1 << 32)}';

  /// Takes the resumable part at [partPath] for this isolate: its claim,
  /// then the lock of its record. Null when another download holds it, or
  /// when the part, the record or the claim is a link.
  static Future<_Hold?> _hold(String partPath) async {
    final key = canonicalPath(partPath);
    // Checked and added with no await between: one holder in this isolate.
    if (!_heldResumables.add(key)) return null;
    _Hold? hold;
    try {
      return hold = await _claimAndLock(key, partPath);
    } finally {
      if (hold == null) _heldResumables.remove(key);
    }
  }

  static Future<_Hold?> _claimAndLock(String key, String partPath) async {
    final record = File('$partPath$_recordSuffix');
    final claim = File('$partPath.$pid$_claimSuffix');
    for (final path in [partPath, record.path, claim.path]) {
      if (await FileSystemEntity.isLink(path)) return null;
    }
    if (!await _claim(claim, partPath)) return null;
    try {
      final lock = await _lockRecord(record);
      if (lock != null) {
        final (raf, recorded) = lock;
        final owner = recorded['owner'];
        // A record written while a part was held names its owner, and keeps
        // it when the app is killed. One of this process without a claim
        // is treated as a claim is: live until the part goes unwritten.
        final held =
            owner is String &&
            owner != _owner &&
            owner.split(' ').first == '$pid' &&
            await _writtenLately([record.path, partPath]);
        if (!held) return _Hold(key, claim, record, raf, recorded);
        await raf.close();
      }
    } catch (_) {
      await _deleteQuietly(claim);
      rethrow;
    }
    await _deleteQuietly(claim);
    return null;
  }

  /// Makes [claim] this isolate's: the file that tells the isolates of this
  /// process which of them holds the part at [partPath]. False when another
  /// isolate has it.
  ///
  /// A claim that neither it nor the part has been written to for
  /// [_ownerLife] was left by a process with this id that was killed (or
  /// by an isolate that ended without giving it up). It is replaced, not
  /// deleted and created again: two isolates that find it at the same time
  /// would each delete the other's new claim. The new claim is created
  /// under a second name, which only one of them can do, and renamed over
  /// the old one while that name is held, so the claim is never missing
  /// and never the wrong isolate's.
  static Future<bool> _claim(File claim, String partPath) async {
    if (await _createClaim(claim)) return true;
    if (!await _ownerGone(claim.path, partPath)) return false;
    final pending = File('${claim.path}$_pendingSuffix');
    if (!await _createClaim(pending)) {
      // Another isolate is replacing the claim, unless that name was left
      // by a process killed while it did (it is held for an instant only).
      if (await _writtenLately([pending.path])) return false;
      await _deleteQuietly(pending);
      if (!await _createClaim(pending)) return false;
    }
    try {
      final type = (await FileStat.stat(claim.path)).type;
      if (type == FileSystemEntityType.notFound) {
        // Given up meanwhile: free for whoever creates it first.
        await _deleteQuietly(pending);
        return await _createClaim(claim);
      }
      if (await _ownerGone(claim.path, partPath)) {
        await pending.rename(claim.path);
        return true;
      }
    } on FileSystemException {
      // The claim could not be replaced: not this isolate's.
    }
    await _deleteQuietly(pending);
    return false;
  }

  /// Creates [file], which must not exist, holding [_owner]. False when it
  /// exists or cannot be written.
  static Future<bool> _createClaim(File file) async {
    try {
      await file.create(exclusive: true);
    } on FileSystemException {
      return false;
    }
    try {
      await file.writeAsString(_owner, flush: true);
      return true;
    } on FileSystemException {
      await _deleteQuietly(file);
      return false;
    }
  }

  /// Whether the owner that the claim at [claimPath] names has stopped
  /// writing to the part at [partPath]: neither file was written within
  /// [_ownerLife].
  ///
  /// On Windows, where a file that is open for writing may show its new
  /// modification time only once it is closed, the record must also be
  /// unlocked: a lock is per handle there, so a locked record has a live
  /// holder (and opening the record without the claim costs nobody a lock).
  static Future<bool> _ownerGone(String claimPath, String partPath) async {
    if (await _writtenLately([claimPath, partPath])) return false;
    if (!Platform.isWindows) return true;
    final record = File('$partPath$_recordSuffix');
    if (!await record.exists()) return true;
    final lock = await _lockRecord(record);
    if (lock == null) return false;
    await lock.$1.close();
    return true;
  }

  /// Whether one of the files at [paths] was written within [_ownerLife]
  /// (a time in the future, after a clock change, counts by its distance).
  static Future<bool> _writtenLately(List<String> paths) async {
    final now = DateTime.now();
    for (final path in paths) {
      final stat = await FileStat.stat(path);
      if (stat.type != FileSystemEntityType.notFound &&
          now.difference(stat.modified).abs() < _ownerLife) {
        return true;
      }
    }
    return false;
  }

  /// Opens and locks [record], and returns it with its content. Null when
  /// another process holds the lock. Only for the isolate that has the
  /// claim of the part (and, on Windows, for [_ownerGone]).
  static Future<(RandomAccessFile, Map<String, Object?>)?> _lockRecord(
    File record,
  ) async {
    final RandomAccessFile raf;
    try {
      raf = await record.open(mode: FileMode.append);
    } on FileSystemException {
      return null;
    }
    try {
      await raf.lock(FileLock.exclusive, _lockAt, _lockAt + 1);
    } on FileSystemException {
      await raf.close();
      return null;
    }
    Map<String, Object?> content = const {};
    try {
      await raf.setPosition(0);
      final bytes = await raf.read(await raf.length());
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      if (decoded is Map<String, Object?>) content = decoded;
    } on FormatException {
      // Cut short by a crash: no usable record.
    } on FileSystemException {
      // Unreadable: no usable record.
    }
    return (raf, content);
  }

  /// Deletes the resumable part at [partPath], its record and this
  /// process's claim when no download holds them. Returns whether they were
  /// deleted.
  static Future<bool> _removeResumable(String partPath) async {
    final hold = await _hold(partPath);
    if (hold == null) return false;
    await hold.release(keep: false, part: File(partPath));
    return true;
  }

  /// Moves the verified file at [path] into place as [fileName] and stamps
  /// it with [sha256], so later loads compare its size and modification time
  /// with the stamp instead of hashing the whole file again. Returns the
  /// cached path.
  ///
  /// [path] is renamed when it can be. When it is on another volume, or
  /// [keepSource] is true, it is copied (through a `.part` file, then
  /// renamed), and without [keepSource] the source is deleted after the
  /// copy.
  ///
  /// The stamp describes the file as it was when its content was checked.
  /// For a file [hashOf] read (an import), that is its size and
  /// modification time before it was read: when they have changed since,
  /// nothing is moved and this throws a [FileSystemException]. For any
  /// other file (a `.part` file a download wrote and hashed as it wrote),
  /// it is the file as it is now, before it is moved. A file that changes
  /// between that and the stamp gets no stamp.
  Future<String> commit(
    String fileName,
    String path, {
    required String sha256,
    bool keepSource = false,
  }) async {
    final directory = await _resolveDirectory();
    await directory.create(recursive: true);
    final target = await _file(fileName);
    final source = File(path);
    final sourceKey = canonicalPath(path);
    final hashed = _hashed.containsKey(sourceKey);
    final seen = _hashed.remove(sourceKey);

    // The source now; for one [hashOf] read, only as it was then.
    Future<FileStat> unchanged() async {
      final stat = await source.stat();
      if (hashed &&
          (seen == null ||
              seen.$3 != sha256.toLowerCase() ||
              stat.size != seen.$1 ||
              stat.modified != seen.$2)) {
        throw FileSystemException(
          'The file changed while its SHA-256 was checked',
          path,
        );
      }
      return stat;
    }

    var moved = await unchanged();
    // An old stamp must never describe the new file.
    await _deleteQuietly(File('${target.path}$_stampSuffix'));
    Future<void> copy() async {
      final part = await openPart(fileName);
      await part.close();
      try {
        await source.copy(part.path);
        await unchanged();
        moved = await File(part.path).stat();
        await File(part.path).rename(target.path);
      } catch (_) {
        await part.discard();
        rethrow;
      }
    }

    if (keepSource) {
      await copy();
    } else {
      try {
        await source.rename(target.path);
      } on FileSystemException {
        // Another volume (or Windows refusing to replace a file): copy.
        await copy();
        await _deleteQuietly(source);
      }
    }
    await _writeStamp(target, sha256, moved.size, moved.modified);
    return target.path;
  }

  /// What [hashOf] saw of each file it read, by [canonicalPath]: its size
  /// and modification time before it was read, and its SHA-256. Null for a
  /// file that changed while it was read. Taken out by [stamp] and
  /// [commit].
  final Map<String, (int, DateTime, String)?> _hashed = {};

  /// Writes the verification stamp of [fileName] after [hashOf] read the
  /// cached file and found [sha256].
  ///
  /// The stamp holds [sha256] and the size and modification time the file
  /// had before it was read, and is only written when the file still has
  /// them. So nothing is written when [hashOf] has not read the file since
  /// the last stamp, found another SHA-256, or the file changed while or
  /// after it was read; and nothing through a link at the stamp's name.
  ///
  /// What a stamp detects later ([isStamped]) is a change of the file's
  /// size or modification time. It does not detect a rewrite with the same
  /// size that leaves the modification time as it was (set back, or made
  /// within the same tick of the file system's clock as the change before
  /// it): that needs the full hash, which the stamp is there to avoid.
  Future<void> stamp(String fileName, String sha256) async {
    final target = await _file(fileName);
    final seen = _hashed.remove(canonicalPath(target.path));
    if (seen == null || seen.$3 != sha256.toLowerCase()) return;
    await _writeStamp(target, sha256, seen.$1, seen.$2);
  }

  /// Writes the stamp of [target] for [sha256] when it has [size] and
  /// [modified] (what it had when its content was checked), and the stamp's
  /// name is not a link.
  Future<void> _writeStamp(
    File target,
    String sha256,
    int size,
    DateTime modified,
  ) async {
    final stampFile = File('${target.path}$_stampSuffix');
    if (await FileSystemEntity.isLink(stampFile.path)) return;
    final stat = await target.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size != size ||
        stat.modified != modified) {
      return;
    }
    await stampFile.writeAsString(
      '${sha256.toLowerCase()} $size ${modified.millisecondsSinceEpoch}',
      flush: true,
    );
  }

  /// Whether [fileName] carries a stamp for [sha256] and [size] that still
  /// matches its size and modification time.
  ///
  /// A stamp written in the same tick of the file system's clock as the
  /// file's last change (one second on HFS+ and FAT) cannot tell a later
  /// change in that tick apart, so it does not count: the file is hashed
  /// once more and stamped again, as git treats a "racily clean" file.
  Future<bool> isStamped(String fileName, String sha256, int size) async {
    final target = await _file(fileName);
    try {
      final stampFile = File('${target.path}$_stampSuffix');
      final stamp = await stampFile.readAsString();
      final stat = await target.stat();
      final stamped = await stampFile.stat();
      return stat.type == FileSystemEntityType.file &&
          stat.size == size &&
          stat.modified.isBefore(stamped.modified) &&
          stamp ==
              '${sha256.toLowerCase()} $size '
                  '${stat.modified.millisecondsSinceEpoch}';
    } on FileSystemException {
      return false;
    }
  }

  /// The size and SHA-256 of the file at [path], read in chunks (the file
  /// is never held whole in memory). Null when there is no such file.
  ///
  /// The size and modification time the file had before it was read are
  /// kept for [stamp] and [commit], which only stamp a file that still has
  /// them; a file that changed while it was read gets no stamp.
  Future<(int, String)?> hashOf(String path) async {
    final key = canonicalPath(path);
    _hashed.remove(key);
    final hash = ModelSha256();
    final FileStat before;
    try {
      before = await FileStat.stat(path);
      await for (final chunk in File(path).openRead()) {
        hash.add(chunk);
      }
    } on FileSystemException {
      return null;
    }
    final length = hash.length;
    final sha256 = hash.closeHex();
    final after = await FileStat.stat(path);
    _hashed[key] =
        before.type == FileSystemEntityType.file &&
            before.size == length &&
            after.size == length &&
            after.modified == before.modified
        ? (length, before.modified, sha256)
        : null;
    return (length, sha256);
  }

  /// Deletes the `.part` files of [fileName] that were last written to more
  /// than [age] ago: a process killed mid-download leaves them behind.
  /// Returns how many were deleted.
  ///
  /// A `.part` file still being written is left alone: this isolate's own
  /// open ones are skipped, and another isolate's or process's live
  /// download writes to its file far more often than [age] (a download that
  /// stalls for longer than its timeout fails).
  ///
  /// The resumable part ([openResumablePart]) for [sha256] is kept for
  /// [resumableAge] (default: [age]); a resumable part of any other
  /// version of the file can never be continued and goes at once. One that
  /// a download holds is never deleted, and one whose owner died is deleted
  /// as [openResumablePart] would take it. The claims other processes left
  /// next to a part go with it, or once neither they nor the part have been
  /// written for an hour.
  ///
  /// A `.part` file is only ever taken for [fileName]'s when the name
  /// before its suffix is exactly [fileName]: the suffix of a resumable
  /// part has 16 hex digits and the random suffix of any other at most 8,
  /// so `model.1.<16 hex digits>.part` is the resumable part of `model.1`
  /// and never a part of `model`.
  Future<int> removeStaleParts(
    String fileName,
    Duration age, {
    String? sha256,
    Duration? resumableAge,
  }) async {
    final directory = await _resolveDirectory();
    final separator = Platform.pathSeparator;
    final names = {fileName};
    final current = sha256 == null
        ? null
        : '$fileName.${sha256.toLowerCase().substring(0, 16)}.part';
    // Each resumable part met, and whether it was removed.
    final resumables = <String, bool>{};
    var removed = 0;
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final path = entity.path;
        final name = _nameOf(path);
        final resumable = _resumableOf(name, names);
        if (resumable != null) {
          final partPath = '${directory.path}$separator${resumable.part}';
          var gone = resumables[partPath];
          if (gone == null) {
            var keep = false;
            if (resumable.part == current) {
              try {
                // The part's own time: its record is written once, at the
                // start, and the part at every write.
                final part = File(partPath);
                final modified = await part.exists()
                    ? (await part.stat()).modified
                    : (await entity.stat()).modified;
                keep =
                    DateTime.now().difference(modified) < (resumableAge ?? age);
              } on FileSystemException {
                keep = true;
              }
            }
            gone = !keep && await _removeResumable(partPath);
            resumables[partPath] = gone;
            if (gone) removed++;
          }
          await _sweepClaim(entity, resumable, partPath, gone);
          continue;
        }
        if (!_isPartOf(name, names) ||
            _openParts.contains(canonicalPath(path))) {
          continue;
        }
        try {
          final modified = (await entity.stat()).modified;
          if (DateTime.now().difference(modified) < age) continue;
          await entity.delete();
          removed++;
        } on FileSystemException {
          // Gone meanwhile, or still open (Windows): not ours to remove.
        }
      }
    } on FileSystemException {
      // Nothing cached yet.
    }
    return removed;
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Already gone.
    }
  }

  /// Removes the files named [fileNames], their verification stamps and the
  /// `.part` files a write of one of them left behind
  /// (`<name>.<pid>.<suffix>.part`, after a crash), with the resumable
  /// `<name>.<sha>.part` files, their `.part.json` records and their
  /// `.part.<pid>.lock` claims.
  ///
  /// A `.part` file this isolate has open is left alone. So is a resumable
  /// part a running download holds, with its record and claim: one this
  /// isolate holds, one whose record another process has locked, and one
  /// claimed by another isolate of this process that wrote to it within
  /// the last hour. A resumable part whose owner died is removed: at once
  /// when that owner had another process id, and when it had this process's
  /// id (a killed app's next run can get the same one), by a clear made
  /// more than an hour after the part was last written, since until then
  /// it cannot be told from a live isolate's.
  ///
  /// Nothing else in the folder is touched: it may be the app's own folder
  /// (passed as `cacheDirectory:`) or hold another package's files.
  Future<void> clear(Iterable<String> fileNames) async {
    final names = fileNames.toSet();
    if (names.isEmpty) return;
    await _clearIn(await _resolveDirectory(), names);
  }

  /// Removes the files named [fileNames], as [clear] does, from the folder
  /// this package's releases cached in on Windows before the cache moved to
  /// `%LOCALAPPDATA%` (see [legacyFolder]), in every release folder there,
  /// then the release and package folders when they are left empty.
  ///
  /// Does nothing for a cache in a folder passed as `cacheDirectory:`, or
  /// when there is no such folder. Never throws.
  Future<void> clearLegacy(Iterable<String> fileNames) async {
    final names = fileNames.toSet();
    if (_customDirectory != null || names.isEmpty) return;
    try {
      final root = legacyFolder();
      // Never the current cache, should the two folders ever be the same.
      if (root == null ||
          canonicalPath(root) == canonicalPath(appFolder().path)) {
        return;
      }
      final package = Directory('$root${Platform.pathSeparator}$packageName');
      final releases = await package
          .list(followLinks: false)
          .where((e) => e is Directory)
          .cast<Directory>()
          .toList();
      for (final release in releases) {
        await _clearIn(release, names);
        await _deleteIfEmpty(release);
      }
      await _deleteIfEmpty(package);
    } on Exception {
      // Not there, or in use: the files are only left behind.
    }
  }

  static Future<void> _deleteIfEmpty(Directory directory) async {
    try {
      if (await directory.list().isEmpty) await directory.delete();
    } on FileSystemException {
      // Not empty after all, or gone.
    }
  }

  /// The folder caches used on Windows before 4.5.0 (`path_provider`'s
  /// application support folder, under the roaming AppData), or null on
  /// other platforms. Replaceable in tests.
  static String? Function() legacyFolder = _windowsLegacyFolder;

  static String? _windowsLegacyFolder() {
    if (!Platform.isWindows) return null;
    final roaming = Platform.environment['APPDATA'];
    if (roaming == null || roaming.isEmpty) return null;
    final executable = Platform.resolvedExecutable;
    final (company, product) = readWindowsVersionNames(executable);
    return legacyWindowsSupportFolder(
      roamingAppData: roaming,
      executable: executable,
      company: company,
      product: product,
    );
  }

  Future<void> _clearIn(Directory directory, Set<String> names) async {
    final separator = Platform.pathSeparator;
    // Each resumable part met, and whether it was removed.
    final resumables = <String, bool>{};
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final path = entity.path;
        final name = _nameOf(path);
        if (_openParts.contains(canonicalPath(path))) continue;
        final resumable = _resumableOf(name, names);
        if (resumable != null) {
          final partPath = '${directory.path}$separator${resumable.part}';
          var gone = resumables[partPath];
          if (gone == null) {
            try {
              gone = await _removeResumable(partPath);
            } on FileSystemException {
              // In use: left for the next clear.
              gone = false;
            }
            resumables[partPath] = gone;
          }
          await _sweepClaim(entity, resumable, partPath, gone);
          continue;
        }
        if (names.contains(name) ||
            _isPartOf(name, names) ||
            _isStampOf(name, names)) {
          try {
            await entity.delete();
          } on PathNotFoundException {
            // Removed by another process meanwhile.
          }
        }
      }
    } on PathNotFoundException {
      // Nothing cached yet.
    }
  }

  /// The shape of the `.part` files [write] and [openPart] create:
  /// `.<pid>.<hex>.part`, with at most 8 hex digits (a 32-bit number), so
  /// that the 16 of a resumable part are never taken for them.
  static final RegExp _partSuffix = RegExp(r'\.[0-9]+\.[0-9a-f]{1,8}\.part$');

  /// Whether [name] is a `.part` file [write] made for one of [names].
  static bool _isPartOf(String name, Set<String> names) {
    final match = _partSuffix.firstMatch(name);
    return match != null && names.contains(name.substring(0, match.start));
  }

  /// The shape of a resumable part and of the files next to it:
  /// `.<16 hex digits>.part`, then nothing, `.json` (its record),
  /// `.<pid>.lock` (a claim) or `.<pid>.lock.new` (a claim being put in
  /// place).
  static final RegExp _resumableSuffix = RegExp(
    r'(\.[0-9a-f]{16}\.part)(?:\.json|\.([0-9]+)\.lock(\.new)?)?$',
  );

  /// When [name] is a resumable part of one of [names], or its record or a
  /// claim of it: the name of the part and, for a claim, the process id in
  /// its name and whether it is one being put in place. Null otherwise.
  static ({String part, String? claimant, bool pending})? _resumableOf(
    String name,
    Set<String> names,
  ) {
    final match = _resumableSuffix.firstMatch(name);
    if (match == null || !names.contains(name.substring(0, match.start))) {
      return null;
    }
    return (
      part: name.substring(0, match.start) + match.group(1)!,
      claimant: match.group(2),
      pending: match.group(3) != null,
    );
  }

  /// Deletes the claim [entity] (nothing for a part or a record) when its
  /// part at [partPath] was just removed ([gone]), or when neither it nor
  /// the part has been written for [_ownerLife]: its process is gone, or
  /// has long finished.
  ///
  /// Never this process's own claim: only its holder gives it up, and only
  /// [_claim] replaces a dead one, so that no isolate loses a claim it has
  /// just taken. A process whose claim is deleted here while it takes the
  /// part finds out before it writes ([_Hold.stillHeld]).
  static Future<void> _sweepClaim(
    File entity,
    ({String part, String? claimant, bool pending}) resumable,
    String partPath,
    bool gone,
  ) async {
    final claimant = resumable.claimant;
    if (claimant == null) return;
    if (claimant == '$pid' && !resumable.pending) return;
    if (gone || await _ownerGone(entity.path, partPath)) {
      await _deleteQuietly(entity);
    }
  }

  static bool _isStampOf(String name, Set<String> names) =>
      name.endsWith(_stampSuffix) &&
      names.contains(name.substring(0, name.length - _stampSuffix.length));

  /// The folder the files are stored in.
  Future<String> directoryPath() async => (await _resolveDirectory()).path;

  Future<File> _file(String fileName) async => File(
    '${(await _resolveDirectory()).path}${Platform.pathSeparator}$fileName',
  );

  Future<Directory> _resolveDirectory() => _directory ??= _createDirectory();

  Future<Directory> _createDirectory() async {
    final custom = _customDirectory;
    if (custom != null) return Directory(custom);
    final folder = appFolder();
    final note = folder.note;
    if (note != null && _reported.add(note)) {
      // A fallback folder: say so once, in the app's log.
      // ignore: avoid_print
      print('Model cache: ${folder.path} is used because $note.');
    }
    final separator = Platform.pathSeparator;
    return Directory(
      '${folder.path}$separator$packageName$separator$releaseTag',
    );
  }

  static final Set<String> _reported = {};

  /// The app folder of this device (see [resolveModelAppFolder]).
  static ModelAppFolder appFolder() => resolveModelAppFolder(
    operatingSystem: Platform.operatingSystem,
    environment: Platform.environment,
    systemTemp: Directory.systemTemp.path,
    executable: Platform.resolvedExecutable,
    readText: (path) {
      final file = File(path);
      return file.existsSync() ? file.readAsStringSync() : null;
    },
  );
}

/// A [ModelPartSink] over a `.part` file, so a download is never held whole
/// in memory.
///
/// Chunks are gathered into one reused buffer of [_bufferBytes] and written
/// a buffer at a time: an asynchronous write copies what it is given, and a
/// write per network chunk (often a view into a socket buffer, copied once
/// more) made the heap of a fast download grow by about 100 MB before the
/// garbage collector caught up, against about 40 MB this way.
class _FileSink implements ModelPartSink {
  _FileSink(this._file, this._raf, [this._length = 0]);

  static const int _bufferBytes = 1 << 20;

  final File _file;
  final RandomAccessFile _raf;
  final Uint8List _buffer = Uint8List(_bufferBytes);
  int _buffered = 0;
  int _length;
  bool _closed = false;

  @override
  String get path => _file.path;

  @override
  int get length => _length;

  @override
  Future<void>? add(List<int> chunk) {
    _length += chunk.length;
    if (_buffered + chunk.length < _bufferBytes) {
      _buffer.setRange(_buffered, _buffered + chunk.length, chunk);
      _buffered += chunk.length;
      return null;
    }
    return _addAndWrite(chunk);
  }

  Future<void> _addAndWrite(List<int> chunk) async {
    var at = 0;
    while (at < chunk.length) {
      final take = chunk.length - at < _bufferBytes - _buffered
          ? chunk.length - at
          : _bufferBytes - _buffered;
      _buffer.setRange(_buffered, _buffered + take, chunk, at);
      _buffered += take;
      at += take;
      if (_buffered == _bufferBytes) await _writeBuffer();
    }
  }

  Future<void> _writeBuffer() async {
    if (_buffered == 0) return;
    final count = _buffered;
    _buffered = 0;
    await _raf.writeFrom(_buffer, 0, count);
  }

  @override
  Future<void> reset() async {
    _buffered = 0;
    await _raf.truncate(0);
    await _raf.setPosition(0);
    _length = 0;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    ModelCache._openParts.remove(ModelCache.canonicalPath(_file.path));
    try {
      await _writeBuffer();
      await _raf.flush();
    } finally {
      await _raf.close();
    }
  }

  @override
  Future<void> discard() async {
    // Nothing left to write for a file about to be deleted.
    _buffered = 0;
    try {
      await close();
    } on FileSystemException {
      // Closing failed (a full disk); delete it anyway.
    }
    await ModelCache._deleteQuietly(_file);
  }
}

/// A resumable part this isolate holds: its claim file and its locked
/// record (see [ModelCache.openResumablePart]).
class _Hold {
  _Hold(this.key, this.claim, this.record, this.recordRaf, this.recorded);

  /// The part's [ModelCache.canonicalPath], in [ModelCache._heldResumables].
  final String key;

  /// The claim file, which holds [ModelCache._owner].
  final File claim;

  /// The record file, and its open, locked handle.
  final File record;
  final RandomAccessFile recordRaf;

  /// What the record held when it was locked.
  final Map<String, Object?> recorded;

  /// Whether the claim still names this isolate. False once another
  /// download has taken the part over (it took this isolate's owner for a
  /// dead one) or a clean-up has removed the claim: the part, the record
  /// and the claim are then another download's, and are left alone.
  Future<bool> stillHeld() async {
    try {
      return await claim.readAsString() == ModelCache._owner;
    } on Exception {
      return false;
    }
  }

  /// Gives the part up. Unless [keep], deletes [part] and the record. The
  /// record is closed first (Windows cannot delete an open file) and after
  /// the part (while it is locked, no other process takes the part); the
  /// claim goes last, so that no other isolate takes the part before the
  /// rest is done. When the claim is no longer this isolate's, nothing is
  /// deleted.
  ///
  /// Closing the record drops the lock this whole process has on it (on
  /// Android, iOS, macOS and Linux), which is this isolate's: no other
  /// isolate opens the record without the claim.
  Future<void> release({required bool keep, File? part}) async {
    try {
      final held = await stillHeld();
      if (held && !keep && part != null) await ModelCache._deleteQuietly(part);
      try {
        await recordRaf.close();
      } on FileSystemException {
        // Closed already.
      }
      if (held) {
        if (!keep) await ModelCache._deleteQuietly(record);
        await ModelCache._deleteQuietly(claim);
      }
    } finally {
      ModelCache._heldResumables.remove(key);
    }
  }
}

/// The resumable part of [ModelCache.openResumablePart]: a [_FileSink] that
/// starts after the bytes the file holds, and holds the claim of the part
/// and the lock of its record until it is kept, discarded or finished.
///
/// Before every write to the file it checks that the claim is still this
/// isolate's, and throws a [FileSystemException] when it is not: another
/// download has taken the part over, and from then on this sink changes and
/// deletes nothing.
class _ResumablePart extends _FileSink implements ModelResumablePartSink {
  _ResumablePart(
    super._file,
    super._raf,
    super._length,
    this._hold,
    this._sha256,
    this._size,
    this._origin,
  );

  final _Hold _hold;
  final String _sha256;
  final int _size;
  ({Uri uri, String? validator})? _origin;
  bool _released = false;

  @override
  ({Uri uri, String? validator})? get origin => _origin;

  @override
  Future<ModelSha256> hashHeld() async {
    final hash = ModelSha256();
    final held = _length - _buffered;
    final chunk = Uint8List(1 << 20);
    await _raf.setPosition(0);
    var at = 0;
    while (at < held) {
      final count = await _raf.readInto(
        chunk,
        0,
        held - at < chunk.length ? held - at : chunk.length,
      );
      if (count == 0) break;
      hash.add(Uint8List.sublistView(chunk, 0, count));
      at += count;
    }
    await _raf.setPosition(held);
    return hash;
  }

  Future<void> _checkHeld() async {
    if (!await _hold.stillHeld()) {
      throw FileSystemException(
        'Another download took over this .part file',
        _file.path,
      );
    }
  }

  @override
  Future<void> _writeBuffer() async {
    if (_buffered == 0) return;
    await _checkHeld();
    await super._writeBuffer();
  }

  @override
  Future<void> reset() async {
    await _checkHeld();
    await super.reset();
  }

  @override
  Future<void> recordStart(Uri uri, String? validator) async {
    await _checkHeld();
    _origin = (uri: uri, validator: validator);
    await _writeRecord();
  }

  /// Writes the record: the owner while open, and the origin of the bytes.
  Future<void> _writeRecord({bool owned = true}) async {
    final origin = _origin;
    final content = jsonEncode({
      if (owned) 'owner': ModelCache._owner,
      'sha256': _sha256,
      'size': _size,
      if (origin != null) 'url': origin.uri.toString(),
      if (origin != null) 'validator': origin.validator,
    });
    final record = _hold.recordRaf;
    await record.truncate(0);
    await record.setPosition(0);
    await record.writeString(content);
    await record.flush();
  }

  @override
  Future<void> keep() async {
    try {
      await close();
    } finally {
      await _release(keep: _length > 0);
    }
  }

  @override
  Future<void> discard() async {
    // Nothing left to write for a file about to be deleted.
    _buffered = 0;
    try {
      await close();
    } on FileSystemException {
      // Closing failed (a full disk); delete it anyway.
    }
    await _release(keep: false);
  }

  @override
  Future<void> finish() async {
    await close();
    await _release(keep: false);
  }

  /// Gives the part up: kept with its record, or deleted with it. Nothing
  /// is written or deleted when another download has taken the part over.
  Future<void> _release({required bool keep}) async {
    if (_released) return;
    _released = true;
    if (keep && await _hold.stillHeld()) {
      try {
        await _writeRecord(owned: false);
      } on FileSystemException {
        // The owner stays recorded: other isolates of a process with this
        // id leave the part alone until it has gone unwritten for
        // [ModelCache._ownerLife].
      }
    }
    await _hold.release(keep: keep, part: _file);
  }
}
