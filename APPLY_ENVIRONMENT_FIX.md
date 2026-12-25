# Add the environment fix to the 4.6.0 change

This branch is the 4.6.0 change (commit `4b4c768`, PR #55) plus one fix. Update
the pending 4.6.0 change with it. Do not start a new change.

## The bug

Each isolate that opens a `CompiledModel` creates a LiteRT environment, which
owns the GPU device. Nothing destroyed it when the isolate ended. On Windows
that loses about 180 MB per isolate, until `LiteRtLockTensorBuffer` (status 9)
or `LiteRtCreateCompiledModel` (status 3) fails and the app gets no results.

## The fix

A `NativeFinalizer` destroys the environment when its isolate ends. The
environment is still reused for as long as the isolate lives, so speed does not
change. The finalizer is armed only while no model of the isolate is open,
because a model must be destroyed before its environment.

## Apply exactly these three files

Everything is in the first commit after `4b4c768`, "CompiledModel: destroy the
LiteRT environment when its isolate ends":

| File | Change |
| --- | --- |
| `lib/src/bindings/litert_ffi.dart` | new field `destroyEnvironmentPointer` |
| `lib/src/compiled_model/compiled_model_native.dart` | new class `_EnvironmentUse`, `retain` in `_fromSource`, `release` in `_releaseNative` |
| `CHANGELOG.md` | new "Fixed" section at the end of 4.6.0 |

Paths are relative to the package root. The patch, from a clone of this branch:

    git diff 4b4c768 HEAD -- lib CHANGELOG.md > environment_fix.patch
    patch -p1 < environment_fix.patch    # in the package root

It applies with no fuzz when the pending change matches `4b4c768`. If a hunk
fails, stop and report which one. Do not rewrite the fix by hand.

## Leave these out

- `APPLY_ENVIRONMENT_FIX.md` (this file).
- `example/integration_test/environment_release_test.dart`. Files under
  `example/` are GitHub-only and land with PR #56.

The version stays 4.6.0. Change nothing else.

## Check before sending it for review

1. The new diff touches only the three files above.
2. `dart format` changes nothing and analysis of `lib` is clean.
3. The package's existing tests pass.

## Add to the change description

    - Destroy the LiteRT environment when its isolate ends. It owns the GPU
      device and was never freed, so an app that ran models in short-lived
      isolates lost about 180 MB per isolate on Windows until inference failed.

Then send the updated change for review. PR #55 updates by itself.
