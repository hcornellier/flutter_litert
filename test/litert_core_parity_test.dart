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

// PROOF OF CONCEPT (doc/poc_litert_core.md).
//
// Runs the same real models through flutter_litert's default CompiledModel
// (its own FFI bindings + bundled linux/lib/libLiteRt.so, LiteRT 2.3.0) and
// through the opt-in package:litert backend (libLiteRt 2.4.1 CPU-only,
// delivered as a Dart native asset), on the CPU, and compares outputs and
// latency. Both libraries end up loaded in this one test process.
@TestOn('linux || mac-os')
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_litert/flutter_litert.dart';
import 'package:flutter_litert/litert_core.dart';
import 'package:flutter_test/flutter_test.dart';

const _models = <String>[
  'example/assets/simple_model.tflite',
  'test/assets/face_detection_short_range.tflite',
  'example/assets/mobilefacenet.tflite',
  'example/assets/yolov8n_float32.tflite',
];

/// Absolute tolerance for the parity check. Both runtimes use XNNPACK on the
/// CPU, but they are different LiteRT releases (2.3.0 vs 2.4.1), so kernel
/// changes may move the last bits; anything larger than this is a real
/// mismatch.
const _tolerance = 1e-4;

Float32List _input(int floats, int seed) {
  final random = Random(seed);
  return Float32List.fromList(
    List<double>.generate(floats, (_) => random.nextDouble() * 2 - 1),
  );
}

({int median, int p90}) _time(void Function() body, {required int runs}) {
  final samples = <int>[];
  final sw = Stopwatch();
  for (var i = 0; i < runs; i++) {
    sw
      ..reset()
      ..start();
    body();
    sw.stop();
    samples.add(sw.elapsedMicroseconds);
  }
  samples.sort();
  return (
    median: samples[samples.length ~/ 2],
    p90: samples[(samples.length * 9) ~/ 10],
  );
}

void main() {
  test('rejects non-CPU policies and host-memory buffers', () {
    expect(
      () => LiteRtCoreCompiledModel.fromFile(
        _models.first,
        config: const CompiledModelConfig.gpu(),
      ),
      throwsArgumentError,
    );
    expect(
      () => LiteRtCoreCompiledModel.fromFile(
        _models.first,
        config: const CompiledModelConfig.cpu(
          tensorBufferMode: TensorBufferMode.hostMemory,
        ),
      ),
      throwsArgumentError,
    );
  });

  for (final path in _models) {
    final name = path.split('/').last;
    test('package:litert backend matches the default backend on $name', () {
      final bytes = File(path).readAsBytesSync();

      final reference = CompiledModel.fromBuffer(
        bytes,
        accelerators: const {Accelerator.cpu},
      );
      addTearDown(reference.close);
      final core = LiteRtCoreCompiledModel.fromBuffer(
        bytes,
        config: const CompiledModelConfig.cpu(),
      );
      addTearDown(core.close);

      expect(core.backend, CompiledModelBackend.litertCore);
      expect(core.accelerators, {Accelerator.cpu});
      expect(core.inputByteSizes, reference.inputByteSizes);
      expect(core.outputByteSizes, reference.outputByteSizes);

      final inputs = [
        for (var i = 0; i < reference.inputCount; i++)
          _input(reference.inputByteSizes[i] ~/ 4, 42 + i),
      ];

      final expected = reference.run(inputs);
      final actual = core.run(inputs);
      expect(actual.length, expected.length);

      var maxAbsDiff = 0.0;
      var mismatches = 0;
      var elements = 0;
      for (var o = 0; o < expected.length; o++) {
        expect(actual[o].length, expected[o].length);
        for (var j = 0; j < expected[o].length; j++) {
          final d = (actual[o][j] - expected[o][j]).abs();
          if (d > maxAbsDiff) maxAbsDiff = d;
          if (actual[o][j] != expected[o][j]) mismatches++;
          elements++;
        }
      }

      // Latency: same inputs, same thread count (LiteRT default), the
      // write/dispatch/read cycle each backend's run() performs.
      const warmup = 5;
      final runs = bytes.length > 1 << 20 ? 30 : 200;
      for (var i = 0; i < warmup; i++) {
        reference.run(inputs);
        core.run(inputs);
      }
      final tRef = _time(() => reference.run(inputs), runs: runs);
      final tCore = _time(() => core.run(inputs), runs: runs);

      // ignore: avoid_print
      print(
        'PARITY $name: elements=$elements '
        'bitIdentical=${mismatches == 0} differing=$mismatches '
        'maxAbsDiff=${maxAbsDiff.toStringAsExponential(2)}\n'
        'LATENCY $name (runs=$runs): '
        'flutter_litert median=${tRef.median}us p90=${tRef.p90}us | '
        'package:litert median=${tCore.median}us p90=${tCore.p90}us',
      );
      expect(maxAbsDiff, lessThanOrEqualTo(_tolerance));
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  test('reports both runtimes loaded in-process', () {
    // Force both libraries to load.
    final reference = CompiledModel.fromFile(_models.first);
    final core = LiteRtCoreCompiledModel.fromFile(_models.first);
    reference.close();
    core.close();

    final maps = File('/proc/self/maps')
        .readAsLinesSync()
        // The path starts at field 6; a file replaced on disk after it was
        // mapped (e.g. the native-assets copy rebuilt by a concurrent
        // `flutter test` run) has a trailing " (deleted)".
        .map((l) => l.trim().split(RegExp(r'\s+')).skip(5).join(' '))
        .map((p) => p.replaceFirst(RegExp(r' \(deleted\)$'), ''))
        .where((p) => p.contains('libLiteRt') || p.contains('tensorflowlite'))
        .toSet();
    // ignore: avoid_print
    print(
      'RUNTIMES package:litert ABI=${LiteRtCoreCompiledModel.runtimeAbiVersion}\n'
      'LOADED ${maps.join('\nLOADED ')}',
    );
    expect(maps.where((p) => p.endsWith('libLiteRt.so')).length, 2);
  }, testOn: 'linux');
}
