/// Loads the model files of a package at run time: from the app's bundled
/// assets, by download, both, or through the app's own loader.
///
/// This library is for packages built on flutter_litert that ship models
/// separately from their code. A package subclasses [ModelProvider] with its
/// [ModelManifest] (file names, sizes, SHA-256 checksums and hosts) and its
/// own exception type; its apps then choose one of four modes:
///
/// - [ModelProvider.bundled]: the app's assets only, never the network.
/// - [ModelProvider.download]: downloaded on first use, checked against the
///   SHA-256 of the manifest and cached.
/// - [ModelProvider.bundledThenDownload]: bundled files when present, the
///   others downloaded.
/// - [ModelProvider.custom]: the app's own loader.
///
/// It is not exported by `package:flutter_litert/flutter_litert.dart`: import
/// it only where models are loaded. The `download_models` command of a
/// package lives in `package:flutter_litert/model_loading_cli.dart`, and a
/// manifest file imports `package:flutter_litert/model_loading_manifest.dart`.
library;

export 'model_loading_manifest.dart';
export 'src/model_loading/model_cache.dart';
export 'src/model_loading/model_errors.dart';
export 'src/model_loading/model_fetch.dart';
export 'src/model_loading/model_progress.dart';
export 'src/model_loading/model_provider.dart';
