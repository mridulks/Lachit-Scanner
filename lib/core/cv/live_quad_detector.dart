// Fast, 100% offline live-preview quad detection and temporal smoothing.
//
// Downsamples raw CameraImage planes (Android YUV420 Y-plane or iOS BGRA8888)
// into a tiny upright BMP in pure Dart, runs the proven `EdgeDetector` inside
// a background isolate, and smooths corner coordinates across frames so the
// viewfinder border feels steady (similar to commercial scanner apps).

import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'edge_detector.dart';

class NormalizedQuad {
  /// Corners in normalized preview space `[0..1, 0..1]`, ordered
  /// `[topLeft, topRight, bottomRight, bottomLeft]`.
  final List<Point<double>> corners;
  final bool isStable;

  const NormalizedQuad(this.corners, {required this.isStable});
}

/// Pure-Dart payload sent from the camera stream callback into `Isolate.run`.
class LiveFramePacket {
  final Uint8List bmpBytes;
  final int width;
  final int height;
  final double minAreaFraction;

  const LiveFramePacket({
    required this.bmpBytes,
    required this.width,
    required this.height,
    required this.minAreaFraction,
  });
}

class LiveQuadDetector {
  static const int _targetLongSide = 220;

  /// Converts a raw YUV420 (Android) or BGRA8888 (iOS) frame into a small,
  /// upright uncompressed 24-bit BMP matching the portrait UI orientation.
  /// Returns `null` if the plane layout is unsupported.
  static LiveFramePacket? packFrame({
    required List<Uint8List> planes,
    required List<int> bytesPerRow,
    required List<int?> bytesPerPixel,
    required int rawWidth,
    required int rawHeight,
    required int sensorOrientation,
    required bool isBgra,
    required double minAreaFraction,
  }) {
    if (planes.isEmpty || rawWidth <= 0 || rawHeight <= 0) return null;

    final rot = ((sensorOrientation % 360) + 360) % 360;
    final swapAxes = rot == 90 || rot == 270;
    final uprightW = swapAxes ? rawHeight : rawWidth;
    final uprightH = swapAxes ? rawWidth : rawHeight;

    final scale = _targetLongSide / max(uprightW, uprightH);
    final outW = max(32, (uprightW * scale).round());
    final outH = max(32, (uprightH * scale).round());

    final rowStride = outW * 3;
    final paddedRowStride = (rowStride + 3) & ~3;
    final pixelDataSize = paddedRowStride * outH;
    const headerSize = 54;
    final fileSize = headerSize + pixelDataSize;
    final bmp = Uint8List(fileSize);
    final bd = ByteData.sublistView(bmp);

    // 24-bit top-down uncompressed BMP header.
    bmp[0] = 0x42; // 'B'
    bmp[1] = 0x4D; // 'M'
    bd.setUint32(2, fileSize, Endian.little);
    bd.setUint32(10, headerSize, Endian.little);
    bd.setUint32(14, 40, Endian.little);
    bd.setInt32(18, outW, Endian.little);
    bd.setInt32(22, -outH, Endian.little);
    bd.setUint16(26, 1, Endian.little);
    bd.setUint16(28, 24, Endian.little);
    bd.setUint32(34, pixelDataSize, Endian.little);

    final yPlane = planes[0];
    final yRowStride = bytesPerRow[0];
    final bpp = isBgra ? (bytesPerPixel[0] ?? 4) : (bytesPerPixel[0] ?? 1);

    for (var dy = 0; dy < outH; dy++) {
      final dstRow = headerSize + dy * paddedRowStride;
      final uy = (dy * (uprightH - 1) / max(1, outH - 1)).round();
      for (var dx = 0; dx < outW; dx++) {
        final ux = (dx * (uprightW - 1) / max(1, outW - 1)).round();

        // Map upright portrait coords back to raw camera sensor coords.
        int sx, sy;
        if (rot == 90) {
          sx = uy;
          sy = rawHeight - 1 - ux;
        } else if (rot == 270) {
          sx = rawWidth - 1 - uy;
          sy = ux;
        } else if (rot == 180) {
          sx = rawWidth - 1 - ux;
          sy = rawHeight - 1 - uy;
        } else {
          sx = ux;
          sy = uy;
        }

        final p = sy * yRowStride + sx * bpp;
        if (p < 0 || p >= yPlane.length) continue;

        final d = dstRow + dx * 3;
        if (isBgra && p + 2 < yPlane.length) {
          bmp[d] = yPlane[p];
          bmp[d + 1] = yPlane[p + 1];
          bmp[d + 2] = yPlane[p + 2];
        } else {
          final luma = yPlane[p];
          bmp[d] = luma;
          bmp[d + 1] = luma;
          bmp[d + 2] = luma;
        }
      }
    }

    return LiveFramePacket(
      bmpBytes: bmp,
      width: outW,
      height: outH,
      minAreaFraction: minAreaFraction,
    );
  }

