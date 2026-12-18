// Offline text-line baseline dewarping for curved book pages.
//
// Approach:
//   1. Downscale to <= 480px wide, grayscale, adaptive threshold (inverted
//      so dark ink strokes = 255).
//   2. Horizontally dilate ink so each printed line forms a continuous ribbon.
//   3. Measure ribbon vertical center y(x) across vertical columns.
//   4. Fit a smooth quadratic baseline bow curve dy(x) = a*u^2 + b*u + c
//      (where u in [-1, 1]) by taking the median vertical deviation across
//      well-supported text lines.
//   5. Apply bilinear vertical resampling across the full-resolution page
//      when a real curve (0.35%..7% of page height) is detected, leaving
//      already-flat documents untouched.

import 'dart:math';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

class DewarpResult {
  final cv.Mat image;
  final bool applied;
  final double maxCorrectionPx;
  const DewarpResult(this.image, this.applied, this.maxCorrectionPx);
}

class PageDewarper {
  static const int _analysisMaxWidth = 480;
  static const int _numStrips = 12;

  /// Straightens bowed horizontal text lines on a BGR CV_8UC3 page [input].
  /// Caller owns and must dispose `result.image`.
  static DewarpResult dewarp(cv.Mat input) {
    if (input.isEmpty || input.channels != 3) {
      return DewarpResult(input.clone(), false, 0);
    }

    final fullW = input.cols;
    final fullH = input.rows;
    final scale =
        fullW > _analysisMaxWidth ? _analysisMaxWidth / fullW : 1.0;
    final smallW = max(64, (fullW * scale).round());
    final smallH = max(64, (fullH * scale).round());

    cv.Mat small = cv.Mat.empty();
    cv.Mat gray = cv.Mat.empty();
    cv.Mat binary = cv.Mat.empty();
    cv.Mat kernel = cv.Mat.empty();
    cv.Mat ribbons = cv.Mat.empty();
    try {
      small = scale < 1.0
          ? cv.resize(input, (smallW, smallH), interpolation: cv.INTER_AREA)
          : input.clone();
      gray = cv.cvtColor(small, cv.COLOR_BGR2GRAY);
      binary = cv.adaptiveThreshold(
        gray,
        255,
        cv.ADAPTIVE_THRESH_GAUSSIAN_C,
        cv.THRESH_BINARY_INV,
        21,
        10,
      );
      kernel = cv.getStructuringElement(cv.MORPH_RECT, (21, 3));
      ribbons = cv.dilate(binary, kernel);

      final coeffs = _estimateBowQuadratic(ribbons.data, smallW, smallH);
      if (coeffs == null) {
        return DewarpResult(input.clone(), false, 0);
      }

      // Compute vertical shift dy(x) in full-resolution pixels.
      final shiftByCol = Float32List(fullW);
      var minShift = double.infinity;
      var maxShift = double.negativeInfinity;
      for (var x = 0; x < fullW; x++) {
        final u = (2.0 * x / max(1, fullW - 1)) - 1.0;
        final dySmall = coeffs.$1 * u * u + coeffs.$2 * u + coeffs.$3;
        final dyFull = dySmall / scale;
        shiftByCol[x] = dyFull;
        if (dyFull < minShift) minShift = dyFull;
        if (dyFull > maxShift) maxShift = dyFull;
      }

      final amplitude = maxShift - minShift;
      final minUseful = fullH * 0.0035;
      final maxSafe = fullH * 0.12;
      if (amplitude < minUseful || amplitude > maxSafe) {
        return DewarpResult(input.clone(), false, 0);
      }

      // Re-center curve around 0 so the overall page stays framed.
      final meanShift = (minShift + maxShift) * 0.5;
      for (var x = 0; x < fullW; x++) {
        shiftByCol[x] -= meanShift;
      }

      final srcData = input.data;
      final outData = Uint8List(srcData.length);
      final maxY = (fullH - 1).toDouble();

      for (var x = 0; x < fullW; x++) {
        final dy = shiftByCol[x];
        for (var y = 0; y < fullH; y++) {
          final sy = (y + dy).clamp(0.0, maxY);
          final y0 = sy.floor();
          final y1 = min(fullH - 1, y0 + 1);
          final fy = sy - y0;
          final inv = 1.0 - fy;

          final dstIdx = (y * fullW + x) * 3;
          final p0 = (y0 * fullW + x) * 3;
          final p1 = (y1 * fullW + x) * 3;
          outData[dstIdx] = (srcData[p0] * inv + srcData[p1] * fy).round();
          outData[dstIdx + 1] =
              (srcData[p0 + 1] * inv + srcData[p1 + 1] * fy).round();
          outData[dstIdx + 2] =
              (srcData[p0 + 2] * inv + srcData[p1 + 2] * fy).round();
        }
      }

      return DewarpResult(
        _matFromBgrBytes(outData, fullW, fullH),
        true,
        amplitude * 0.5,
      );
    } finally {
      small.dispose();
      gray.dispose();
      binary.dispose();
      kernel.dispose();
      ribbons.dispose();
    }
  }

