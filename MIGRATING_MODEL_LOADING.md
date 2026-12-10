# Moving a package to flutter_litert's model loading core

For authors of packages that carry their own copy of the model loading core
("core v3": the twelve files in `lib/src/model_loading/core/`). flutter_litert
4.4.0 ships that core as public libraries, so a package can delete its copy
and import it instead.

The move changes no public API of the package. Apps keep the same class
names (`<P>Models`, `<P>ModelException`, `ModelErrorReason`,
`ModelDownloadProgress`, ...), the same constructors and the same
`dart run <package>:download_models` command. Do it in one pull request per
package, after the package's current major version is published.

## What moves where

| In the package today | From flutter_litert |
|---|---|
| `core/model_provider.dart`, `core/model_errors.dart`, `core/model_progress.dart`, `core/model_cache*.dart`, `core/model_fetch.dart`, `core/model_loading_core.dart` | `package:flutter_litert/model_loading.dart` |
| `core/model_manifest.dart`, `core/model_usage_scanner.dart` | `package:flutter_litert/model_loading_manifest.dart` (also exported by the other two) |
| `core/model_cli.dart` | `package:flutter_litert/model_loading_cli.dart` |

Which library a file imports depends on where it runs:

- The generated manifest (`<pkg>_model_manifest.dart`) imports
  `model_loading_manifest.dart` only. It is read by the app, on every
  platform, and by the command.
- `bin/download_models.dart` imports `model_loading_cli.dart` only. It runs
  under `dart run`, which cannot load Flutter libraries.
- Everything else (the models class, detectors, tests of the loader) imports
  `model_loading.dart`.

Every class, function and constant of core v3 keeps its name and signature.
flutter_litert's core is version 3.1 (`modelLoadingCoreVersion`); it adds:

- `ModelOption.enabledValues` and `ModelOption.isEnabledFor`: an option that
  only matters for some enum values of another option (`enabled_values` in a
  usage map). Core v3 could only gate on a bool.
- `modelLoadingCoreVersion`, `modelLoadingCoreMajor`,
  `modelLoadingCoreMinor` and `isModelLoadingCoreCompatible`, so a generated
  wrapper can assert that the core it runs on is the one it was generated
  for, or a later minor version.

## Steps

1. **Check the copy.** The package's `lib/src/model_loading/core/*.dart`
   must be the unmodified core v3 (compare their SHA-256 with the kit's
   `CORE-READY`). If the package patched its copy, bring the patch to
   flutter_litert first.

2. **Regenerate the wrapper** with the generator's flutter_litert mode:

   ```sh
   python3 gen_wrapper.py --package <pkg> --prefix <P> --out <package root> \
     --core flutter_litert
   ```

   It rewrites the generated files to import flutter_litert
   (`<pkg>_model_manifest.dart`, `<pkg>_models.dart`,
   `<pkg>_model_loading.dart`, `bin/download_models.dart`,
   `test/<pkg>_models_test.dart`), makes every `<P>Models` constructor assert
   the core version, deletes `lib/src/model_loading/core/`, and deletes the
   shared core tests from `test/model_loading/` (they now run in
   flutter_litert), keeping the three helper files the package's own test
   imports. `--with-core-tests` keeps the shared tests, pointed at
   flutter_litert's core, for a package that wants to run them once more.

3. **Fix the hand-written imports of the copy.** Find them with:

   ```sh
   grep -rnE "model_loading/core/|'core/model_" --include=*.dart .
   ```

   In the seven packages listed below, that is
   `test/model_usage_map_test.dart` everywhere
   (`core/model_usage_scanner.dart` becomes
   `package:flutter_litert/model_loading_manifest.dart`) and one integration
   test (`core/model_provider.dart` becomes
   `package:flutter_litert/model_loading.dart`). Nothing under `lib/` outside
   the generated files imports the copy.

4. **pubspec.yaml.** Require `flutter_litert: ^4.4.0`. The package's own code
   no longer imports `crypto`, `path_provider` or `web` for model loading:
   remove each one that nothing else in the package imports (flutter_litert
   depends on them). The generated tests import `http` and `crypto`, so keep
   those two at least under `dev_dependencies`.

5. **Optional: tighten the usage map.** Where an option only matters for
   some values of an enum option, say so with `enabled_by` and
   `enabled_values`, then regenerate:

   ```json
   {"parameter": "poseModel", "enum": "AnimalPoseModel", "default": "rtmpose",
    "enabled_by": "mode", "enabled_values": ["full", "poseOnly"],
    "values": {"rtmpose": ["..."], "hrnet": ["..."]}}
   ```

   `download_models` then stops bundling a pose model for an app that only
   uses `mode: faceOnly`. Keep the package's `modelFilesFor` and its
   `test/model_usage_map_test.dart` in agreement with the map.

6. **Check.**

   ```sh
   dart format --output=none --set-exit-if-changed .
   flutter analyze
   flutter test
   flutter test --platform chrome test/<pkg>_models_test.dart test/model_usage_map_test.dart
   (cd example && dart run <pkg>:download_models --list && dart run <pkg>:download_models)
   ```

   Then the package's model loading integration test on each platform. No
   test needs a change other than the imports of step 3, and
   `git diff` under `lib/` shows only the generated files and the deleted
   copy.

7. **Release.** Nothing in the package's public API changed, so a minor
   version is enough. In the CHANGELOG, say that the minimum flutter_litert
   is 4.4.0 and that the model loading code now comes from it.

## What apps notice

Nothing in their code. Two things change underneath:

- `ModelException`, `ModelErrorReason`, `ModelDownloadProgress` and the other
  shared types are now the same types in every migrated package. An app that
  imports two migrated packages can catch `ModelException` from both with
  one clause, and no longer gets an ambiguous import for these names. Until
  both packages have moved, the two still export different types of the same
  name, as today.
- The cache folder does not move
  (`<application support>/<package>/<version>/`, Cache Storage on the web), so
  files downloaded by an earlier version of the package are found again.

## The seven packages

All seven carry a byte-identical core v3 on their model loading branches
(checked on 2026-12-10), declare the same `crypto: ^3.0.6`, `http: ^1.3.0`,
`path_provider: ^2.1.5` and `web: ^1.1.1`, and need the same steps. The
differences:

| Package | Prefix | Hand-written imports of the copy (step 3) | Notes |
|---|---|---|---|
| `face_detection_tflite` | `Face` | `test/model_usage_map_test.dart`, `example/integration_test/model_loading_integration_test.dart` | The integration test uses `ModelProvider.debugRetryDelay`: import `model_loading.dart`. |
| `pose_detection` | `Pose` | `test/model_usage_map_test.dart` | |
| `hand_detection` | `Hand` | `test/model_usage_map_test.dart` | |
| `object_detection` | `Object` | `test/model_usage_map_test.dart` | |
| `animal_detection` | `Animal` | `test/model_usage_map_test.dart` | Migrated as the proof of this procedure: its unit tests and its model loading integration test pass unchanged apart from that import. |
| `cat_detection` | `Cat` | `test/model_usage_map_test.dart` | Step 5 applies: gate `poseModel` on `mode` (`full`, `poseOnly`). Its manifest lists files of `animal_detection`; that needs no change and does not depend on the order in which the two packages move. |
| `dog_detection` | `Dog` | `test/model_usage_map_test.dart` | As `cat_detection`. |