  /// Runs `EdgeDetector` in a background isolate and returns normalized
  /// corners `[0..1, 0..1]` ordered TL, TR, BR, BL.
  static Future<List<Point<double>>?> detectNormalized(LiveFramePacket packet) {
    return Isolate.run(() {
      final quad = EdgeDetector.detect(
        packet.bmpBytes,
        minAreaFraction: packet.minAreaFraction,
      );
      if (quad == null) return null;
      return quad.corners
          .map((p) => Point<double>(
                (p.x / packet.width).clamp(0.0, 1.0),
                (p.y / packet.height).clamp(0.0, 1.0),
              ))
          .toList();
    });
  }
}

/// Multi-frame exponential moving average smoother with miss-hold and
/// stability detection so the live preview quad feels rock-steady.
class QuadSmoother {
  static const double _alpha = 0.45;
  static const double _jumpResetThreshold = 0.25;
  static const double _stableThreshold = 0.03;
  static const int _maxMisses = 3;
  static const int _stableFramesRequired = 2;

  List<Point<double>>? _smoothed;
  int _misses = 0;
  int _stableFrames = 0;

  NormalizedQuad? update(List<Point<double>>? detected) {
    if (detected == null || detected.length != 4) {
      _misses++;
      _stableFrames = 0;
      if (_misses > _maxMisses) {
        _smoothed = null;
        return null;
      }
      return _smoothed == null
          ? null
          : NormalizedQuad(_smoothed!, isStable: false);
    }

    _misses = 0;
    final prev = _smoothed;
    if (prev == null) {
      _smoothed = List<Point<double>>.of(detected);
      _stableFrames = 0;
      return NormalizedQuad(_smoothed!, isStable: false);
    }

    var maxMove = 0.0;
    for (var i = 0; i < 4; i++) {
      final dx = detected[i].x - prev[i].x;
      final dy = detected[i].y - prev[i].y;
      final d = sqrt(dx * dx + dy * dy);
      if (d > maxMove) maxMove = d;
    }

    if (maxMove > _jumpResetThreshold) {
      _smoothed = List<Point<double>>.of(detected);
      _stableFrames = 0;
      return NormalizedQuad(_smoothed!, isStable: false);
    }

    _smoothed = [
      for (var i = 0; i < 4; i++)
        Point<double>(
          prev[i].x + (detected[i].x - prev[i].x) * _alpha,
          prev[i].y + (detected[i].y - prev[i].y) * _alpha,
        ),
    ];

    if (maxMove <= _stableThreshold) {
      _stableFrames++;
    } else {
      _stableFrames = 0;
    }

    return NormalizedQuad(
      _smoothed!,
      isStable: _stableFrames >= _stableFramesRequired,
    );
  }

  void reset() {
    _smoothed = null;
    _misses = 0;
    _stableFrames = 0;
  }
}
