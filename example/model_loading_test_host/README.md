# model_loading_test_host

A CI-only app that tests flutter_litert's model loading libraries
(`package:flutter_litert/model_loading.dart`, `model_loading_cli.dart` and
`model_loading_manifest.dart`) end to end on Android, iOS, macOS, Windows,
Linux and the web. It is not published with the package.

## What is in it

- `demo_models/`: a stand-in for a package built on the core. It has a
  manifest of five generated files (they are not models: the core only moves
  and checks bytes), the `DemoModels` wrapper, a `DemoDetector` that loads the
  files its options need, the `download_models` command and a local server
  for the files.
- `lib/main.dart`: an app that uses `DemoDetector`. `download_models` scans
  it to choose what to bundle.
- `integration_test/model_loading_test.dart`: the four modes (bundled by
  `download_models`, bundled and chosen, downloaded at run time, mixed), the
  custom loader, the error reasons (`notBundled`, `notAllowed`,
  `checksumMismatch`, `notFound`, `offline`) and the fallback from one host
  to the next.

## Run it

Start the server, which serves the demo files on `http://127.0.0.1:47123`:

```sh
cd demo_models
dart run tool/serve_models.dart
```

In another terminal, bundle what the app code uses (mode A) and run the test
on a desktop, an emulator or a simulator:

```sh
dart run demo_models:download_models
flutter test integration_test/model_loading_test.dart -d macos
```

The command prints what it chose and why: the base model, the small variant
and the extra model. On an Android emulator the test starts its own server
inside the app, since `127.0.0.1` is the emulator there.

For the web, bundle one chosen file instead (mode B) and drive Chrome:

```sh
rm -f assets/demo_models/models/*.bin
dart run demo_models:download_models --models demo_base.bin
chromedriver --port=4444 &
flutter drive --profile \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/model_loading_test.dart \
  --dart-define=BUNDLED=chosen \
  -d web-server --browser-name=chrome
```

`BUNDLED` tells the test which files the command bundled: `auto` (the
default) or `chosen`.

## Changing the demo files

`dart run tool/print_checksums.dart` in `demo_models/` prints the size and
SHA-256 of every file for `lib/src/demo_model_manifest.dart`. Its unit tests
(`flutter test` in `demo_models/`) check the manifest against the generated
bytes, the usage map against `DemoDetector.modelFilesFor`, and the server.
