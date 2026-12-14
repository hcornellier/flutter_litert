/// Synthetic YUV420 camera frames shaped like the ones camera plugins
/// deliver, plus independent references for what `packYuv420` must produce
/// from them. Shared by the YUV and camera-frame tests.
library;

import 'dart:typed_data';

import 'package:flutter_litert/flutter_litert.dart';

/// Value of every row-stride padding byte, so padding that leaks into a
/// packed buffer shows up as a wrong byte.
const int paddingByte = 0xEE;

/// The next multiple of 64 at or above [n], the row alignment CoreVideo and
/// most Android camera HALs use.
int align64(int n) => (n + 63) & ~63;

/// One synthetic camera frame: its planes as a camera plugin hands them over,
/// and the unpadded chroma memory those planes view.
class YuvTestFrame {
  YuvTestFrame._({
    required this.layout,
    required this.width,
    required this.height,
    required this.planes,
    required this.yRowStride,
    required this.chromaRowStride,
    required this.yuv,
  });

  /// Builds a [width] x [height] frame in [layout] with seeded pseudo-random
  /// samples. [yRowStride] and [chromaRowStride] default to the tight row
  /// size.
  ///
  /// - [YuvLayout.nv12]: two planes, Y and interleaved CbCr, each
  ///   `rowStride * rows` bytes long (camera_avfoundation on iOS, and
  ///   camera_desktop 2.1+ on macOS).
  /// - [YuvLayout.nv21]: three planes as Android's `YUV_420_888` exposes a
  ///   semi-planar VU buffer: U and V view the same memory one byte apart,
  ///   with pixel stride 2. Like the Android `ByteBuffer`s, every plane ends
  ///   at its last sample instead of at the end of its last row, so the V
  ///   plane stops one byte before the final U sample.
  /// - [YuvLayout.i420]: three planes with pixel stride 1, each ending at
  ///   its last sample.
  factory YuvTestFrame({
    required YuvLayout layout,
    required int width,
    required int height,
    int? yRowStride,
    int? chromaRowStride,
    int seed = 1,
  }) {
    final int cw = (width + 1) ~/ 2;
    final int ch = (height + 1) ~/ 2;
    final int ys = yRowStride ?? width;
    final int cs = chromaRowStride ?? (layout == YuvLayout.i420 ? cw : 2 * cw);
    // A small linear congruential generator whose products stay exact in
    // JavaScript doubles, so web runs see the same samples as the VM.
    int state = seed % 65537;
    int next() {
      state = (state * 75 + 74) % 65537;
      return state & 0xff;
    }

    // Unpadded samples, indexed [plane][row * cols + col].
    final yuv = (
      y: Uint8List.fromList(List.generate(width * height, (_) => next())),
      u: Uint8List.fromList(List.generate(cw * ch, (_) => next())),
      v: Uint8List.fromList(List.generate(cw * ch, (_) => next())),
    );

    Uint8List padded(int rows, int rowStride) =>
        Uint8List(rows * rowStride)
          ..fillRange(0, rows * rowStride, paddingByte);

    final Uint8List yFull = padded(height, ys);
    for (int r = 0; r < height; r++) {
      yFull.setRange(r * ys, r * ys + width, yuv.y, r * width);
    }

    final List<CameraPlane> planes;
    switch (layout) {
      case YuvLayout.nv12:
        final cbcr = padded(ch, cs);
        for (int r = 0; r < ch; r++) {
          for (int c = 0; c < cw; c++) {
            cbcr[r * cs + 2 * c] = yuv.u[r * cw + c];
            cbcr[r * cs + 2 * c + 1] = yuv.v[r * cw + c];
          }
        }
        planes = [
          (bytes: yFull, rowStride: ys, pixelStride: 1),
          (bytes: cbcr, rowStride: cs, pixelStride: 2),
        ];
      case YuvLayout.nv21:
        final vu = padded(ch, cs);
        for (int r = 0; r < ch; r++) {
          for (int c = 0; c < cw; c++) {
            vu[r * cs + 2 * c] = yuv.v[r * cw + c];
            vu[r * cs + 2 * c + 1] = yuv.u[r * cw + c];
          }
        }
        // Each plane runs from its first sample to its last one.
        final int planeLength = cs * (ch - 1) + 2 * (cw - 1) + 1;
        planes = [
          (
            bytes: _view(yFull, 0, ys * (height - 1) + width),
            rowStride: ys,
            pixelStride: 1,
          ),
          (bytes: _view(vu, 1, planeLength), rowStride: cs, pixelStride: 2),
          (bytes: _view(vu, 0, planeLength), rowStride: cs, pixelStride: 2),
        ];
      case YuvLayout.i420:
        Uint8List chroma(Uint8List samples) {
          final out = padded(ch, cs);
          for (int r = 0; r < ch; r++) {
            out.setRange(r * cs, r * cs + cw, samples, r * cw);
          }
          return _view(out, 0, cs * (ch - 1) + cw);
        }
        planes = [
          (
            bytes: _view(yFull, 0, ys * (height - 1) + width),
            rowStride: ys,
            pixelStride: 1,
          ),
          (bytes: chroma(yuv.u), rowStride: cs, pixelStride: 1),
          (bytes: chroma(yuv.v), rowStride: cs, pixelStride: 1),
        ];
    }

    return YuvTestFrame._(
      layout: layout,
      width: width,
      height: height,
      planes: planes,
      yRowStride: ys,
      chromaRowStride: cs,
      yuv: yuv,
    );
  }

