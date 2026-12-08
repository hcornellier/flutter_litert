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

// PROOF OF CONCEPT. See doc/poc_litert_core.md.
//
// A CPU-only CompiledModel backend that delegates model loading, compilation
// and inference to the pure-Dart `package:litert` instead of flutter_litert's
// own hand-written FFI bindings and libLiteRt loader. It mirrors the subset of
// flutter_litert's `CompiledModel` API that is meaningful on the CPU, so
// callers can switch between the two by changing the factory they call.

import 'dart:io';
import 'dart:typed_data';

import 'package:litert/litert.dart' as lrt;

import '../compiled_model/compiled_model_types.dart';

/// Which native runtime backs a [LiteRtCoreCompiledModel].
///
/// Only [litertCore] exists today. The enum is here so that diagnostics and
/// benchmarks can label results without string matching.
enum CompiledModelBackend {
  /// flutter_litert's own FFI bindings and bundled libLiteRt (the default
  /// `CompiledModel` class; not produced by this library).
  flutterLitert,

  /// `package:litert` (CPU only, libLiteRt delivered as a Dart native asset).
  litertCore,
}

/// **Experimental, proof of concept.** A CPU-only compiled model backed by
/// `package:litert`.
///
/// This is opt-in: nothing in flutter_litert creates one unless the caller
/// imports `package:flutter_litert/litert_core.dart` and calls one of the
/// factories below. The default `CompiledModel` (GPU, NPU, web, Play
/// services) is untouched.
///
/// Only desktop platforms (Linux, macOS, Windows) are accepted, only the
/// [CompiledModelPolicy.cpu] policy, and only [TensorBufferMode.managed]
/// buffers, because `package:litert` 0.1.x ships CPU-only runtimes.
final class LiteRtCoreCompiledModel {
  LiteRtCoreCompiledModel._(
    this._model,
    this._inputBuffers,
    this._outputBuffers,
    this._inputByteSizes,
    this._outputByteSizes,
    this._requestedConfig,
  );

  final lrt.CompiledModel _model;
  final List<lrt.TensorBuffer> _inputBuffers;
  final List<lrt.TensorBuffer> _outputBuffers;
  final List<int> _inputByteSizes;
  final List<int> _outputByteSizes;
  final CompiledModelConfig _requestedConfig;
  bool _closed = false;

  /// Whether this backend can be used on the current platform.
  static bool get isSupported =>
      Platform.isLinux || Platform.isMacOS || Platform.isWindows;

  /// One LiteRT environment per isolate, shared by every model, like the
  /// default backend does. It lives for the isolate's lifetime.
  static final lrt.Environment _environment = lrt.Environment.create();

  /// ABI version string reported by the libLiteRt that `package:litert`
  /// loaded (for diagnostics), or null when that library does not export
  /// `LiteRtGetRuntimeAbiVersion`. LiteRT 2.3.0, the release flutter_litert
  /// bundles on desktop, does not, so this is null when `package:litert` is
  /// pointed at flutter_litert's library (`buildMode: system`).
  static String? get runtimeAbiVersion {
    try {
      return lrt.runtimeAbiVersion;
    } on ArgumentError {
      // @Native symbol lookup failure.
      return null;
    }
  }

  /// Creates a CPU compiled model from a model file.
  ///
  /// [numThreads] is forwarded to LiteRT's CPU options; null keeps LiteRT's
  /// default, which is what the default backend uses.
  static LiteRtCoreCompiledModel fromFile(
    String path, {
    CompiledModelConfig config = const CompiledModelConfig.cpu(),
    int? numThreads,
  }) {
    _checkSupported(config);
    final model = lrt.CompiledModel.fromFile(
      path,
      environment: _environment,
      options: _options(numThreads),
    );
    return _wrap(model, config);
  }

  /// Creates a CPU compiled model from model bytes.
  static LiteRtCoreCompiledModel fromBuffer(
    Uint8List bytes, {
    CompiledModelConfig config = const CompiledModelConfig.cpu(),
    int? numThreads,
  }) {
    _checkSupported(config);
    final model = lrt.CompiledModel.fromBuffer(
      bytes,
      environment: _environment,
      options: _options(numThreads),
    );
    return _wrap(model, config);
  }

  /// Async variant of [fromBuffer], for API parity with `CompiledModel`.
  /// Compilation still runs synchronously inside this call.
  static Future<LiteRtCoreCompiledModel> fromBufferAsync(
    Uint8List bytes, {
    CompiledModelConfig config = const CompiledModelConfig.cpu(),
    int? numThreads,
  }) async => fromBuffer(bytes, config: config, numThreads: numThreads);

  static lrt.CompiledModelOptions _options(int? numThreads) =>
      lrt.CompiledModelOptions(
        accelerators: const {lrt.Accelerator.cpu},
        cpuOptions: numThreads == null
            ? null
            : lrt.CpuOptions(numThreads: numThreads),
      );