  /// Estimates a quadratic curve dy(u) = a*u^2 + b*u + c (u in [-1, 1]) by
  /// measuring the relative vertical bow of horizontal text ribbons.
  static (double, double, double)? _estimateBowQuadratic(
    Uint8List mask,
    int w,
    int h,
  ) {
    final stripW = w / _numStrips;
    final bandCount = List<List<({double top, double bottom, double mid})>>
        .generate(_numStrips, (_) => []);

    for (var s = 0; s < _numStrips; s++) {
      final xStart = (s * stripW).round();
      final xEnd = min(w, ((s + 1) * stripW).round());
      final rowThreshold = max(1, ((xEnd - xStart) * 0.35).round());

      var inRun = false;
      var runStart = 0;
      for (var y = 0; y < h; y++) {
        var hits = 0;
        final row = y * w;
        for (var x = xStart; x < xEnd; x++) {
          if (mask[row + x] > 127) hits++;
        }
        final active = hits >= rowThreshold;
        if (active && !inRun) {
          inRun = true;
          runStart = y;
        } else if (!active && inRun) {
          inRun = false;
          final height = y - runStart;
          if (height >= 2 && height <= h * 0.08) {
            bandCount[s].add((
              top: runStart.toDouble(),
              bottom: y.toDouble(),
              mid: (runStart + y) * 0.5,
            ));
          }
        }
      }
    }

    // Build per-column relative vertical offsets from tracked text lines.
    final stripOffsets = List<List<double>>.generate(_numStrips, (_) => []);
    const centerIdx = _numStrips ~/ 2;
    final anchorLines = bandCount[centerIdx];
    if (anchorLines.length < 3) return null;

    final maxMatchDist = h * 0.055;
    for (final anchor in anchorLines) {
      final matched = <int, double>{centerIdx: anchor.mid};

      // Track outward right from center.
      var prevY = anchor.mid;
      for (var s = centerIdx + 1; s < _numStrips; s++) {
        final match = _nearestBand(bandCount[s], prevY, maxMatchDist);
        if (match == null) break;
        matched[s] = match;
        prevY = match;
      }

      // Track outward left from center.
      prevY = anchor.mid;
      for (var s = centerIdx - 1; s >= 0; s--) {
        final match = _nearestBand(bandCount[s], prevY, maxMatchDist);
        if (match == null) break;
        matched[s] = match;
        prevY = match;
      }

      if (matched.length < (_numStrips * 0.5).ceil()) continue;
      final meanY = matched.values.reduce((a, b) => a + b) / matched.length;
      for (final entry in matched.entries) {
        stripOffsets[entry.key].add(entry.value - meanY);
      }
    }

    final xs = <double>[];
    final ys = <double>[];
    for (var s = 0; s < _numStrips; s++) {
      final offsets = stripOffsets[s];
      if (offsets.length < 3) continue;
      offsets.sort();
      final median = offsets[offsets.length ~/ 2];
      final u = (2.0 * (s + 0.5) / _numStrips) - 1.0;
      xs.add(u);
      ys.add(median);
    }
    if (xs.length < 5) return null;

    return _fitQuadratic(xs, ys);
  }

  static double? _nearestBand(
    List<({double top, double bottom, double mid})> bands,
    double targetY,
    double maxDist,
  ) {
    double? best;
    var bestD = maxDist;
    for (final b in bands) {
      final d = (b.mid - targetY).abs();
      if (d < bestD) {
        bestD = d;
        best = b.mid;
      }
    }
    return best;
  }

  /// Least-squares quadratic fit y = a*u^2 + b*u + c using 3x3 Gaussian elim.
  static (double, double, double)? _fitQuadratic(
    List<double> u,
    List<double> y,
  ) {
    double s0 = 0, s1 = 0, s2 = 0, s3 = 0, s4 = 0;
    double t0 = 0, t1 = 0, t2 = 0;
    for (var i = 0; i < u.length; i++) {
      final x = u[i];
      final x2 = x * x;
      s0 += 1;
      s1 += x;
      s2 += x2;
      s3 += x2 * x;
      s4 += x2 * x2;
      t0 += y[i];
      t1 += y[i] * x;
      t2 += y[i] * x2;
    }

    // Matrix for [a, b, c]: rows ordered [x^2, x, 1].
    final m = [
      [s4, s3, s2, t2],
      [s3, s2, s1, t1],
      [s2, s1, s0, t0],
    ];

    for (var col = 0; col < 3; col++) {
      var pivot = col;
      for (var r = col + 1; r < 3; r++) {
        if (m[r][col].abs() > m[pivot][col].abs()) pivot = r;
      }
      if (m[pivot][col].abs() < 1e-8) return null;
      final tmp = m[col];
      m[col] = m[pivot];
      m[pivot] = tmp;

      final div = m[col][col];
      for (var c = col; c < 4; c++) {
        m[col][c] /= div;
      }
      for (var r = 0; r < 3; r++) {
        if (r == col) continue;
        final factor = m[r][col];
        for (var c = col; c < 4; c++) {
          m[r][c] -= factor * m[col][c];
        }
      }
    }
    return (m[0][3], m[1][3], m[2][3]);
  }

  static cv.Mat _matFromBgrBytes(Uint8List bgr, int width, int height) {
    final rowStride = width * 3;
    final paddedRowStride = (rowStride + 3) & ~3;
    final pixelDataSize = paddedRowStride * height;
    const headerSize = 54;
    final fileSize = headerSize + pixelDataSize;
    final bmp = Uint8List(fileSize);
    final bd = ByteData.sublistView(bmp);

    bmp[0] = 0x42; // 'B'
    bmp[1] = 0x4D; // 'M'
    bd.setUint32(2, fileSize, Endian.little);
    bd.setUint32(10, headerSize, Endian.little);

    bd.setUint32(14, 40, Endian.little);
    bd.setInt32(18, width, Endian.little);
    bd.setInt32(22, -height, Endian.little);
    bd.setUint16(26, 1, Endian.little);
    bd.setUint16(28, 24, Endian.little);
    bd.setUint32(34, pixelDataSize, Endian.little);

    for (var y = 0; y < height; y++) {
      final srcStart = y * rowStride;
      final dstStart = headerSize + y * paddedRowStride;
      bmp.setRange(dstStart, dstStart + rowStride, bgr, srcStart);
    }
    return cv.imdecode(bmp, cv.IMREAD_COLOR);
  }
}
