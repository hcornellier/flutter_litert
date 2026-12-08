# PoC: flutter_litert CPU CompiledModel on top of `package:litert`

Status: **proof of concept**, branch `poc/litert-core` in a personal fork. Not
proposed for merge as is. The source of truth for flutter_litert is google3
(`//third_party/dart/flutter_litert`, exported by Copybara), so anything from
here would land there first.

## Goal

Find out whether flutter_litert's native **CPU** CompiledModel path can be
built on the pure-Dart [`package:litert`](https://pub.dev/packages/litert)
(0.1.4, github.com/mosuem/litert), which wraps the LiteRT CompiledModel C API
through ffigen bindings and ships `libLiteRt` as a Dart native asset (build
hook), and what stops a real integration.

## What the branch contains

| File | What |
| --- | --- |
| `lib/litert_core.dart` | New, opt-in entry point. Not exported from `flutter_litert.dart`. |
| `lib/src/litert_core/litert_core_compiled_model_native.dart` | `LiteRtCoreCompiledModel`: CPU-only model that delegates load, compile and inference to `package:litert`. |
| `lib/src/litert_core/litert_core_compiled_model_unsupported.dart` | Stub for platforms without `dart:ffi` (web), so the import compiles everywhere. |
| `test/litert_core_parity_test.dart` | Runs real models through both backends in one process; checks output parity and prints latency and loaded libraries. |
| `pubspec.yaml` | Adds `litert: ^0.1.4`. **This dependency is the main problem; see below.** |

The default `CompiledModel` (GPU, NPU, web, Play services, Interpreter, Flex)
is unchanged. You only get the new backend if you import
`package:flutter_litert/litert_core.dart` and call
`LiteRtCoreCompiledModel.fromFile` / `fromBuffer` / `fromBufferAsync` with
`CompiledModelConfig.cpu()` (the default) on Linux, macOS or Windows. Any
other policy, or `TensorBufferMode.hostMemory`, throws `ArgumentError`.

## API mapping

| flutter_litert `CompiledModel` | `package:litert` | PoC |
| --- | --- | --- |
| `fromFile(path, accelerators: {cpu})` / `fromBuffer` | `CompiledModel.fromFile/fromBuffer(environment:, options: CompiledModelOptions(accelerators: {cpu}))` | Done |
| `fromBufferAsync` | none (sync only) | Wraps the sync call, as flutter_litert does on native |
| `fromFileWithConfig(config: CompiledModelConfig.cpu())` | same as above | `config` parameter; only `policy == cpu` is accepted |
| auto / gpu / gpuWithCpuFallback / npu policies, `GpuCompilationCache`, `Precision` | `opaqueOptions['gpu_options']` exists, but the runtime is CPU-only | Not possible with the prebuilt libraries |
| Shared environment per isolate | `Environment.create()` passed to each model | Same: one static `Environment` |
| Preallocated managed I/O buffers, lock/copy/unlock | `createInputBuffers/createOutputBuffers`, `TensorBuffer.writeFloat32/readFloat32`, `run(inputs:, outputs:)` | Done (buffers allocated once per model) |
| `TensorBufferMode.hostMemory`, `writeInput`/`dispatch` | none (`TensorBuffer.managed` only) | Rejected |
| `run(List<Float32List>)` (float32 only) | `run` with any type, `runFloat32`/`runBytes` | float32, same checks as flutter_litert |
| `runAsync` (helper isolate) | none | Runs on the calling isolate (PoC shortcut) |
| `inputByteSizes`, `outputByteSizes`, `accelerators`, `didFallback`, `isFullyAccelerated`, `close` | `TensorBuffer.packedSize`, `isFullyAccelerated`, `dispose` | Done, same values |
| — | signatures, quantization params, `resizeInputTensor`, typed I/O, `CpuOptions(numThreads, …)`, `lastInferenceDuration` | `numThreads` exposed; the rest would be new API for flutter_litert |

`package:litert` also exports types named `CompiledModel` and `Accelerator`,
so flutter_litert has to import it with a prefix (`as lrt`), and apps that
import both packages do too.

## What moves to the core and what stays in flutter_litert

Could move to `package:litert`:

* CompiledModel C API bindings (flutter_litert's hand-written
  `lib/src/bindings/litert_ffi.dart`, and the manual struct sizes such as
  `kLiteRtLayoutByteSize` that have to follow every LiteRT release).
* Model, environment, options and tensor buffer lifetimes (finalizers, error
  messages from `LiteRtCompiledModelGetErrorMessages`).
* CPU options, signatures, quantization metadata, dynamic shapes.
* Getting `libLiteRt` onto the device, **if** the runtime it delivers can do
  everything flutter_litert needs (it cannot today; see below).

Stays in flutter_litert:

* GPU and NPU accelerators: the WebGPU/Vulkan accelerator on Linux and
  Windows, Metal on Apple, OpenCL/GL on Android, Core ML NPU, Qualcomm NPU,
  GPU options (precision, cache, and the storage type and backend options
  under review), the auto/fallback policies, and `verifyCompiledModel`.
* Play services runtime on Android (the shim that forwards the C API to the
  Play services function table).
* Web (LiteRT.js / TF.js): `package:litert` has no web support.
* Interpreter API (classic TFLite C library), delegates, Flex delegate and
  `flutter_litert_flex`, custom ops.
* Flutter utilities: camera frames, YUV conversion, isolate workers and pools,
  detection and painting helpers, asset loading.

## Findings

### 1. Native library duplication and the bundle collision

flutter_litert ships its own `libLiteRt` on every native platform (on Linux
x64: `linux/lib/libLiteRt.so`, LiteRT 2.3.0 from the official
`ai-edge-litert` wheel, bundled by `linux/CMakeLists.txt` together with
`libLiteRtWebGpuAccelerator.so`). `package:litert` delivers its own
`libLiteRt` (LiteRT 2.4.1, CMake build with `LITERT_ENABLE_GPU=OFF` and
`LITERT_ENABLE_NPU=OFF`) through its build hook, for 13 targets.

Measured on Linux x64 (Flutter 3.47.9, Dart 3.13.7):

* **`flutter test` (host VM): two copies are loaded at once.**
  `/proc/self/maps` shows `linux/lib/libLiteRt.so` (flutter_litert) and
  `build/native_assets/linux/libLiteRt.so` (`package:litert`). Both are
  opened by absolute path with `RTLD_LOCAL`, so their exported symbols do not
  interpose on each other, and both backends give correct results side by
  side (the test passes). It costs a second runtime (about 8 MB on disk, plus
  its own XNNPACK threads, caches and environment) in memory.
* **`flutter build linux` (release bundle): the files collide, and the
  default backend loses its GPU accelerator without any warning.** Both
  libraries are installed as `bundle/lib/libLiteRt.so`. The native asset is
  installed after the plugin's bundled libraries, so it overwrites them: the
  bundle ends up with `package:litert`'s CPU-only 2.4.1 file (SHA-256
  `8eac9f7b…`, the pinned `libLiteRt-linux-x64.so`) instead of
  flutter_litert's 2.3.0 file (`eec47eb3…`). The build prints no warning.
  At run time only that one library is loaded and **both** backends use it.
  The default CPU path still works, because all 39 C functions flutter_litert
  binds are exported by `package:litert`'s library. But that runtime is built
  without GPU support, so flutter_litert's GPU path on Linux desktop is lost
  (`auto` falls back to CPU, strict `gpu` fails), and the bundled
  `libLiteRtWebGpuAccelerator.so` 2.3.0 sits next to a 2.4.1 runtime. *I could
  not test the GPU loss on a GPU here (the machine is headless); it follows
  from the build flags (`LITERT_ENABLE_GPU=OFF`) and from the logs: with
  flutter_litert's library the runtime logs "Dynamically loaded GPU
  accelerator(libLiteRtWebGpuAccelerator.so) registered", with the swapped
  library only the CPU accelerator is registered.*
