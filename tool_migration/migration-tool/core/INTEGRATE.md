# Integrating the shared model-loading core (v3) into a package

`<pkg>` is the Dart package name (also the repository name), `<P>` the class prefix (Face, Pose,
Hand, Cat, Dog, Animal, Object), `<core>` is `/Volumes/6TB-2024/_scratch/mlload/core` and
`<mlload>` its parent. SPEC-V3.md defines the behaviour; this file says how to wire it in.

The reference integration is animal_detection, branch `feat/model-loading-v3` (on GitHub, and
locally in `<mlload>/work/mlcore3/animal_detection`). When in doubt, copy what it does. The v2
core is kept unchanged in `<mlload>/core-v2/`.

## 0. What the core is

Files that are BYTE-IDENTICAL in all seven packages (copied by gen_wrapper.py, checked against
`<core>/CORE-READY`, never edited or reformatted in a package):

    lib/src/model_loading/core/model_cache.dart          conditional export: stub / io / web
    lib/src/model_loading/core/model_cache_io.dart       atomic file cache (dart:io, path_provider)
    lib/src/model_loading/core/model_cache_stub.dart
    lib/src/model_loading/core/model_cache_web.dart      Cache Storage (package:web)
    lib/src/model_loading/core/model_cli.dart            download_models (Flutter-free)
    lib/src/model_loading/core/model_errors.dart         ModelErrorReason, ModelAttempt, ModelException
    lib/src/model_loading/core/model_fetch.dart          hosts, retries, timeouts, SHA-256 (pure Dart)
    lib/src/model_loading/core/model_loading_core.dart   internal barrel
    lib/src/model_loading/core/model_manifest.dart       ModelFile, ModelHost, ModelManifest, ModelUsage
    lib/src/model_loading/core/model_progress.dart       ModelDownloadProgress, ModelDownloadProgressCallback
    lib/src/model_loading/core/model_provider.dart       ModelProvider: the four modes, lazy load, cache
    lib/src/model_loading/core/model_usage_scanner.dart  the `--auto` token scanner (pure Dart)

They are format-clean under `dart format --language-version=3.10` (tall style). If `dart format`
wants to change one in a package, the package's SDK lower bound is below 3.10: raise it, never
reformat or patch a core file. A core bug goes to the lead; the fix lands in `<core>` and every
package regenerates.

