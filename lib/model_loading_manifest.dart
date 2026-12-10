/// What a package's model files are (names, sizes, SHA-256 checksums, hosts)
/// and which uses of its API need which file.
///
/// A package's manifest file imports this library. It is pure Dart and
/// imports neither Flutter nor `dart:io`, so the same manifest serves the
/// run-time loader (`package:flutter_litert/model_loading.dart`, on every
/// platform including the web) and the `download_models` command
/// (`package:flutter_litert/model_loading_cli.dart`).
library;

export 'src/model_loading/model_manifest.dart';
export 'src/model_loading/model_usage_scanner.dart';