* So **just adding the `litert` dependency changes the default behaviour of
  every Linux app**, even apps that never import `litert_core.dart`, because
  Flutter bundles every code asset of every package in the dependency graph
  (`package:litert` has no link hook to drop unused assets). That is why the
  branch must not be merged as is.
* Not tested: Android, where both packages would put `lib/<abi>/libLiteRt.so`
  in the APK (expected: a Gradle duplicate-file error or an arbitrary
  pick-first), iOS and macOS (flutter_litert ships `LiteRt.framework` /
  `libLiteRt.dylib`; native assets ship their own framework), and Windows
  (`libLiteRt.dll` in both).

### 2. A single library works: `buildMode: system`

`package:litert`'s hook can be told not to bundle anything and to use a
library loaded by name instead. In the app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    litert:
      buildMode: system
      library: libLiteRt.so
```

With this, measured in a release Linux bundle of a minimal app that depends
on this branch:

* The bundle keeps flutter_litert's 2.3.0 `libLiteRt.so` and its WebGPU
  accelerator. Only **one** `libLiteRt.so` is mapped in the process, whichever
  backend loads first: flutter_litert opens it by path, and `package:litert`
  opens the bare name, which resolves through the already loaded SONAME
  `libLiteRt.so` or, if it loads first, the `$ORIGIN/lib` RUNPATH of the
  runner.
* The runtime registers the WebGPU accelerator, and the `package:litert`
  backend gives the **same output, bit for bit,** as the default backend on all
  four test models below, running on the official 2.3.0 library.
* Catch: `package:litert` 0.1.4 binds the 2.4.1 API. Functions that 2.3.0 does
  not export fail when they are first called (`@Native` lookups are lazy):
  `LiteRtGetRuntimeAbiVersion` fails this way (the PoC's
  `runtimeAbiVersion` returns null then), and so would
  `LiteRtGetCompiledModelLastInferenceDuration`, the delegation-metrics
  functions and `LiteRtCompiledModelRegisterTensorBuffer`, which exist only
  in 2.4.1. A real integration needs both packages on the same LiteRT
  release, or `package:litert` has to check which functions are available.
* Catch: this is an app-level setting. A dependency cannot set
  `user_defines` for its users, so flutter_litert cannot turn it on for them.
  It needs an upstream change (see the asks below).

### 3. Parity and latency

`test/litert_core_parity_test.dart`, Linux x64, AMD EPYC 7B12 (8 vCPU,
AVX2, no AVX-512), `flutter test`, CPU accelerator, LiteRT's default CPU
options on both sides, random inputs with a fixed seed, `run()` including the
input copy and output read, after 5 warm-up runs:

| Model | Output elements | Parity | flutter_litert median (p90) | package:litert median (p90) |
| --- | ---: | --- | ---: | ---: |
| `simple_model.tflite` | 1 | bit-identical | 6 µs (10) | 23 µs (39) |
| `face_detection_short_range.tflite` | 15,232 | bit-identical | 1.39 ms (1.98) | 1.99 ms (2.23) |
| `mobilefacenet.tflite` | 192 | bit-identical | 8.19 ms (8.57) | 8.90 ms (12.5) |
| `yolov8n_float32.tflite` | 705,600 | bit-identical | 125 ms (142) | 244 ms (254) |

Numbers from a single run of that file on its own, on a shared cloud VM;
treat them as approximate. Inside the whole suite (`flutter test` runs test
files in parallel) every number is higher but the ratios stay about the same.
The whole suite passes with the branch: 336 passed and 4 skipped, against 330
and 4 on `main` (the 6 extra are the new tests).

* **Correctness:** outputs match bit for bit even though the libraries are
  different LiteRT releases (2.3.0 and 2.4.1) built differently.
* **Small models:** `package:litert` adds about 15 µs per call. Each
  `writeFloat32`/`readFloat32` calls `LiteRtGetTensorBufferPackedSize` (twice
  per write) and allocates an arena, while flutter_litert caches the sizes and
  reuses one lock scratch pointer. That can be fixed on either side, for
  example with a lock-and-view API on `TensorBuffer`.
* **Large models: the `package:litert` prebuilt is about 2x slower per
  core.** For yolov8n: `numThreads` 1 = 243 ms, 2 = 132 ms, 4 = 78 ms,
  8 = 76 ms. With the whole process pinned to one core (`taskset -c 0`),
  flutter_litert still takes 124 ms against 251 ms. So the gap is not the
  default thread count (both default to 1 thread). It is in the library
  build: the official Bazel-built wheel against `package:litert`'s CMake build
  (`-O2`, XNNPACK configuration). **I did not find the cause**; it needs a
  profile. It matters to flutter_litert users, and it would also matter if
  flutter_litert's own library were delivered by `package:litert`'s hook.

### 4. SDK constraints

* `package:litert` needs Dart `>=3.10.0`, and its `hooks`/`code_assets`
  dependencies need build-hook support, which is stable and on by default
  from Dart 3.10 / Flutter 3.38.
* flutter_litert already declares `sdk: '>=3.10.0 <4.0.0'`, so adding the
  dependency **does not raise the SDK floor**. `flutter pub get` resolved
  with no other changes. The separate `flutter: '>=3.10.0'` constraint is
  misleading (Flutter 3.10 shipped Dart 3.0) and should say `>=3.38.0`
  either way.
* The example app already uses build hooks (`dartcv4`), so CI already runs
  them.

## Risks

1. Bundle collisions on every platform (shown on Linux) silently replace
   flutter_litert's accelerator-capable runtime.
2. Two LiteRT releases to keep in step: flutter_litert's hand-pinned struct
   layouts against `package:litert`'s ffigen bindings, and accelerator plugins
   whose ABI must match the runtime (it changed between 2.1.5 and 2.3.0).
3. The prebuilt runtime is slower per core (finding 3).
4. Supply chain: `package:litert`'s prebuilt libraries come from a personal
   GitHub repository's releases (checked against pinned SHA-256 values),
   while flutter_litert uses the official wheel or its own CI builds. Google
   policy on third-party binaries would need checking before shipping them.
5. App size: without `buildMode: system`, every app gets a second
   `libLiteRt` (about 6–8 MB per ABI), including mobile.
6. Ownership: the source of truth is in google3; `package:litert` is an
   external pub package; who owns what has to be agreed.

## How a real integration could work

1. **Short term (no upstream change):** do not depend on `package:litert`
   from flutter_litert. Ship the backend as a separate opt-in package (for
   example `flutter_litert_core`) whose README asks apps to set
   `buildMode: system` with `library: libLiteRt.so` (shown to work on
   Linux). That keeps one accelerator-capable runtime, but the LiteRT versions
   still have to match.
2. **Medium term (upstream hook override):** add a supported way for a
   *package* (not only the app) to provide `libLiteRt`. For example
   flutter_litert's own hook emits the code asset and `package:litert` binds
   to it (`buildMode: external`, or an asset-ID override), so that
   flutter_litert controls the runtime and its accelerators on every
   platform, including Android jniLibs and Apple frameworks.
3. **Long term (accelerators upstream):** `package:litert` ships or fetches
   GPU-enabled runtimes and the accelerator plugins, plus the options to
   select them (`gpu_options`, environment `RuntimeLibraryDir`). flutter_litert
   then drops its CompiledModel bindings and loader and keeps the policy
   layer, Play services, web, Interpreter and the Flutter utilities.

## Requests for `package:litert`

1. A package-level override of the native asset (not only app
   `user_defines`), or a mode that binds to a `libLiteRt` that another
   package bundles.
2. GPU/NPU-capable prebuilt runtimes (or builds from the official wheels and
   Maven/CocoaPods artifacts) and accelerator plugin delivery; at least a
   documented way to set environment options such as the runtime library
   directory.
3. Checking which functions the loaded runtime has (or declaring the minimum
   runtime version), so that binding to an older official library fails
   clearly instead of on first call.
4. Explaining the 2x per-core gap against the official build on x64, and
   matching its compiler and XNNPACK flags.
5. Hot-path helpers: cached `packedSize`, lock-and-view without an arena per
   call, and buffers created from host memory.
6. A link hook, or documentation, so that an unused `package:litert` does
   not add its library to every app.

## How to reproduce

```sh
flutter pub get
flutter test test/litert_core_parity_test.dart -r expanded   # parity, latency, loaded libraries
flutter test                                                 # whole suite
```

The bundle collision and the single-library check used a throwaway
`flutter create --platforms=linux` app with a path dependency on this branch.
It was built with `flutter build linux --release` with and without the
`hooks: user_defines: litert: buildMode: system` block, then run under
`xvfb-run`. The app is not part of the branch.