Files GENERATED per package (never edit by hand; regenerate):

    lib/src/model_loading/<pkg>_model_manifest.dart  files (sha256, size, description, per-file
                                                     hosts for native and web) + the usage map
    lib/src/model_loading/<pkg>_models.dart          <P>Models, <P>ModelException
    lib/src/model_loading/<pkg>_model_loading.dart   the public exports (export this file)
    bin/download_models.dart                         the CLI entry
    test/<pkg>_models_test.dart                      the package's API tests (VM + Chrome)
    test/model_loading/*.dart                        the shared core tests (package name substituted)

gen_wrapper.py also DELETES the v2 files it replaces: the old top-level core files,
`<pkg>_model_release.dart`, `<pkg>_model_downloader.dart`, the v2 core tests and
`test/model_downloader_test.dart`.

## 1. Inputs (prepared by the lead, one per package)

    <mlload>/releases/<pkg>.json        every models-v1 asset: sha256, size, in_git
    <mlload>/hosts/<pkg>.json           the hosts in order (from hfup/result.json):
                                          github       native: releases/download/models-v1
                                                       web: raw.githubusercontent.com/<repo>/models-v1/assets/models
                                                       (web_files "in_git": only files tracked in git)
                                          huggingface  native = web: huggingface.co/<user>/<pkg>-models/resolve/<pinned sha>
                                                       (files: the list actually uploaded)
    <core>/descriptions/<pkg>.json      one line per file, for --list and the docs
    <mlload>/usage/<pkg>.json           YOU write this one (section 2)

Each file only gets the hosts that carry it. Files NOT on Hugging Face (GitHub only):

- animal_detection: superanimal_hrnet_w32_float16, superanimal_rtmpose_s_float16 and
  superanimal_ssdlite_float16 (SuperAnimal is academic non-commercial, so it was not mirrored).
- face_detection_tflite: mobilefacenet.tflite.
- Every other package: all its files are on both hosts.

Never use a GitHub-only file in a "falls back to Hugging Face" test.

## 2. The usage map (`<mlload>/usage/<pkg>.json`)

`dart run <pkg>:download_models` with no flags (= `--auto`) scans the app's `lib/**/*.dart` for
these identifiers and bundles what they need. It is a token scan: comments and strings are
stripped and there is no `analyzer` dependency. It is conservative: a value it cannot read as a
constant takes every file that option could need. It prints one reason per decision.

    {
      "triggers": ["AnimalDetector", "AnimalDetectorCore"],   // the detector class(es)
      "base_files": ["a.tflite", "b.tflite"],                 // needed whenever a trigger is used
      "options": [                                            // named arguments of a trigger call
        {"parameter": "enablePose", "default": "true",
         "values": {"true": [], "false": []}},                // a bool: values "true" / "false"
        {"parameter": "poseModel", "enum": "AnimalPoseModel", "default": "rtmpose",
         "enabled_by": "enablePose",                          // skipped when that bool is surely false
         "values": {"rtmpose": ["c.tflite"], "hrnet": ["d.tflite"]}}
      ],
      "tokens": {                                             // any other use anywhere in lib/
        "AnimalPoseModel.rtmpose": ["c.tflite"],
        "AnimalPoseModel.hrnet": ["d.tflite"],
        "AnimalPoseModel.values": ["c.tflite", "d.tflite"]
      },
      "include": {"animal_detection": ["e.tflite"]}           // optional, see below
    }

Rules:

- A trigger matches `Trigger(`, `Trigger.named(` and a bare mention. Each call is read for the
  named arguments in `options` (nested parentheses, brackets and braces are handled; only the
  call's top-level arguments count). A trigger that is mentioned but never called gets the
  defaults.
- Option values: bools are the `true` / `false` literals; enums accept `Enum.value` and the
  `.value` shorthand. Anything else (a variable, a ternary) means every value.
- `tokens` catch uses outside the trigger call's options: an enum value passed to a method or
  stored in a variable, `Enum.values`. Map every enum value and `Enum.values`. A token inside a
  trigger call's own option argument is NOT counted again, so
  `AnimalDetector(enablePose: false, poseModel: AnimalPoseModel.hrnet)` bundles no pose model.
- Where a package loads a model through something other than the constructor (face: embedding
  or segmentation; pose: a model enum passed to `initialize`), make that class or method a
  trigger or a token so `--auto` catches it.
- The map must agree with the package's `modelFilesFor` (section 6). Add a test like animal's
  `test/model_usage_map_test.dart`: for every combination of options, the scan of a one-line
  call equals `modelFilesFor(...)` with the same options. This test found a real bug in the
  scanner during the pilot.

Cross-package files (cat and dog use animal_detection's files, for example
superanimal_ssdlite_float16.tflite and species_classifier_float16.tflite): list them under
`"include": {"animal_detection": [names]}` (or `"*"`). The generator embeds them with
animal_detection's own hosts and checksums (`package: 'animal_detection'` in the manifest), so a
cat app downloads them from animal_detection's release and Hugging Face repository, and bundles
them into `assets/cat_detection/models/` like its own files. They can then be used in
`base_files`, `options` and `tokens` like own files. `<P>Models.defaultHosts` stays the
package's own hosts. A default host given in `hosts:` stands for "the host of that kind" and
resolves to animal's host of the same kind for those files (`ModelManifest.sources`). Checked: a
generated cat manifest has 4 files (2 own, 2 from animal_detection) with both of animal's hosts.

## 3. Generate

    python3 <core>/gen_wrapper.py --package <pkg> --prefix <P> --out <package root>

Options: `--usage <file>` (default `<mlload>/usage/<pkg>.json`), `--include '<glob>'`
(repeatable; replaces the default `*.tflite`, so pass `--include '*.tflite'` too if the package
loads another file type as a model), `--release-tag` (default models-v1), `--no-format`.

- Only model files become manifest files. LICENSE.md, labelmap.txt, species_mapping.json and
  other data files stay ordinary package assets.
- It prints a summary such as `model files: 4 (4 own); a bare AnimalDetector() needs: ...`.
  Check that line against what the detector really loads by default.
- Rerun it after any input changes. To verify the core:
  `cd lib/src/model_loading/core && shasum -a 256 *.dart`, then compare with CORE-READY.

## 4. The public API (generated, the same for every prefix)

    // <pkg>_model_loading.dart exports: ModelAttempt, ModelErrorReason, ModelException,
    // ModelFile, ModelHost, ModelDownloadProgress, ModelDownloadProgressCallback,
    // <P>ModelException, <P>Models

    class <P>Models extends ModelProvider {
      <P>Models.bundled({String? directory, AssetBundle? bundle});      // the default
      <P>Models.download({List<String>? hosts, Set<String>? allowedModels,
          String? cacheDirectory, int attemptsPerHost = 3,
          Duration timeout = const Duration(seconds: 30), http.Client? httpClient});
      <P>Models.bundledThenDownload({String? directory, AssetBundle? bundle,
          List<String>? hosts, Set<String>? allowedModels, String? cacheDirectory,
          int attemptsPerHost = 3, Duration timeout = const Duration(seconds: 30),
          http.Client? httpClient});
      <P>Models.custom(Future<Uint8List> Function(String file) load);

      static List<ModelFile> get files;
      static List<String> get defaultHosts;        // for this platform (kIsWeb)

      Future<Uint8List> load(String file);         // lazy; concurrent loads share one download
      Future<List<String>> missing(Iterable<String> files);
      Future<void> download(Iterable<String> files,
          {ModelDownloadProgressCallback? onProgress});   // last event: fraction 1.0
      Future<bool> isAvailable(String file);
      Future<void> remove(String file);
      Future<void> clearCache();
      List<ModelSource> sourcesFor(String file);
      final Set<String>? allowedModels;
    }

    class <P>ModelException extends ModelException {}  // reason, file, attempts, message
    enum ModelErrorReason { notBundled, notAllowed, offline, timeout, notFound, httpError,
                            checksumMismatch, cacheWriteFailed }

    ModelProvider.debugRetryDelay = Duration.zero;      // tests only

Defaults: directory `assets/<pkg>/models`; cache `<application support>/<pkg>/models-v1`
(native) or Cache Storage (web). `message` always starts with a summary line, followed by the
fix: the exact `download_models --models` command for notBundled, the `allowedModels` line for
notAllowed, and the hosts plus a CORS hint for network errors on the web.

## 5. pubspec.yaml (package)

    environment:
      sdk: ">=3.10.0 <4.0.0"        # or higher, never lower than 3.10

    dependencies:
      crypto: ^3.0.6
      http: ^1.3.0
      path_provider: ^2.1.5
      web: ^1.1.1                    # always: model_cache.dart imports model_cache_web.dart

Keep any higher constraint the package already has.

- No `.tflite` under `flutter: assets:`. List the remaining data files one by one.
- `.pubignore` REPLACES `.gitignore` for pub, so copy the `.gitignore` entries into it first.
  Then add:

      assets/models/*.tflite
      test_harness/

  The model files STAY TRACKED IN GIT: the web's raw.githubusercontent.com URL at the
  `models-v1` tag depends on them. Check with `flutter pub publish --dry-run` (only ever with
  `--dry-run`) that no .tflite is listed.
- No `executables:` entry: `dart run <pkg>:download_models` finds `bin/download_models.dart`.

## 6. Exports and the detector API

Export `src/model_loading/<pkg>_model_loading.dart` from every public library, native and web:
both sides of a conditional export, and any separate web entry library. Never export `core/`
files directly.

Every public API that loads models (initialize, create, static factories, segmentation,
embedding, isolate variants) takes ONE parameter:

    /// Where the model files come from. Null uses [<P>Models.bundled]: the files the app
    /// bundled with `dart run <pkg>:download_models`. Only the files this configuration needs
    /// ([modelFilesFor]) are loaded. A file that cannot be loaded throws a [<P>ModelException].
    <P>Models? models,

Inside, use `final provider = models ?? <P>Models.bundled();`, then `await provider.load(name)`
for exactly the files the configuration uses. Loading is lazy: never touch a file the options do
not need, and use `Future.wait` where the old code loaded concurrently. Add a public static
`modelFilesFor({...the same options...})` that returns that list (animal:
`AnimalDetector.modelFilesFor`, backed by `animalModelFilesFor` in `lib/src/animal_model_files.dart`).

Replace every `rootBundle.load('packages/<pkg>/...')`, `Interpreter.fromAsset`, v2
`loadModelBytes` and old downloader call. `grep -rn "rootBundle\|fromAsset\|assets/models\|loadModelBytes" lib`
must show no model loads (data files are fine).

Isolates: providers and `rootBundle` do not cross isolates. Load the bytes on the calling
isolate and send them (`TransferableTypedData`).

Old downloaders (cat, dog, animal: `ModelDownloader`, `SpeciesModelDownloader`, `isHrnetCached`,
...): delete them, and list each under "Breaking" with its replacement (`<P>Models.download`,
`download`, `isAvailable`, `remove`, `clearCache`). If a version that added v2 names
(`loadModelBytes`, `<P>ModelDownloader`, `<P>ModelAssetLoader`) never shipped, rewrite that
CHANGELOG entry instead of deprecating them (animal: 5.0.0 never shipped, so its entry was
rewritten).

## 7. Example app

- `example/pubspec.yaml`: under `flutter: assets:`, `- assets/<pkg>/models/`. Dev deps:
  `integration_test`, `http: ^1.3.0`, `crypto: ^3.0.6`.
- Commit `example/assets/<pkg>/models/.gitkeep`, and put in `example/.gitignore`:

      assets/<pkg>/models/*
      !assets/<pkg>/models/.gitkeep

- Android: `<uses-permission android:name="android.permission.INTERNET"/>` in the MAIN manifest.
- macOS: `com.apple.security.network.client` set to true in BOTH DebugProfile and Release
  entitlements.
- The example's main uses `<P>Models.bundledThenDownload()` with a progress indicator (see
  animal's example/lib/main.dart). It works from a fresh clone and uses the bundled files after
  `download_models`.

## 8. CI (both workflows, every job that builds or tests the example)

    - uses: actions/cache@v6
      with:
        path: example/assets/<pkg>/models
        key: <pkg>-models-${{ hashFiles('lib/src/model_loading/<pkg>_model_manifest.dart') }}
    - name: Download models (mode A, auto)
      working-directory: example
      shell: bash
      run: |
        dart run <pkg>:download_models
        test "$(ls assets/<pkg>/models/*.tflite | wc -l)" -eq <N>

- `flutter pub get` must have run in `example/` first.
- `--auto` prints its reasons, and the count check fails CI if the scanner regresses. If the
  example does not use every file the existing tests need, run `--all` for them and keep the
  `--auto` check as a separate step.
- The command skips files already present with the right SHA-256 (a cache hit costs no network)
  and exits 1 on any failure.
- Use the same steps on Windows (`shell: bash`).
- Android: a corrupt NDK download ("Error reading Zip content") fails the Gradle build, and it
  hit 1 of 10 Android jobs in animal's count. Before the emulator step, install the NDK with
  sdkmanager in a loop of 3 that runs `rm -rf "$ANDROID_HOME/ndk/<version>" "$ANDROID_HOME"/.temp`
  between tries (flutter_litert's `scripts/android_sdk_packages.sh`; the version is
  `val ndkVersion` in `$FLUTTER_ROOT/packages/flutter_tools/gradle/src/main/kotlin/FlutterExtension.kt`).
  Do NOT pre-build the APK before the emulator step: then the test starts about 45 s after boot,
  and 4 of 10 animal jobs froze mid-suite with no Dart timeout firing (the emulator graphics
  freeze AgeLapse and flutter_litert also saw). With the build inside the emulator step the
  emulator idles several minutes first, and 19 of 19 ran clean. The test itself runs once, so a
  retry never hides a test flake.
- The targeted workflow animal used for its 1x and 10x counts (new tests only, all six
  platforms) is in `ci/mlload-v3-targeted.yml` here: copy it to your throwaway branch, rename
  `animal_detection`, the trigger branch and the model count, and delete the other workflows
  on that branch only. Its matrices run `rep: [1]` for the 1x and `rep: [1, ..., 10]` for the
  10x. A commit message containing `[only +macos+ +ios+]` (any job ids, each between `+`) runs
  only those jobs, to recount the kinds a fix touched.
- Packages whose example depends on opencv_dart (dartcv4): `dart run <pkg>:download_models`
  first runs the dartcv4 native build hook, about 9 minutes cold on macos-15 and 4 to 6 on a
  Linux runner, while the command itself takes seconds. Give that step `timeout-minutes: 30`,
  or cache `example/.dart_tool/hooks_runner/shared` keyed on the dartcv4 version from
  `example/pubspec.lock` (as animal's Linux and Windows jobs do) on every runner that runs it.
  A 10-minute limit timed out 1 iOS job of 10 in animal's count.
- New test steps get step-level `timeout-minutes`. macOS and iOS matrices with more than one
  entry get `strategy.max-parallel: 2`.

## 9. Tests

1. Unit (generated, plus your usage-map test): `flutter test`, and
   `flutter test --platform chrome test/model_loading/ test/<pkg>_models_test.dart`. They use a
   fake bundle and MockClient (no network, no models). Under `flutter test --platform chrome`,
   `rootBundle.load` never completes, so a unit test that needs the real bundle must be
   `@TestOn('vm')`.
2. Native integration: `example/integration_test/model_loading_integration_test.dart`. It is not
   generated in v3: copy animal's and adapt it. Groups, and what each proves:
   - equivalence: detection with the bundled files equals the existing integration test baseline.
   - A: everything bundled by `--auto` (the CI step above); `missing(all)` is empty.
   - B: a subset bundled. Animal simulates `--models` with a `_SubsetBundle` AssetBundle that
     hides the other files (a real `--models` run needs a separate build per subset). The real
     `--models` runs in the web harness and as a CI shell check.
   - C: `download` with `onProgress` (monotonic, last fraction 1.0); then the cache serves a
     load through a client that throws; `remove`, `clearCache`; detection with the downloaded
     files is equivalent.
   - D: `bundledThenDownload(allowedModels: {one})`: one bundled (0 requests), one downloaded (1
     request), one excluded (notAllowed, no request).
   - custom: a loader that returns the bundled bytes; detection is equivalent.
   - errors: notBundled (the message has the `--models` command), notAllowed, checksumMismatch
     (a MockClient serving wrong bytes as a custom host; `attemptsPerHost: 2` gives 2 attempts).
   - host fallback: first host `http://127.0.0.1:9/models` (refused), then the default HF host
     serves a file that is on HF; first host a real 404, then HF. Use a counting client to
     check the URLs in order.
   Set `ModelProvider.debugRetryDelay = Duration.zero` in setUpAll.
3. Web. Animal's example app is FFI-only, so its web side runs in a small harness app,
   `test_harness/model_loading_web/`. Copy animal's: a pubspec with `<pkg>: path: ../../`,
   `assets/<pkg>/models/` with a `.gitkeep`, `test_driver/integration_test.dart`, and
   `integration_test/model_loading_web_test.dart`, which imports
   `package:<pkg>/src/model_loading/<pkg>_model_loading.dart`. It covers:
   - B with a REAL `download_models --models <one file>`
   - C from the default web hosts (raw.githubusercontent.com first)
   - D and custom
   - checksumMismatch
   - CORS: Hugging Face alone; unreachable, then HF; 404, then HF; and `offline` with "CORS" in
     the message.
   Packages whose example already runs on the web may put this in the example instead. The CI
   job (animal's `integration-web`, on ubuntu-latest):

       - run: flutter pub get
       - run: flutter test --platform chrome test/model_loading/ test/<pkg>_models_test.dart
         timeout-minutes: 15
       - working-directory: test_harness/model_loading_web
         run: flutter pub get
       - working-directory: test_harness/model_loading_web
         run: |
           dart run <pkg>:download_models --models <one file>
           test "$(ls assets/<pkg>/models/*.tflite)" = "assets/<pkg>/models/<one file>"
       - working-directory: test_harness/model_loading_web
         timeout-minutes: 20
         run: |
           "$CHROMEWEBDRIVER/chromedriver" --port=4444 &
           sleep 3
           flutter drive --profile --driver=test_driver/integration_test.dart \
             --target=integration_test/model_loading_web_test.dart \
             -d web-server --browser-name=chrome \
             || { cat build/integration_response_data.json || true; exit 1; }

   Locally without a matching chromedriver, `flutter build web --profile -t
   integration_test/model_loading_web_test.dart` at least proves it compiles; the drive runs on
   CI.

Targeted CI first (Hugo's rules): use a throwaway `ci/mlload-v3-<pkg>` branch that DELETES the
other workflows (they trigger on `ci/**`) and runs only these tests: 1x on every runner kind,
then 10x per kind (any failure means fix it and restart the count). Then open the PR with the
full CI. Delete the throwaway branch and record its sha. Animal's targeted workflow is in the
mlcore3 report.

## 10. Local checks

    dart format --output=none --set-exit-if-changed .
    flutter analyze                                   # zero issues (root, example, harness)
    flutter test
    flutter test --platform chrome test/model_loading/ test/<pkg>_models_test.dart
    cd example && dart run <pkg>:download_models --list
    dart run <pkg>:download_models                    # --auto: read the reasons it prints
    dart run <pkg>:download_models --models <one> --force --no-pubspec
    dart run <pkg>:download_models --all

CLI flags:

- `--auto` (the default), `--models a,b`, `--all`, `--list`
- `--out <dir>`: default `assets/<pkg>/models`; it must be inside the app
- `--host <url>`: repeatable; replaces the default hosts, with the same rules as `hosts:`
- `--force`, `--no-pubspec`, `-h`

Exit codes: 0 success; 1 a file failed, or `--auto` found no lib/ or no use; 64 bad arguments.
Without `--no-pubspec`, it adds `- assets/<pkg>/models/` under `flutter: assets:` when that
line is missing.

## 11. User docs

README "Getting the models": the default first (bundled, `download_models`), then the four
recipes and custom, as in animal's README:

    // A (default): dart run <pkg>:download_models          (scans lib/, prints why)
    await detector.initialize();
    // B: dart run <pkg>:download_models --models a.tflite,b.tflite   (or --all)
    await detector.initialize();
    // C: downloaded at runtime
    final models = <P>Models.download();
    await models.download(<Detector>.modelFilesFor(), onProgress: (p) => print(p.fraction));
    await detector.initialize(models: models);
    // hosts: [...<P>Models.defaultHosts, 'https://my.cdn/models'] keeps the defaults as fallbacks
    // D: bundled first, one file downloaded, the rest excluded
    await detector.initialize(
        models: <P>Models.bundledThenDownload(allowedModels: {'b.tflite'}));
    // custom
    await detector.initialize(models: <P>Models.custom((file) => myStore.read(file)));

Network notes:

- Android: the INTERNET permission (needed in release builds).
- macOS: network.client in both entitlements files.
- Web: GitHub release downloads send no CORS headers, so the web uses raw.githubusercontent.com
  and Hugging Face. A custom host must send CORS headers.

CHANGELOG "Breaking": models no longer ship in the package; the `models` parameter; removed
names with their replacements; a migration example.

Licences: check each model's terms in NOTICE, assets/models/LICENSE.md and the README table.
Animal had to fix SuperAnimal to academic non-commercial, and add the torchvision/ImageNet
caveat for the species classifier.
