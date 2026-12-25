# Add the two memory fixes and the web fix to the 4.6.0 change

This branch is the 4.6.0 change (commit `4b4c768`, PR #55) plus three fixes.
Update the pending 4.6.0 change with them. Do not start a new change.

## Fix 1: the LiteRT environment

Each isolate that opens a `CompiledModel` creates a LiteRT environment, which
owns the GPU device. Nothing destroyed it when the isolate ended. On Windows
that loses about 180 MB per isolate, until `LiteRtLockTensorBuffer` (status 9)
or `LiteRtCreateCompiledModel` (status 3) fails and the app gets no results.

A `NativeFinalizer` now destroys the environment when its isolate ends. The
environment is still reused for as long as the isolate lives, so speed does not
change. The finalizer is armed only while no model of the isolate is open,
because a model must be destroyed before its environment.

## Fix 2: the interpreter pool

`InterpreterPool.dispose()` awaited the close of each `IsolateInterpreter`
before it closed the interpreter. When a caller did not await `dispose()` and
its isolate was then killed, the rest never ran, or was cut off between freeing
the interpreter and freeing its copy of the model. That loses at least the size
of the model file per isolate, on every platform.

`dispose()` now closes every idle interpreter before its first await. An
interpreter that is in use is closed when the callback using it ends, and
`IsolateInterpreter.close()` completes only when the native run has ended, so
the interpreter is never freed under a run. If `initialize()` is still running,
it stops, frees what it built and throws a `StateError`. Before, the delegate was
freed while an interpreter was being created with it, which crashed. The public
API does not change.

Nothing deleted the `InterpreterOptions` that the pool creates for each
interpreter. The pool now deletes them right after it closes the interpreter.
Options that the factory has deleted itself are left alone.
`verifyCompiledModel` had the same leak and now deletes its options too.

## Fix 3: dynamic shapes on the web

A `.tflite` tensor stores a default shape (`[1, 128]`) and, when the converter
left a dimension open, a signature with -1 (`[-1, 128]`). The native
`Interpreter` allocates the default shape. LiteRT.js reports the signature, so
`LiteRtInterpreter.fromBytes` computed a negative buffer size and failed with
`Invalid typed array length`. LiteRT.js also refuses to run such a model with
any input.

`fromBytes` now gives LiteRT.js a copy of the model whose signatures hold the
default sizes, so the model runs at the shapes the native `Interpreter` uses. A
model with fixed shapes is passed on as it is, without a copy. A dynamic model
where a size may depend on values computed while it runs would give wrong
results without an error, so it throws an `UnsupportedError` that says why.
Native platforms and the public API do not change.

## Apply exactly these sixteen files

| File | Fix | Change |
| --- | --- | --- |
| `lib/src/bindings/litert_ffi.dart` | 1 | new field `destroyEnvironmentPointer` |
| `lib/src/compiled_model/compiled_model_native.dart` | 1 | new class `_EnvironmentUse`, `retain` in `_fromSource`, `release` in `_releaseNative` |
| `lib/src/interpreter_pool.dart` | 2 | new class `_Slot`, new `dispose`, `initialize` stops when disposed, the options are deleted |
| `lib/src/native/backend_verification.dart` | 2 | `verifyCompiledModel` deletes its options |
| `lib/src/native/isolate_interpreter.dart` | 2 | `close` waits for the isolate to end |
| `test/native/interpreter_pool_dispose_test.dart` | 2 | new file |
| `test/native/isolate_interpreter_test.dart` | 2 | two new tests |
| `lib/src/web/default_shapes.dart` | 3 | new file, `withDefaultShapes` |
| `lib/src/web/litertjs_interpreter.dart` | 3 | `fromBytes` uses `withDefaultShapes` and refuses a shape that is still dynamic |
| `lib/src/web/tensor.dart` | 3 | the buffer of a tensor with a negative dimension is empty |
| `test/default_shapes_test.dart` | 3 | new file |
| `test/dynamic_shape_models.dart` | 3 | new file, small models for the tests |
| `test/tflite_model_builder.dart` | 3 | new file, builds models for the tests |
| `test/litertjs_dynamic_shape_web_test.dart` | 3 | new file, runs in a browser only |
| `test/interpreter_stubs_test.dart` | 3 | one new test |
| `CHANGELOG.md` | 1, 2, 3 | new "Fixed" section at the end of 4.6.0 |

They come from these commits after `4b4c768`:

1. "CompiledModel: destroy the LiteRT environment when its isolate ends"
2. "InterpreterPool: free idle interpreters before dispose returns"
3. "Test what InterpreterPool.dispose releases, and when"
4. "InterpreterPool: delete the interpreter options"
5. "LiteRtInterpreter on the web: run models with a dynamic dimension at their
   default size"
6. "Test models with a dynamic dimension on the web"

Paths are relative to the package root. The patch, from a clone of this branch:

    git diff 4b4c768 HEAD -- lib test CHANGELOG.md > three_fixes.patch
    patch -p1 < three_fixes.patch    # in the package root

It applies with no fuzz when the pending change matches `4b4c768`. If a hunk
fails, stop and report which one. Do not rewrite a fix by hand.

## Leave these out

- `APPLY_ENVIRONMENT_FIX.md` (this file).
- `example/integration_test/environment_release_test.dart`. Files under
  `example/` are GitHub-only and land with PR #56.
- `.github/workflows/flutter-ci.yml` and `.github/test-lanes.json`. They add the
  two web tests to the browser test job and to its list of test files. Files
  under `.github/` are GitHub-only too.

The version stays 4.6.0. Change nothing else.

## Check before sending it for review

1. The new diff touches only the sixteen files above.
2. `dart format` changes nothing and analysis of `lib` and `test` is clean.
3. The package's existing tests pass, and so do these test files:
   `flutter test test/native/interpreter_pool_dispose_test.dart
   test/native/isolate_interpreter_test.dart test/default_shapes_test.dart
   test/interpreter_stubs_test.dart`
4. The web tests pass in Chrome:
   `flutter test --platform chrome test/litertjs_dynamic_shape_web_test.dart
   test/default_shapes_test.dart`
   The first file loads LiteRT.js from cdn.jsdelivr.net. Where there is no
   Chrome or no network, skip this check and say so: it also runs on GitHub.

## Add to the change description

    - Destroy the LiteRT environment when its isolate ends. It owns the GPU
      device and was never freed, so an app that ran models in short-lived
      isolates lost about 180 MB per isolate on Windows until inference failed.
    - Free idle interpreters before InterpreterPool.dispose() returns, and wait
      for a run in progress before freeing the others. A worker isolate that
      ended without awaiting dispose() lost at least the size of the model file.
      The pool also deletes the options of each interpreter now.
    - Web: LiteRtInterpreter runs a model with a dynamic dimension, such as an
      open batch size, at its default size. It failed to load with "Invalid
      typed array length". A dynamic model that LiteRT.js would run with wrong
      results throws an UnsupportedError.

Then send the updated change for review. PR #55 updates by itself.
