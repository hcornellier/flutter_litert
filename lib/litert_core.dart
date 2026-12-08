/*
 * Copyright 2026 flutter_litert authors. All Rights Reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *             http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

/// **Experimental, proof of concept.** An opt-in CPU-only CompiledModel
/// backend built on the pure-Dart `package:litert`.
///
/// Import this library explicitly to use it; `package:flutter_litert/
/// flutter_litert.dart` does not export it, and the default `CompiledModel`
/// is unchanged. See `doc/poc_litert_core.md` for the design and its open
/// issues (in particular the second copy of libLiteRt it brings into an app).
///
/// ```dart
/// import 'package:flutter_litert/flutter_litert.dart';
/// import 'package:flutter_litert/litert_core.dart';
///
/// final model = LiteRtCoreCompiledModel.fromFile(
///   'model.tflite',
///   config: const CompiledModelConfig.cpu(),
/// );
/// final outputs = model.run([input]);
/// model.close();
/// ```
library;

export 'src/litert_core/litert_core_compiled_model_unsupported.dart'
    if (dart.library.ffi) 'src/litert_core/litert_core_compiled_model_native.dart';
