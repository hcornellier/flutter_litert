/*
 * Copyright 2026 flutter_litert authors. All Rights Reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *             http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

// PROOF OF CONCEPT. Stub used where dart:ffi is unavailable (web), so that
// importing package:flutter_litert/litert_core.dart still compiles there.

import 'dart:typed_data';

import '../compiled_model/compiled_model_types.dart';

/// Which native runtime backs a [LiteRtCoreCompiledModel].
enum CompiledModelBackend {
  /// flutter_litert's own FFI bindings and bundled libLiteRt.
  flutterLitert,

  /// `package:litert`.
  litertCore,
}

/// **Experimental, proof of concept.** Unavailable on this platform.
final class LiteRtCoreCompiledModel {
  LiteRtCoreCompiledModel._();

  /// Always false on this platform.
  static bool get isSupported => false;

  /// Always throws [UnsupportedError] on this platform.
  static LiteRtCoreCompiledModel fromFile(
    String path, {
    CompiledModelConfig config = const CompiledModelConfig.cpu(),
    int? numThreads,
  }) => throw _unsupported();

  /// Always throws [UnsupportedError] on this platform.
  static LiteRtCoreCompiledModel fromBuffer(
    Uint8List bytes, {
    CompiledModelConfig config = const CompiledModelConfig.cpu(),
    int? numThreads,
  }) => throw _unsupported();

  /// Always throws [UnsupportedError] on this platform.
  static Future<LiteRtCoreCompiledModel> fromBufferAsync(
    Uint8List bytes, {
    CompiledModelConfig config = const CompiledModelConfig.cpu(),
    int? numThreads,
  }) async => throw _unsupported();

  static UnsupportedError _unsupported() => UnsupportedError(
    'The package:litert CPU backend requires dart:ffi (desktop only).',
  );

  /// Always null on this platform.
  static String? get runtimeAbiVersion => null;

  // The members below mirror the native implementation so code that uses
  // them compiles everywhere; no instance can exist on this platform.

  /// Unreachable on this platform.
  CompiledModelBackend get backend => CompiledModelBackend.litertCore;

  /// Unreachable on this platform.
  int get inputCount => throw _unsupported();

  /// Unreachable on this platform.
  int get outputCount => throw _unsupported();

  /// Unreachable on this platform.
  List<int> get inputByteSizes => throw _unsupported();

  /// Unreachable on this platform.
  List<int> get outputByteSizes => throw _unsupported();

  /// Unreachable on this platform.
  TensorBufferMode get tensorBufferMode => TensorBufferMode.managed;

  /// Unreachable on this platform.
  CompiledModelConfig get requestedConfig => throw _unsupported();

  /// Unreachable on this platform.
  Set<Accelerator> get accelerators => const {Accelerator.cpu};

  /// Unreachable on this platform.
  Set<Accelerator> get requestedAccelerators => const {Accelerator.cpu};

  /// Unreachable on this platform.
  bool get didFallback => false;

  /// Unreachable on this platform.
  bool get isFullyAccelerated => throw _unsupported();

  /// Unreachable on this platform.
  List<Float32List> run(List<Float32List> inputs) => throw _unsupported();

  /// Unreachable on this platform.
  Future<List<Float32List>> runAsync(List<Float32List> inputs) async =>
      throw _unsupported();

  /// Unreachable on this platform.
  void close() {}
}
