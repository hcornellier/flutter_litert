import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart' show DeviceOrientation;
import 'package:flutter_litert/flutter_litert.dart';
import 'package:flutter_test/flutter_test.dart';

import 'yuv_frames.dart';

/// Coverage for the camera-frame entry points that detector packages actually
/// call: [prepareCameraFrame], [prepareCameraFrameFromImage] and
/// [rotationForFrame].
///
/// The layers underneath these (`packYuv420`, `PackedImageLayout`,
/// `coverFitScaleOffset`) already have their own tests; this file covers the
/// dispatch layer on top, where plane shape is inspected to pick a layout and
/// where camera geometry is turned into a rotation.
void main() {
  /// A plane with `pixelStride` bytes per pixel and `rowStride` bytes per row.
  CameraPlane plane({
    required int rowStride,
    required int pixelStride,
    required int length,
    int fill = 0,
  }) => (
    bytes: Uint8List(length)..fillRange(0, length, fill),
    rowStride: rowStride,
    pixelStride: pixelStride,
  );

  group('prepareCameraFrame - packed BGRA/RGBA (single plane)', () {
    test('maps a tightly packed BGRA plane to bgra2bgr', () {
      final p = plane(rowStride: 4 * 4, pixelStride: 4, length: 4 * 4 * 2);
      final frame = prepareCameraFrame(width: 4, height: 2, planes: [p]);

      expect(frame, isNotNull);
      expect(frame!.conversion, CameraFrameConversion.bgra2bgr);
      expect(frame.width, 4);
      expect(frame.height, 2);
      expect(frame.strideCols, 4, reason: 'rowStride ~/ 4 with no padding');
      expect(frame.rotation, isNull);
    });

    test('isBgra: false selects rgba2bgr instead', () {
      final frame = prepareCameraFrame(
        width: 4,
        height: 2,
        planes: [plane(rowStride: 16, pixelStride: 4, length: 32)],
        isBgra: false,
      );

      expect(frame!.conversion, CameraFrameConversion.rgba2bgr);
    });

    test('references the source buffer without copying', () {
      // The doc contract is "no copy" for this path: detector packages rely on
      // it to avoid a full-frame allocation per camera frame.
      final p = plane(rowStride: 16, pixelStride: 4, length: 32);
      final frame = prepareCameraFrame(width: 4, height: 2, planes: [p]);

      expect(identical(frame!.bytes, p.bytes), isTrue);
    });

    test('keeps row-stride padding in strideCols, not width', () {
      // A 5-pixel-wide frame padded to 8 columns: the consumer needs both the
      // padded column count (to reconstruct the Mat) and the visible width
      // (to crop). Collapsing them would shear the image.
      final frame = prepareCameraFrame(
        width: 5,
        height: 3,
        planes: [plane(rowStride: 8 * 4, pixelStride: 4, length: 8 * 4 * 3)],
      );

      expect(frame!.width, 5);
      expect(frame.strideCols, 8);
      expect(frame.decodePlan().hasStridePadding, isTrue);
    });

    test('passes rotation through unchanged', () {
      for (final r in CameraFrameRotation.values) {
        final frame = prepareCameraFrame(
          width: 4,
          height: 2,
          planes: [plane(rowStride: 16, pixelStride: 4, length: 32)],
          rotation: r,
        );
        expect(frame!.rotation, r);
      }
    });
  });

  group('prepareCameraFrame - YUV420', () {
    // 4x2 frame: 8 luma bytes, 2x1 chroma.
    CameraPlane yPlane() =>
        plane(rowStride: 4, pixelStride: 1, length: 8, fill: 16);

    test('two planes are treated as NV12', () {
      final frame = prepareCameraFrame(
        width: 4,
        height: 2,
        planes: [
          yPlane(),
          plane(rowStride: 4, pixelStride: 2, length: 4, fill: 128),
        ],
      );

      expect(frame, isNotNull);
      expect(frame!.conversion, CameraFrameConversion.yuv2bgrNv12);
      expect(
        frame.strideCols,
        frame.width,
        reason: 'packYuv420 output is tightly packed, so no padding',
      );
    });

    test('three planes with chroma pixelStride 2 are NV21', () {
      final frame = prepareCameraFrame(
        width: 4,
        height: 2,
        planes: [
          yPlane(),
          plane(rowStride: 4, pixelStride: 2, length: 4, fill: 100),
          plane(rowStride: 4, pixelStride: 2, length: 4, fill: 200),
        ],
      );

      expect(frame!.conversion, CameraFrameConversion.yuv2bgrNv21);
    });

    test('three planes with chroma pixelStride 1 are I420', () {
      final frame = prepareCameraFrame(
        width: 4,
        height: 2,
        planes: [
          yPlane(),
          plane(rowStride: 2, pixelStride: 1, length: 2, fill: 100),
          plane(rowStride: 2, pixelStride: 1, length: 2, fill: 200),
        ],
      );

      expect(frame!.conversion, CameraFrameConversion.yuv2bgrI420);
    });

    test('odd dimensions pad to even and keep the real size as visible', () {
      final frame = prepareCameraFrame(
        width: 5,
        height: 3,
        planes: [
          plane(rowStride: 5, pixelStride: 1, length: 15),
          plane(rowStride: 6, pixelStride: 2, length: 12),
        ],
      );

      expect(frame, isNotNull);
      expect(frame!.conversion, CameraFrameConversion.yuv2bgrNv12);
      expect(frame.width, 6);
      expect(frame.height, 4);
      expect(frame.strideCols, 6);
      expect(frame.visibleWidth, 5);
      expect(frame.visibleHeight, 3);
      expect(frame.bytes.length, 6 * 4 * 3 ~/ 2);
    });
  });

  group('prepareCameraFrame - unsupported shapes return null', () {
    test('empty plane list', () {
      expect(prepareCameraFrame(width: 4, height: 2, planes: []), isNull);
    });

    test('single plane that is not 4-channel', () {
      // One plane with pixelStride 1 is neither packed RGBA nor a complete
      // YUV frame (no chroma), so there is nothing to decode.
      expect(
        prepareCameraFrame(
          width: 4,
          height: 2,
          planes: [plane(rowStride: 4, pixelStride: 1, length: 8)],
        ),
        isNull,
      );
    });
  });

  group('prepareCameraFrameFromImage', () {
    test('accepts a duck-typed CameraImage and matches prepareCameraFrame', () {
      final image = _FakeCameraImage(
        width: 4,
        height: 2,
        planes: [_FakePlane(Uint8List(32), bytesPerRow: 16, bytesPerPixel: 4)],
      );

      final viaImage = prepareCameraFrameFromImage(image, isBgra: true);
      final direct = prepareCameraFrame(
        width: 4,
        height: 2,
        planes: [(bytes: image.planes[0].bytes, rowStride: 16, pixelStride: 4)],
      );

      expect(viaImage, isNotNull);
      expect(viaImage!.conversion, direct!.conversion);
      expect(viaImage.width, direct.width);
      expect(viaImage.height, direct.height);
      expect(viaImage.strideCols, direct.strideCols);
    });

    test('a null bytesPerPixel defaults to a pixel stride of 1', () {
      // package:camera reports a null bytesPerPixel for YUV planes on Android.
      final image = _FakeCameraImage(
        width: 4,
        height: 2,
        planes: [
          _FakePlane(Uint8List(8), bytesPerRow: 4, bytesPerPixel: null),
          _FakePlane(Uint8List(4), bytesPerRow: 4, bytesPerPixel: null),
        ],
      );

      // Stride 1 on both planes means the two-plane path, i.e. NV12, rather
      // than being misread as a packed 4-channel buffer.
      final frame = prepareCameraFrameFromImage(image);
      expect(frame, isNotNull);
      expect(frame!.conversion, CameraFrameConversion.yuv2bgrNv12);
    });

    test('without a format, defaults isBgra from the host platform', () {
      // _FakeCameraImage has no `format` getter at all, which the duck-typed
      // contract allows.
      final image = _FakeCameraImage(
        width: 4,
        height: 2,
        planes: [_FakePlane(Uint8List(32), bytesPerRow: 16, bytesPerPixel: 4)],
      );

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(
        prepareCameraFrameFromImage(image)!.conversion,
        CameraFrameConversion.bgra2bgr,
        reason: 'no format.raw: BGRA on macOS',
      );

      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      expect(
        prepareCameraFrameFromImage(image)!.conversion,
        CameraFrameConversion.rgba2bgr,
        reason: 'no format.raw: RGBA elsewhere',
      );

      debugDefaultTargetPlatformOverride = null;
    });

    test('an explicit isBgra overrides the platform default', () {
      final image = _FakeCameraImage(
        width: 4,
        height: 2,
        planes: [_FakePlane(Uint8List(32), bytesPerRow: 16, bytesPerPixel: 4)],
      );

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(
        prepareCameraFrameFromImage(image, isBgra: false)!.conversion,
        CameraFrameConversion.rgba2bgr,
      );
      debugDefaultTargetPlatformOverride = null;
    });

    test('throws on an object without the expected shape', () {
      // Documented tradeoff: duck typing fails at runtime rather than compile
      // time. Pinned so the failure stays a throw and never a silent null.
      expect(
        () => prepareCameraFrameFromImage(Object()),
        throwsA(isA<NoSuchMethodError>()),
      );
    });
  });

  group('prepareCameraFrameFromImage - byte order from format.raw', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    const desktops = [
      TargetPlatform.macOS,
      TargetPlatform.linux,
      TargetPlatform.windows,
    ];

    /// Decodes a single-plane 4-channel frame exposing [format], like a
    /// camera_desktop `CameraImage`.
    CameraFrameConversion decode(Object? format, {bool? isBgra}) =>
        prepareCameraFrameFromImage(
          _FakeFormattedCameraImage(
            width: 4,
            height: 2,
            planes: [
              _FakePlane(Uint8List(32), bytesPerRow: 16, bytesPerPixel: 4),
            ],
            format: format,
          ),
          isBgra: isBgra,
        )!.conversion;

    test("'BGRA' decodes as BGRA on every desktop platform", () {
      // camera_desktop 2.x, including Linux and Windows, where the platform
      // default would pick RGBA and swap red and blue.
      for (final p in desktops) {
        debugDefaultTargetPlatformOverride = p;
        expect(
          decode(const _FakeImageFormat('BGRA')),
          CameraFrameConversion.bgra2bgr,
          reason: '$p',
        );
      }
    });

    test("'RGBA' decodes as RGBA on every desktop platform", () {
      // camera_desktop 1.x on Linux and Windows. macOS never reports it, but
      // format.raw must still beat the macOS platform default.
      for (final p in desktops) {
        debugDefaultTargetPlatformOverride = p;
        expect(
          decode(const _FakeImageFormat('RGBA')),
          CameraFrameConversion.rgba2bgr,
          reason: '$p',
        );
      }
    });

    test("'rgba8888' decodes as RGBA on every desktop platform", () {
      // camera_web 0.3.6+ emits raw: 'rgba8888' for browser canvas frames;
      // on macOS browsers the host platform default would otherwise pick BGRA
      // and swap red and blue.
      for (final p in desktops) {
        debugDefaultTargetPlatformOverride = p;
        expect(
          decode(const _FakeImageFormat('rgba8888')),
          CameraFrameConversion.rgba2bgr,
          reason: '$p',
        );
      }
    });

    test('an explicit isBgra overrides format.raw', () {
      // Each case runs on a platform whose default agrees with format.raw, so
      // only the explicit argument can produce the expected conversion.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(
        decode(const _FakeImageFormat('BGRA'), isBgra: false),
        CameraFrameConversion.rgba2bgr,
      );

      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      expect(
        decode(const _FakeImageFormat('RGBA'), isBgra: true),
        CameraFrameConversion.bgra2bgr,
      );
      expect(
        decode(const _FakeImageFormat('rgba8888'), isBgra: true),
        CameraFrameConversion.bgra2bgr,
      );
    });

    test('any other format.raw falls back to the host platform', () {
      final cases = <(Object?, String)>[
        (const _FakeImageFormat(1111970369), 'iOS integer FourCC'),
        (const _FakeImageFormat(35), 'Android integer ImageFormat'),
        (const _FakeImageFormat(null), 'null raw'),
        (const _FakeImageFormat('bgra'), 'unrecognized string'),
        (Object(), 'format without raw'),
        (null, 'null format'),
      ];
      for (final (format, label) in cases) {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        expect(
          decode(format),
          CameraFrameConversion.bgra2bgr,
          reason: '$label on macOS',
        );

        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        expect(
          decode(format),
          CameraFrameConversion.rgba2bgr,
          reason: '$label on Linux',
        );
      }
    });
  });

  group('prepareCameraFrameFromImage - YUV420 frames from camera plugins', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    /// [frame] as a `CameraImage` exposing [raw] as `format.raw`, with
    /// [bytesPerPixel] reported per plane.
    _FakeFormattedCameraImage image(
      YuvTestFrame frame, {
      required Object raw,
      required List<int?> bytesPerPixel,
    }) => _FakeFormattedCameraImage(
      width: frame.width,
      height: frame.height,
      planes: [
        for (int i = 0; i < frame.planes.length; i++)
          _FakePlane(
            frame.planes[i].bytes,
            bytesPerRow: frame.planes[i].rowStride,
            bytesPerPixel: bytesPerPixel[i],
          ),
      ],
      format: _FakeImageFormat(raw),
    );

    /// Checks that [got] holds [frame]'s exact packing and reports [frame]'s
    /// real size.
    void expectDecoded(
      CameraFrame? got,
      YuvTestFrame frame,
      CameraFrameConversion conversion,
      String reason,
    ) {
      expect(got, isNotNull, reason: reason);
      expect(got!.conversion, conversion, reason: reason);
      expect(got.width, frame.packedWidth, reason: reason);
      expect(got.height, frame.packedHeight, reason: reason);
      expect(got.strideCols, frame.packedWidth, reason: reason);
      expect(got.visibleWidth, frame.width, reason: reason);
      expect(got.visibleHeight, frame.height, reason: reason);
      expect(got.bytes, frame.expectedPacked(), reason: reason);

      final plan = got.decodePlan();
      expect(plan.visibleWidth, frame.width, reason: reason);
      expect(plan.visibleHeight, frame.height, reason: reason);
      // Never set for YUV: the visible size says whether to crop.
      expect(plan.hasStridePadding, isFalse, reason: reason);
    }

    test('camera_desktop 2.1 macOS NV12 (420v, padded rows)', () {
      // camera_desktop 2.1+ with ImageFormatGroup.yuv420 on macOS: format.raw
      // 875704438, Y plane with bytesPerPixel 1 and CbCr plane with
      // bytesPerPixel 2, each bytesPerRow * rows long, rows padded by
      // CoreVideo. Decoding must not depend on the host platform.
      const sizes = [(640, 480), (1280, 720), (641, 481), (3, 3)];
      for (final (w, h) in sizes) {
        for (final extra in [0, 64]) {
          final frame = YuvTestFrame(
            layout: YuvLayout.nv12,
            width: w,
            height: h,
            yRowStride: align64(w) + extra,
            chromaRowStride: align64(w + (w & 1)) + extra,
            seed: w + h + extra,
          );
          expect(
            frame.planes[1].bytes.length,
            frame.chromaRowStride * ((h + 1) ~/ 2),
          );
          for (final platform in [
            TargetPlatform.macOS,
            TargetPlatform.linux,
            TargetPlatform.windows,
          ]) {
            debugDefaultTargetPlatformOverride = platform;
            expectDecoded(
              prepareCameraFrameFromImage(
                image(frame, raw: 875704438, bytesPerPixel: [1, 2]),
              ),
              frame,
              CameraFrameConversion.yuv2bgrNv12,
              '${w}x$h, row padding +$extra, $platform',
            );
          }
        }
      }
    });

    test('camera_avfoundation iOS NV12 (420v, null bytesPerPixel)', () {
      // camera_avfoundation reports no bytesPerPixel and passes each plane
      // as bytesPerRow * plane height bytes.
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      for (final (w, h) in [(1920, 1080), (1280, 720), (641, 481)]) {
        final frame = YuvTestFrame(
          layout: YuvLayout.nv12,
          width: w,
          height: h,
          yRowStride: align64(w),
          chromaRowStride: align64(w + (w & 1)),
        );
        expectDecoded(
          prepareCameraFrameFromImage(
            image(frame, raw: 875704438, bytesPerPixel: [null, null]),
          ),
          frame,
          CameraFrameConversion.yuv2bgrNv12,
          '${w}x$h',
        );
      }
    });

    test('Android YUV_420_888, semi-planar (NV21) and planar (I420)', () {
      // format.raw 35 (ImageFormat.YUV_420_888). Each plane buffer ends at
      // its last sample, so the semi-planar V plane stops one byte before the
      // final U sample.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      for (final (w, h) in [(640, 480), (641, 481), (3, 3)]) {
        for (final (layout, conversion, chromaBpp) in [
          (YuvLayout.nv21, CameraFrameConversion.yuv2bgrNv21, 2),
          (YuvLayout.i420, CameraFrameConversion.yuv2bgrI420, 1),
        ]) {
          final frame = YuvTestFrame(
            layout: layout,
            width: w,
            height: h,
            yRowStride: align64(w),
            chromaRowStride: align64(w),
          );
          expectDecoded(
            prepareCameraFrameFromImage(
              image(frame, raw: 35, bytesPerPixel: [1, chromaBpp, chromaBpp]),
            ),
            frame,
            conversion,
            '${layout.name} ${w}x$h',
          );
        }
      }
    });

    test(
      'Android 6 to 11 YUV_420_888 at an odd size (chroma rounded down)',
      () {
        // These releases expose an odd-size image with width ~/ 2 by
        // height ~/ 2 chroma samples, each chroma plane ending at its last
        // sample while its rows are as wide as the padded luma rows. The edge
        // pixels must get the nearest real chroma, never the row padding.
        // (Android 12 and newer refuse to expose such an image's planes.)
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        for (final (w, h) in [(641, 481), (641, 480), (640, 481), (5, 5)]) {
          for (final (layout, conversion, chromaBpp) in [
            (YuvLayout.nv21, CameraFrameConversion.yuv2bgrNv21, 2),
            (YuvLayout.i420, CameraFrameConversion.yuv2bgrI420, 1),
          ]) {
            final frame = YuvTestFrame.android(
              layout: layout,
              width: w,
              height: h,
              yRowStride: align64(w),
              chromaRowStride: align64(w) * chromaBpp ~/ 2,
            );
            expectDecoded(
              prepareCameraFrameFromImage(
                image(frame, raw: 35, bytesPerPixel: [1, chromaBpp, chromaBpp]),
              ),
              frame,
              conversion,
              '${layout.name} ${w}x$h',
            );
          }
        }
      },
    );

    test('camera_desktop BGRA and RGBA single plane is unchanged', () {
      // The default on every desktop platform: one 4-channel plane, decoded
      // in place with no copy and no change of size.
      for (final (raw, conversion) in [
        ('BGRA', CameraFrameConversion.bgra2bgr),
        ('RGBA', CameraFrameConversion.rgba2bgr),
      ]) {
        for (final (w, h, rowBytes) in [
          (640, 480, 640 * 4),
          (641, 481, align64(641 * 4)),
        ]) {
          final bytes = Uint8List(rowBytes * h);
          final frame = prepareCameraFrameFromImage(
            _FakeFormattedCameraImage(
              width: w,
              height: h,
              planes: [
                _FakePlane(bytes, bytesPerRow: rowBytes, bytesPerPixel: 4),
              ],
              format: _FakeImageFormat(raw),
            ),
          )!;
          final plan = frame.decodePlan();
          final reason = '$raw ${w}x$h';

          expect(frame.conversion, conversion, reason: reason);
          expect(identical(frame.bytes, bytes), isTrue, reason: reason);
          expect(frame.width, w, reason: reason);
          expect(frame.height, h, reason: reason);
          expect(frame.strideCols, rowBytes ~/ 4, reason: reason);
          expect(frame.visibleWidth, w, reason: reason);
          expect(frame.visibleHeight, h, reason: reason);
          expect(plan.visibleWidth, w, reason: reason);
          expect(plan.visibleHeight, h, reason: reason);
          expect(plan.hasStridePadding, rowBytes != w * 4, reason: reason);
        }
      }
    });
  });

  group('prepareCameraFrameFromImage - single-plane frames that are not '
      'decoded', () {
    // What happens today, unchanged since 4.4.0, for two shapes the camera
    // plugins deliver. Pinned so a change is a decision, not an accident.
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('Android ImageFormatGroup.nv21: one plane, bytesPerPixel 1', () {
      // camera_android and camera_android_camerax repack the image into a
      // single plane holding the whole NV21 buffer.
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      const w = 640, h = 480;
      final image = _FakeFormattedCameraImage(
        width: w,
        height: h,
        planes: [
          _FakePlane(
            Uint8List(w * h * 3 ~/ 2),
            bytesPerRow: w,
            bytesPerPixel: 1,
          ),
        ],
        format: const _FakeImageFormat(17),
      );

      expect(prepareCameraFrameFromImage(image), isNull);
      expect(
        prepareCameraFrame(
          width: w,
          height: h,
          planes: [
            (bytes: image.planes[0].bytes, rowStride: w, pixelStride: 1),
          ],
        ),
        isNull,
      );
    });

    test('iOS BGRA: one plane with a null bytesPerPixel', () {
      // camera_avfoundation reports no bytesPerPixel. A BGRA frame (what
      // ImageFormatGroup.bgra8888 and the plugin's default give, format.raw
      // 1111970369) then arrives as one plane with pixel stride 1, which is
      // not taken for a 4-channel plane.
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      for (final (w, h, rowBytes) in [
        (640, 480, 640 * 4),
        (641, 481, align64(641 * 4)),
      ]) {
        final image = _FakeFormattedCameraImage(
          width: w,
          height: h,
          planes: [
            _FakePlane(
              Uint8List(rowBytes * h),
              bytesPerRow: rowBytes,
              bytesPerPixel: null,
            ),
          ],
          format: const _FakeImageFormat(1111970369),
        );

        expect(prepareCameraFrameFromImage(image), isNull, reason: '${w}x$h');
        expect(
          prepareCameraFrameFromImage(image, isBgra: true),
          isNull,
          reason: '${w}x$h, isBgra: true',
        );
        // Passing the planes with the real pixel stride decodes the frame.
        final frame = prepareCameraFrame(
          width: w,
          height: h,
          planes: [
            (bytes: image.planes[0].bytes, rowStride: rowBytes, pixelStride: 4),
          ],
        )!;
        expect(frame.conversion, CameraFrameConversion.bgra2bgr);
        expect(frame.strideCols, rowBytes ~/ 4);
      }
    });
  });

  group('rotationForFrame - iOS', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    CameraFrameRotation? rotate({
      int width = 1920,
      int height = 1080,
      int sensorOrientation = 90,
      bool isFrontCamera = false,
      DeviceOrientation deviceOrientation = DeviceOrientation.portraitUp,
    }) => rotationForFrame(
      width: width,
      height: height,
      sensorOrientation: sensorOrientation,
      isFrontCamera: isFrontCamera,
      deviceOrientation: deviceOrientation,
    );

    test('portrait with a landscape buffer rotates by sensor orientation', () {
      expect(rotate(sensorOrientation: 90), CameraFrameRotation.cw90);
      expect(rotate(sensorOrientation: 270), CameraFrameRotation.cw270);
      expect(rotate(sensorOrientation: 0), isNull);
      expect(rotate(sensorOrientation: 180), isNull);
    });

    test('portraitDown is still portrait', () {
      expect(
        rotate(deviceOrientation: DeviceOrientation.portraitDown),
        CameraFrameRotation.cw90,
      );
    });

    test('landscape device orientations need no rotation', () {
      expect(
        rotate(deviceOrientation: DeviceOrientation.landscapeLeft),
        isNull,
      );
      expect(
        rotate(deviceOrientation: DeviceOrientation.landscapeRight),
        isNull,
      );
    });

    test('an already-portrait buffer is not rotated again', () {
      expect(rotate(width: 1080, height: 1920), isNull);
      expect(
        rotate(width: 1080, height: 1080),
        isNull,
        reason: 'square counts as height >= width',
      );
    });
  });

  group('rotationForFrame - Android', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    CameraFrameRotation? rotate({
      required int sensorOrientation,
      required bool isFrontCamera,
      required DeviceOrientation deviceOrientation,
    }) => rotationForFrame(
      width: 1920,
      height: 1080,
      sensorOrientation: sensorOrientation,
      isFrontCamera: isFrontCamera,
      deviceOrientation: deviceOrientation,
    );

    test('back camera subtracts device rotation from sensor orientation', () {
      // sensor 90, portraitUp (0) -> 90
      expect(
        rotate(
          sensorOrientation: 90,
          isFrontCamera: false,
          deviceOrientation: DeviceOrientation.portraitUp,
        ),
        CameraFrameRotation.cw90,
      );
      // sensor 90, landscapeLeft (90) -> 0, i.e. no rotation
      expect(
        rotate(
          sensorOrientation: 90,
          isFrontCamera: false,
          deviceOrientation: DeviceOrientation.landscapeLeft,
        ),
        isNull,
      );
      // sensor 90, portraitDown (180) -> 270 (wraps via +360)
      expect(
        rotate(
          sensorOrientation: 90,
          isFrontCamera: false,
          deviceOrientation: DeviceOrientation.portraitDown,
        ),
        CameraFrameRotation.cw270,
      );
      // sensor 90, landscapeRight (270) -> 180
      expect(
        rotate(
          sensorOrientation: 90,
          isFrontCamera: false,
          deviceOrientation: DeviceOrientation.landscapeRight,
        ),
        CameraFrameRotation.cw180,
      );
    });

    test('front camera adds device rotation instead of subtracting', () {
      // The mirrored sensor is why the sign flips; getting this backwards
      // shows up as upside-down selfie preview.
      expect(
        rotate(
          sensorOrientation: 270,
          isFrontCamera: true,
          deviceOrientation: DeviceOrientation.portraitUp,
        ),
        CameraFrameRotation.cw270,
      );
      expect(
        rotate(
          sensorOrientation: 270,
          isFrontCamera: true,
          deviceOrientation: DeviceOrientation.landscapeLeft,
        ),
        isNull,
        reason: '(270 + 90) % 360 == 0',
      );
      expect(
        rotate(
          sensorOrientation: 270,
          isFrontCamera: true,
          deviceOrientation: DeviceOrientation.portraitDown,
        ),
        CameraFrameRotation.cw90,
      );
    });

    test('front and back disagree except where the arithmetic coincides', () {
      final back = rotate(
        sensorOrientation: 90,
        isFrontCamera: false,
        deviceOrientation: DeviceOrientation.landscapeLeft,
      );
      final front = rotate(
        sensorOrientation: 90,
        isFrontCamera: true,
        deviceOrientation: DeviceOrientation.landscapeLeft,
      );

      expect(back, isNull, reason: '(90 - 90) == 0');
      expect(front, CameraFrameRotation.cw180, reason: '(90 + 90) == 180');
    });
  });

  group('rotationForFrame - other platforms', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('desktop platforms never rotate', () {
      for (final p in [
        TargetPlatform.macOS,
        TargetPlatform.linux,
        TargetPlatform.windows,
      ]) {
        debugDefaultTargetPlatformOverride = p;
        expect(
          rotationForFrame(
            width: 1920,
            height: 1080,
            sensorOrientation: 90,
            isFrontCamera: false,
            deviceOrientation: DeviceOrientation.portraitUp,
          ),
          isNull,
          reason: '$p delivers upright frames',
        );
      }
    });
  });
}

class _FakePlane {
  _FakePlane(
    this.bytes, {
    required this.bytesPerRow,
    required this.bytesPerPixel,
  });

  final Uint8List bytes;
  final int bytesPerRow;
  final int? bytesPerPixel;
}

class _FakeCameraImage {
  _FakeCameraImage({
    required this.width,
    required this.height,
    required this.planes,
  });

  final int width;
  final int height;
  final List<_FakePlane> planes;
}

class _FakeImageFormat {
  const _FakeImageFormat(this.raw);

  final Object? raw;
}

/// A [_FakeCameraImage] that also exposes `format`, as a real `CameraImage`
/// does.
class _FakeFormattedCameraImage extends _FakeCameraImage {
  _FakeFormattedCameraImage({
    required super.width,
    required super.height,
    required super.planes,
    required this.format,
  });

  final Object? format;
}
