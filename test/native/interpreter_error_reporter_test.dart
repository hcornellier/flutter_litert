import 'dart:io';
import 'dart:isolate';

import 'package:flutter_litert/native.dart';
import 'package:flutter_litert/src/custom_ops/custom_ops_library.dart';
import 'package:flutter_test/flutter_test.dart';

/// `example/assets/simple_model.tflite`: one `serving_default` signature.
final File _model = File('example/assets/simple_model.tflite');

/// The reporter needs flutter_litert's native helper library
/// (tflite_custom_ops). Apps bundle it, and
/// example/integration_test/interpreter_error_reporter_test.dart covers it
/// there. A host `flutter test` finds it only through TFLITE_CUSTOM_OPS_PATH,
/// so without that these tests check the UnsupportedError instead.
final bool _hasHelper =
    loadCustomOpsLibrary()?.providesSymbol('TfLiteFlutter_ReportError') ??
    false;

Future<void> _waitForMessages(List<String> messages, int count) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (messages.length < count && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(messages, hasLength(count));
}

void _reportMissingInput(Interpreter interpreter, String name) {
  final runner = interpreter.getSignatureRunner('serving_default');
  try {
    expect(() => runner.getInputTensor(name), throwsArgumentError);
  } finally {
    runner.close();
  }
}

void main() {
  test('defaults to null', () {
    final options = InterpreterOptions();
    addTearDown(options.delete);
    expect(options.errorReporter, isNull);
  });

  test('throws UnsupportedError without the native helper library', () {
    final options = InterpreterOptions();
    addTearDown(options.delete);
    expect(() => options.errorReporter = (_) {}, throwsUnsupportedError);
    expect(options.errorReporter, isNull);
    // The options stay usable.
    Interpreter.fromFile(_model, options: options).close();
  }, skip: _hasHelper ? 'the native helper library is loaded' : false);

  group('with the native helper library', () {
    test('receives the formatted runtime error', () async {
      final messages = <String>[];
      final options = InterpreterOptions()..errorReporter = messages.add;
      final interpreter = Interpreter.fromFile(_model, options: options);
      addTearDown(() {
        interpreter.close();
        options.delete();
      });
      _reportMissingInput(interpreter, 'no_such_input');
      await _waitForMessages(messages, 1);
      expect(messages.single, 'Input name no_such_input was not found');
    });

    test('reaches the setting isolate from another isolate', () async {
      final messages = <String>[];
      final options = InterpreterOptions()..errorReporter = messages.add;
      final interpreter = Interpreter.fromFile(_model, options: options);
      addTearDown(() {
        interpreter.close();
        options.delete();
      });
      await _reportFromIsolate(interpreter.address, 'from_isolate');
      await _waitForMessages(messages, 1);
      expect(messages.single, 'Input name from_isolate was not found');
    });
  }, skip: _hasHelper ? false : 'TFLITE_CUSTOM_OPS_PATH is not set');
}

Future<void> _reportFromIsolate(int address, String name) => Isolate.run(() {
  final remote = Interpreter.fromAddress(address);
  final runner = remote.getSignatureRunner('serving_default');
  try {
    runner.getInputTensor(name);
  } on ArgumentError {
    // Expected: the signature has no such input.
  } finally {
    runner.close();
  }
});
