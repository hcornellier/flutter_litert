import 'dart:ffi';

/// `CompanyName` and `ProductName` from the version resource of the
/// executable at [path] (US English, code page 1252 then Unicode, the blocks
/// `path_provider_windows` reads), each null when missing. Never throws:
/// both are null when the resource cannot be read. Windows only.
(String?, String?) readWindowsVersionNames(String path) {
  final allocated = <Pointer<Void>>[];
  Pointer<Void> Function(Pointer<Void>)? localFree;
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final version = DynamicLibrary.open('version.dll');
    final localAlloc = kernel32
        .lookupFunction<
          Pointer<Void> Function(Uint32, IntPtr),
          Pointer<Void> Function(int, int)
        >('LocalAlloc');
    localFree = kernel32
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>)
        >('LocalFree');
    final infoSize = version
        .lookupFunction<
          Uint32 Function(Pointer<Uint16>, Pointer<Uint32>),
          int Function(Pointer<Uint16>, Pointer<Uint32>)
        >('GetFileVersionInfoSizeW');
    final info = version
        .lookupFunction<
          Int32 Function(Pointer<Uint16>, Uint32, Uint32, Pointer<Uint8>),
          int Function(Pointer<Uint16>, int, int, Pointer<Uint8>)
        >('GetFileVersionInfoW');
    final query = version
        .lookupFunction<
          Int32 Function(
            Pointer<Uint8>,
            Pointer<Uint16>,
            Pointer<Pointer<Uint16>>,
            Pointer<Uint32>,
          ),
          int Function(
            Pointer<Uint8>,
            Pointer<Uint16>,
            Pointer<Pointer<Uint16>>,
            Pointer<Uint32>,
          )
        >('VerQueryValueW');

    Pointer<T> alloc<T extends NativeType>(int bytes) {
      final p = localAlloc(0x40 /* LPTR: fixed, zeroed */, bytes);
      if (p.address == 0) throw StateError('LocalAlloc failed');
      allocated.add(p);
      return p.cast<T>();
    }

    Pointer<Uint16> wide(String s) {
      final p = alloc<Uint16>((s.length + 1) * 2);
      for (var i = 0; i < s.length; i++) {
        p[i] = s.codeUnitAt(i);
      }
      return p;
    }

    final file = wide(path);
    final unused = alloc<Uint32>(4);
    final size = infoSize(file, unused);
    if (size == 0) return (null, null);
    final block = alloc<Uint8>(size);
    if (info(file, 0, size, block) == 0) return (null, null);
    final value = alloc<Pointer<Uint16>>(8);
    final length = alloc<Uint32>(4);

    String? read(String key) {
      for (final codePage in const ['04e4', '04b0']) {
        final found = query(
          block,
          wide('\\StringFileInfo\\0409$codePage\\$key'),
          value,
          length,
        );
        if (found == 0 || value.value.address == 0) continue;
        final units = <int>[];
        for (var i = 0; i < length.value; i++) {
          final unit = value.value[i];
          if (unit == 0) break;
          units.add(unit);
        }
        return String.fromCharCodes(units);
      }
      return null;
    }

    return (read('CompanyName'), read('ProductName'));
  } catch (_) {
    return (null, null);
  } finally {
    final free = localFree;
    if (free != null) {
      for (final p in allocated) {
        free(p);
      }
    }
  }
}
