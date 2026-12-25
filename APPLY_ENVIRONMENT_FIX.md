# Add the two memory fixes to the 4.6.0 change

This branch is the 4.6.0 change (commit `4b4c768`, PR #55) plus two fixes.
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

## Apply exactly these seven files

| File | Fix | Change |
| --- | --- | --- |
| `lib/src/bindings/litert_ffi.dart` | 1 | new field `destroyEnvironmentPointer` |
| `lib/src/compiled_model/compiled_model_native.dart` | 1 | new class `_EnvironmentUse`, `retain` in `_fromSource`, `release` in `_releaseNative` |
| `lib/src/interpreter_pool.dart` | 2 | new class `_Slot`, new `dispose`, `initialize` stops when disposed |
| `lib/src/native/isolate_interpreter.dart` | 2 | `close` waits for the isolate to end |
| `test/native/interpreter_pool_dispose_test.dart` | 2 | new file |
| `test/native/isolate_interpreter_test.dart` | 2 | two new tests |
| `CHANGELOG.md` | 1, 2 | new "Fixed" section at the end of 4.6.0 |

They come from these commits after `4b4c768`:

1. "CompiledModel: destroy the LiteRT environment when its isolate ends"
2. "InterpreterPool: free idle interpreters before dispose returns"
3. "Test what InterpreterPool.dispose releases, and when"

Paths are relative to the package root. The patch, from a clone of this branch:

    git diff 4b4c768 HEAD -- lib test CHANGELOG.md > memory_fixes.patch
    patch -p1 < memory_fixes.patch    # in the package root

It applies with no fuzz when the pending change matches `4b4c768`. If a hunk
fails, stop and report which one. Do not rewrite a fix by hand.

## Leave these out

- `APPLY_ENVIRONMENT_FIX.md` (this file).
- `example/integration_test/environment_release_test.dart`. Files under
  `example/` are GitHub-only and land with PR #56.

The version stays 4.6.0. Change nothing else.

## Check before sending it for review

1. The new diff touches only the seven files above.
2. `dart format` changes nothing and analysis of `lib` and `test` is clean.
3. The package's existing tests pass, and so do the two test files above:
   `flutter test test/native/interpreter_pool_dispose_test.dart
   test/native/isolate_interpreter_test.dart`

## Add to the change description

    - Destroy the LiteRT environment when its isolate ends. It owns the GPU
      device and was never freed, so an app that ran models in short-lived
      isolates lost about 180 MB per isolate on Windows until inference failed.
    - Free idle interpreters before InterpreterPool.dispose() returns, and wait
      for a run in progress before freeing the others. A worker isolate that
      ended without awaiting dispose() lost at least the size of the model file.

Then send the updated change for review. PR #55 updates by itself.