  final YuvLayout layout;
  final int width;
  final int height;
  final List<CameraPlane> planes;
  final int yRowStride;
  final int chromaRowStride;

  /// The frame's samples without any padding: [width] x [height] luma and
  /// `(width + 1) ~/ 2` x `(height + 1) ~/ 2` of each chroma plane.
  final ({Uint8List y, Uint8List u, Uint8List v}) yuv;

  /// [width] and [height] rounded up to even: the packed buffer's size.
  int get packedWidth => width + (width & 1);
  int get packedHeight => height + (height & 1);

  /// Packs this frame with `packYuv420`.
  PackedYuv? pack({Uint8List? into}) => packYuv420(
    width: width,
    height: height,
    y: planes[0],
    u: planes[1],
    v: planes.length > 2 ? planes[2] : null,
    into: into,
  );

  /// The YUV sample of visible pixel ([x], [y]), read from the unpadded
  /// samples: what any correct decode of the frame sees there.
  (int, int, int) sampleAt(int x, int y) {
    final int c = (y ~/ 2) * ((width + 1) ~/ 2) + x ~/ 2;
    return (yuv.y[y * width + x], yuv.u[c], yuv.v[c]);
  }

  /// The packed bytes `packYuv420` must return, built pixel by pixel: the
  /// last luma column and row repeated into the padding of an odd-sized
  /// frame, then the chroma samples in [layout] order.
  Uint8List expectedPacked() {
    final int pw = packedWidth, ph = packedHeight;
    final int cw = pw ~/ 2, ch = ph ~/ 2;
    final out = <int>[];
    for (int r = 0; r < ph; r++) {
      final int sr = r < height ? r : height - 1;
      for (int c = 0; c < pw; c++) {
        out.add(yuv.y[sr * width + (c < width ? c : width - 1)]);
      }
    }
    switch (layout) {
      case YuvLayout.nv12:
        for (int i = 0; i < cw * ch; i++) {
          out
            ..add(yuv.u[i])
            ..add(yuv.v[i]);
        }
      case YuvLayout.nv21:
        for (int i = 0; i < cw * ch; i++) {
          out
            ..add(yuv.v[i])
            ..add(yuv.u[i]);
        }
      case YuvLayout.i420:
        out
          ..addAll(yuv.u)
          ..addAll(yuv.v);
    }
    return Uint8List.fromList(out);
  }
}

/// The YUV sample at pixel ([x], [y]) of a packed [width] x [height] buffer,
/// read the way OpenCV's `COLOR_YUV2BGR_NV12`, `_NV21` and `_I420` read it.
(int, int, int) packedSampleAt(
  Uint8List bytes,
  YuvLayout layout,
  int width,
  int height,
  int x,
  int y,
) {
  final int luma = bytes[y * width + x];
  final int ySize = width * height;
  switch (layout) {
    case YuvLayout.nv12:
      final int i = ySize + (y ~/ 2) * width + (x ~/ 2) * 2;
      return (luma, bytes[i], bytes[i + 1]);
    case YuvLayout.nv21:
      final int i = ySize + (y ~/ 2) * width + (x ~/ 2) * 2;
      return (luma, bytes[i + 1], bytes[i]);
    case YuvLayout.i420:
      final int i = (y ~/ 2) * (width ~/ 2) + x ~/ 2;
      return (luma, bytes[ySize + i], bytes[ySize + ySize ~/ 4 + i]);
  }
}

Uint8List _view(Uint8List bytes, int start, int length) =>
    Uint8List.sublistView(bytes, start, start + length);
