import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'model_app_folder.dart';
import 'model_fetch.dart' show ModelPartSink;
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

  /// The `.part` files this process has open, which [removeStaleParts] and
  /// [clear] leave alone.
  static final Set<String> _openParts = {};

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
    _openParts.add(part.path);
    return _FileSink(part, raf);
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
    // An old stamp must never describe the new file.
    await _deleteQuietly(File('${target.path}$_stampSuffix'));
    Future<void> copy() async {
      final part = await openPart(fileName);
      await part.close();
      try {
        await source.copy(part.path);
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
    await stamp(fileName, sha256);
    return target.path;
  }

  /// Writes the verification stamp of [fileName], whose content the caller
  /// has checked against [sha256].
  Future<void> stamp(String fileName, String sha256) async {
    final target = await _file(fileName);
    final stat = await target.stat();
    await File('${target.path}$_stampSuffix').writeAsString(
      '${sha256.toLowerCase()} ${stat.size} '
      '${stat.modified.millisecondsSinceEpoch}',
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
  Future<(int, String)?> hashOf(String path) async {
    final hash = ModelSha256();
    try {
      await for (final chunk in File(path).openRead()) {
        hash.add(chunk);
      }
    } on FileSystemException {
      return null;
    }
    return (hash.length, hash.closeHex());
  }

  /// Deletes the `.part` files of [fileName] that were last written to more
  /// than [age] ago: a process killed mid-download leaves them behind.
  /// Returns how many were deleted.
  ///
  /// A `.part` file still being written is left alone: this process's own
  /// open ones are skipped, and another process's live download writes to
  /// its file far more often than [age] (a download that stalls for longer
  /// than its timeout fails).
  Future<int> removeStaleParts(String fileName, Duration age) async {
    final directory = await _resolveDirectory();
    final separator = Platform.pathSeparator;
    final names = {fileName};
    var removed = 0;
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final path = entity.path;
        final name = path.substring(path.lastIndexOf(separator) + 1);
        if (!_isPartOf(name, names) || _openParts.contains(path)) continue;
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
  /// (`<name>.<pid>.<suffix>.part`, after a crash). A `.part` file this
  /// process is still writing is left alone.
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
          root.toLowerCase() == appFolder().path.toLowerCase()) {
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
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final path = entity.path;
        final name = path.substring(path.lastIndexOf(separator) + 1);
        if (_openParts.contains(path)) continue;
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

  /// The shape of the `.part` files [write] creates: `.<pid>.<hex>.part`.
  static final RegExp _partSuffix = RegExp(r'\.[0-9]+\.[0-9a-f]+\.part$');

  /// Whether [name] is a `.part` file [write] made for one of [names].
  static bool _isPartOf(String name, Set<String> names) {
    final match = _partSuffix.firstMatch(name);
    return match != null && names.contains(name.substring(0, match.start));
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
  _FileSink(this._file, this._raf);

  static const int _bufferBytes = 1 << 20;

  final File _file;
  final RandomAccessFile _raf;
  final Uint8List _buffer = Uint8List(_bufferBytes);
  int _buffered = 0;
  int _length = 0;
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
    ModelCache._openParts.remove(_file.path);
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