  static void _checkSupported(CompiledModelConfig config) {
    if (!isSupported) {
      throw UnsupportedError(
        'The package:litert CPU backend is enabled on desktop (Linux, macOS, '
        'Windows) only in this proof of concept; '
        '${Platform.operatingSystem} is not supported.',
      );
    }
    if (config.policy != CompiledModelPolicy.cpu) {
      throw ArgumentError.value(
        config.policy,
        'config.policy',
        'The package:litert backend is CPU only; use CompiledModelPolicy.cpu '
            'or the default CompiledModel for GPU/NPU',
      );
    }
    if (config.tensorBufferMode != TensorBufferMode.managed) {
      throw ArgumentError.value(
        config.tensorBufferMode,
        'config.tensorBufferMode',
        'The package:litert backend supports managed buffers only',
      );
    }
  }

  static LiteRtCoreCompiledModel _wrap(
    lrt.CompiledModel model,
    CompiledModelConfig config,
  ) {
    List<lrt.TensorBuffer>? inputs;
    List<lrt.TensorBuffer>? outputs;
    try {
      final signature = model.signature();
      for (final tensor in [...signature.inputs, ...signature.outputs]) {
        final elementType = tensor.type?.elementType;
        if (elementType != lrt.ElementType.float32) {
          throw UnsupportedError(
            'CompiledModel.run supports Float32 tensors only; '
            "'${tensor.name}' is ${elementType ?? 'unranked'}.",
          );
        }
      }
      // Allocate the managed I/O buffers once, as the default backend does,
      // so run() only locks, copies and dispatches.
      inputs = model.createInputBuffers();
      outputs = model.createOutputBuffers();
      return LiteRtCoreCompiledModel._(
        model,
        inputs,
        outputs,
        [for (final b in inputs) b.packedSize],
        [for (final b in outputs) b.packedSize],
        config,
      );
    } catch (_) {
      for (final b in [...?inputs, ...?outputs]) {
        b.dispose();
      }
      model.dispose();
      rethrow;
    }
  }

  /// The runtime that backs this model.
  CompiledModelBackend get backend => CompiledModelBackend.litertCore;

  /// Number of input tensors for the default signature.
  int get inputCount => _inputByteSizes.length;

  /// Number of output tensors for the default signature.
  int get outputCount => _outputByteSizes.length;

  /// Byte size of each input tensor, index-aligned with [run].
  List<int> get inputByteSizes => List.unmodifiable(_inputByteSizes);

  /// Byte size of each output tensor, index-aligned with [run]'s result.
  List<int> get outputByteSizes => List.unmodifiable(_outputByteSizes);

  /// Always [TensorBufferMode.managed].
  TensorBufferMode get tensorBufferMode => TensorBufferMode.managed;

  /// The configuration this model was created with.
  CompiledModelConfig get requestedConfig => _requestedConfig;

  /// Always `{Accelerator.cpu}`.
  Set<Accelerator> get accelerators => const {Accelerator.cpu};

  /// Always `{Accelerator.cpu}`.
  Set<Accelerator> get requestedAccelerators => const {Accelerator.cpu};

  /// Always false: there is no fallback on a CPU-only backend.
  bool get didFallback => false;

  /// Whether LiteRT reports the whole graph as accelerated.
  bool get isFullyAccelerated {
    _ensureOpen();
    try {
      return _model.isFullyAccelerated;
    } catch (_) {
      return false;
    }
  }

  /// Runs inference with Float32 inputs and returns Float32 outputs.
  List<Float32List> run(List<Float32List> inputs) {
    _ensureOpen();
    if (inputs.length != inputCount) {
      throw ArgumentError.value(
        inputs.length,
        'inputs.length',
        'Expected $inputCount input tensors.',
      );
    }
    for (var i = 0; i < inputCount; i++) {
      final expectedFloats = _inputByteSizes[i] ~/ Float32List.bytesPerElement;
      if (inputs[i].length != expectedFloats) {
        throw ArgumentError.value(
          inputs[i].length,
          'inputs[$i].length',
          'Expected $expectedFloats float32 values.',
        );
      }
      _inputBuffers[i].writeFloat32(inputs[i]);
    }
    _model.run(inputs: _inputBuffers, outputs: _outputBuffers);
    return [for (final b in _outputBuffers) b.readFloat32()];
  }

  /// API-parity async run. Unlike the default backend, the PoC does not move
  /// the native call to a helper isolate; it runs on the calling isolate.
  Future<List<Float32List>> runAsync(List<Float32List> inputs) async =>
      run(inputs);

  /// Releases the I/O buffers and the compiled model. Safe to call twice.
  void close() {
    if (_closed) return;
    _closed = true;
    for (final b in [..._inputBuffers, ..._outputBuffers]) {
      b.dispose();
    }
    _model.dispose();
  }

  void _ensureOpen() {
    if (_closed) {
      throw StateError('LiteRtCoreCompiledModel has been closed.');
    }
  }
}
