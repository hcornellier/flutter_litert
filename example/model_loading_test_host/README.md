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
  to the next; and the large model additions of core 3.3: a cut download
  resumed with an HTTP Range request, a connection that is always cut
  (an HTTP error that points to `importFile`), `loadFile` and `importFile`.
- `integration_test/real_model_test.dart`: the large real model check (see
  below). It is skipped unless the build names a real model.

The server (`demo_models/lib/src/demo_model_server.dart`) serves every file
under `/primary`, `/mirror`, `/missing`, `/corrupt`, `/flaky`, `/nocors`,
`/cutonce` (the first request of a file is cut at half its size),
`/cutalways` (every request is cut right after its headers) and `/unpaced`.
It honours `Range: bytes=n-` requests (206, or 416 past the end), and
reports what it was asked for and sent at `/requests`, `/ranges` and
`/sent`, all three cleared by `/reset`.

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

## The large real model check

`integration_test/real_model_test.dart` downloads one real model of
hundreds of megabytes through the core, from the demo model server. On a
native platform it checks that `loadFile` streams it to disk (the process
grows by less than 100 MB), that a verified copy is not hashed again, and
that a download cut at half is resumed with one Range request, every byte
sent once; it also records how much the process grows when the file comes
as fast as the loopback interface goes, without a limit. On the web it
checks the resume, the Cache Storage writes (128 MiB parts) and an offline
load from Cache Storage. The numbers are printed on one line starting with
`REAL_MODEL`.

The model is never committed. CI uses Parakeet TDT 0.6B v3 (`env` of
`.github/workflows/model-loading.yml`) and keeps it in the Actions cache by
its SHA-256. By hand:

```sh
bash tool/fetch_real_model.sh <url> /some/where/model.tflite <bytes> <sha256>
cd demo_models
dart run tool/serve_models.dart --real /some/where/model.tflite --real-rate 40
```

and in another terminal:

```sh
flutter test integration_test/real_model_test.dart -d macos \
  --dart-define=REAL_MODEL=model.tflite \
  --dart-define=REAL_MODEL_SIZE=<bytes> \
  --dart-define=REAL_MODEL_SHA256=<sha256>
```

`--real-rate` (or `DEMO_REAL_RATE`) is the most megabytes per second one
request of the real model gets; `/unpaced` ignores it. On an Android
emulator, run `adb reverse tcp:47123 tcp:47123` first, so that the app
reaches the server on the computer (`tool/android_real_model_test.sh`).

## Changing the demo files

`dart run tool/print_checksums.dart` in `demo_models/` prints the size and
SHA-256 of every file for `lib/src/demo_model_manifest.dart`. Its unit tests
(`flutter test` in `demo_models/`) check the manifest against the generated
bytes, the usage map against `DemoDetector.modelFilesFor`, and the server.
