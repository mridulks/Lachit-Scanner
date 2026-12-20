// Offline finger removal for scanned book/document pages.
//
// Strategy:
//   1. Downscale for speed and convert BGR -> YCrCb (robust across varied
//      skin tones and indoor lighting).
//   2. Detect skin-tone candidates restricted to the outer margin band.
//   3. Keep only connected components that touch an image border and have a
//      plausible finger area (0.15%..12% of the frame) — prevents erasing
//      warm illustrations, photos, or text inside the page.
//   4. Sample the local bright unmasked paper color near each removed area
//      and blend back with a softly feathered mask so margins look clean.

import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

class FingerRemovalResult {
  final cv.Mat image;
  final int removedRegions;
  const FingerRemovalResult(this.image, this.removedRegions);
}

class FingerRemover {
  static const int _analysisMaxWidth = 480;

  /// Removes fingers intruding from the outer edges of [input] (BGR CV_8UC3).
  /// Caller owns and must dispose the returned `result.image` Mat.
  static FingerRemovalResult remove(cv.Mat input) {
    if (input.isEmpty || input.channels != 3) {
      return FingerRemovalResult(input.clone(), 0);
    }

    final fullW = input.cols;
    final fullH = input.rows;
    final scale =
        fullW > _analysisMaxWidth ? _analysisMaxWidth / fullW : 1.0;
    final smallW = max(32, (fullW * scale).round());
    final smallH = max(32, (fullH * scale).round());

    cv.Mat smallBgr = cv.Mat.empty();
    cv.Mat smallYcc = cv.Mat.empty();
    try {
      smallBgr = scale < 1.0
          ? cv.resize(input, (smallW, smallH), interpolation: cv.INTER_AREA)
          : input.clone();
      smallYcc = cv.cvtColor(smallBgr, cv.COLOR_BGR2YCrCb);

      final yccData = smallYcc.data;
      final bgrSmallData = smallBgr.data;
      final total = smallW * smallH;

      // Estimate the page's paper baseline (brightest ~35% of sampled pixels)
      // so cream/yellowish paper is never mistaken for warm skin tones.
      final ySamples = <int>[];
      final crSamples = <int>[];
      final cbSamples = <int>[];
      final sampleStep = max(1, total ~/ 3000);
      for (var i = 0; i < total; i += sampleStep) {
        final p = i * 3;
        ySamples.add(yccData[p]);
      }
      ySamples.sort();
      final paperLumaFloor = ySamples[(ySamples.length * 0.65).floor()];
      final brightY = <int>[];
      for (var i = 0; i < total; i += sampleStep) {
        final p = i * 3;
        final yv = yccData[p];
        if (yv >= paperLumaFloor) {
          brightY.add(yv);
          crSamples.add(yccData[p + 1]);
          cbSamples.add(yccData[p + 2]);
        }
      }
      brightY.sort();
      crSamples.sort();
      cbSamples.sort();
      final paperY = brightY.isEmpty ? 220 : brightY[brightY.length ~/ 2];
      final paperCr = crSamples.isEmpty ? 128 : crSamples[crSamples.length ~/ 2];
      final paperCb = cbSamples.isEmpty ? 128 : cbSamples[cbSamples.length ~/ 2];
      final paperDiff = paperCr - paperCb;

      // Margin zones where fingers holding a book realistically appear.
      final leftBand = (smallW * 0.16).round();
      final rightBand = smallW - leftBand;
      final topBand = (smallH * 0.10).round();
      final bottomBand = smallH - (smallH * 0.18).round();

      final rawSkin = Uint8List(total);
      for (var y = 0; y < smallH; y++) {
        final inVerticalMargin = y < topBand || y >= bottomBand;
        for (var x = 0; x < smallW; x++) {
          final inMargin =
              inVerticalMargin || x < leftBand || x >= rightBand;
          if (!inMargin) continue;
          final idx = y * smallW + x;
          final p = idx * 3;
          final yVal = yccData[p];
          final cr = yccData[p + 1];
          final cb = yccData[p + 2];
          if (yVal > 40 &&
              yVal < paperY - 30 &&
              cr >= 134 &&
              cr <= 180 &&
              cb >= 75 &&
              cb <= 122 &&
              (cr - cb) >= paperDiff + 10) {
            rawSkin[idx] = 1;
          }
        }
      }

      // Connected-component filter: keep only border-touching regions
      // whose area looks like a finger rather than noise or a warm table.
      final minArea = max(12, (total * 0.0015).round());
      final maxArea = (total * 0.12).round();
      final visited = Uint8List(total);
      final keepMask = Uint8List(total);
      var removedRegions = 0;

      for (var y = 0; y < smallH; y++) {
        for (var x = 0; x < smallW; x++) {
          final start = y * smallW + x;
          if (rawSkin[start] == 0 || visited[start] != 0) continue;

          final component = <int>[];
          var touchesBorder = false;
          final queue = Queue<int>()..add(start);
          visited[start] = 1;

          while (queue.isNotEmpty) {
            final curr = queue.removeFirst();
            component.add(curr);
            final cx = curr % smallW;
            final cy = curr ~/ smallW;
            if (cx == 0 ||
                cx == smallW - 1 ||
                cy == 0 ||
                cy == smallH - 1) {
              touchesBorder = true;
            }
            if (cx > 0) {
              final n = curr - 1;
              if (rawSkin[n] != 0 && visited[n] == 0) {
                visited[n] = 1;
                queue.add(n);
              }
            }
            if (cx + 1 < smallW) {
              final n = curr + 1;
              if (rawSkin[n] != 0 && visited[n] == 0) {
                visited[n] = 1;
                queue.add(n);
              }
            }
            if (cy > 0) {
              final n = curr - smallW;
              if (rawSkin[n] != 0 && visited[n] == 0) {
                visited[n] = 1;
                queue.add(n);
              }
            }
            if (cy + 1 < smallH) {
              final n = curr + smallW;
              if (rawSkin[n] != 0 && visited[n] == 0) {
                visited[n] = 1;
                queue.add(n);
              }
            }
          }

          if (touchesBorder &&
              component.length >= minArea &&
              component.length <= maxArea) {
            for (final idx in component) {
              keepMask[idx] = 1;
            }
            removedRegions++;
          }
        }
      }

      if (removedRegions == 0) {
        return FingerRemovalResult(input.clone(), 0);
      }

      // Dilate generously to swallow the faint contact shadow halo around
      // removed fingertips, then softly feather [0..1] on the downscaled grid
      // so the paper fill blends smoothly into the surrounding margin.
      final dilated = _dilateMask(keepMask, smallW, smallH, radius: 6);
      final softMask = _boxBlurMask(dilated, smallW, smallH, radius: 5);

      // Compute the tight bounding box of non-zero mask pixels so we only
      // touch that tiny patch at full resolution instead of all ~9MP.
      var minSx = smallW, maxSx = 0, minSy = smallH, maxSy = 0;
      for (var sy = 0; sy < smallH; sy++) {
        final row = sy * smallW;
        for (var sx = 0; sx < smallW; sx++) {
          if (softMask[row + sx] > 0.01) {
            if (sx < minSx) minSx = sx;
            if (sx > maxSx) maxSx = sx;
            if (sy < minSy) minSy = sy;
            if (sy > maxSy) maxSy = sy;
          }
        }
      }
      if (minSx > maxSx || minSy > maxSy) {
        return FingerRemovalResult(input.clone(), 0);
      }

      // Estimate natural paper color from the brightest unmasked margin pixels.
      final paper = _estimatePaperBgr(
        bgrSmallData,
        dilated,
        smallW,
        smallH,
      );

      final xScale = (smallW - 1) / max(1, fullW - 1);
      final yScale = (smallH - 1) / max(1, fullH - 1);
      final startX = max(0, (minSx / max(1e-6, xScale)).floor() - 2);
      final endX = min(fullW - 1, (maxSx / max(1e-6, xScale)).ceil() + 2);
      final startY = max(0, (minSy / max(1e-6, yScale)).floor() - 2);
      final endY = min(fullH - 1, (maxSy / max(1e-6, yScale)).ceil() + 2);

      // Apply feathered paper fill only inside the tight finger bounding box.
      final srcData = input.data;
      final outData = Uint8List.fromList(srcData);
      for (var y = startY; y <= endY; y++) {
        final sy = (y * yScale).clamp(0.0, (smallH - 1).toDouble());
        final y0 = sy.floor();
        final y1 = min(smallH - 1, y0 + 1);
        final fy = sy - y0;

        for (var x = startX; x <= endX; x++) {
          final sx = (x * xScale).clamp(0.0, (smallW - 1).toDouble());
          final x0 = sx.floor();
          final x1 = min(smallW - 1, x0 + 1);
          final fx = sx - x0;

          final m00 = softMask[y0 * smallW + x0];
          final m10 = softMask[y0 * smallW + x1];
          final m01 = softMask[y1 * smallW + x0];
          final m11 = softMask[y1 * smallW + x1];
          final alpha = (m00 * (1 - fx) + m10 * fx) * (1 - fy) +
              (m01 * (1 - fx) + m11 * fx) * fy;
          if (alpha <= 0.01) continue;

          final p = (y * fullW + x) * 3;
          final inv = 1.0 - alpha;
          outData[p] = (srcData[p] * inv + paper[0] * alpha)
              .round()
              .clamp(0, 255);
          outData[p + 1] = (srcData[p + 1] * inv + paper[1] * alpha)
              .round()
              .clamp(0, 255);
          outData[p + 2] = (srcData[p + 2] * inv + paper[2] * alpha)
              .round()
              .clamp(0, 255);
        }
      }

      return FingerRemovalResult(
        _matFromBgrBytes(outData, fullW, fullH),
        removedRegions,
      );
    } finally {
      smallBgr.dispose();
      smallYcc.dispose();
    }
  }

  static Uint8List _dilateMask(
    Uint8List mask,
    int w,
    int h, {
    required int radius,
  }) {
    final out = Uint8List(w * h);
    for (var y = 0; y < h; y++) {
      final yMin = max(0, y - radius);
      final yMax = min(h - 1, y + radius);
      for (var x = 0; x < w; x++) {
        if (mask[y * w + x] == 0) continue;
        final xMin = max(0, x - radius);
        final xMax = min(w - 1, x + radius);
        for (var ny = yMin; ny <= yMax; ny++) {
          final row = ny * w;
          for (var nx = xMin; nx <= xMax; nx++) {
            out[row + nx] = 1;
          }
        }
      }
    }
    return out;
  }

  static Float32List _boxBlurMask(
    Uint8List mask,
    int w,
    int h, {
    required int radius,
  }) {
    final out = Float32List(w * h);
    final temp = Float32List(w * h);
    final norm = (radius * 2 + 1).toDouble();

    // Horizontal pass.
    for (var y = 0; y < h; y++) {
      final row = y * w;
      for (var x = 0; x < w; x++) {
        var sum = 0.0;
        for (var k = -radius; k <= radius; k++) {
          final nx = (x + k).clamp(0, w - 1);
          sum += mask[row + nx];
        }
        temp[row + x] = sum / norm;
      }
    }

    // Vertical pass.
    for (var y = 0; y < h; y++) {
      final row = y * w;
      for (var x = 0; x < w; x++) {
        var sum = 0.0;
        for (var k = -radius; k <= radius; k++) {
          final ny = (y + k).clamp(0, h - 1);
          sum += temp[ny * w + x];
        }
        out[row + x] = (sum / norm).clamp(0.0, 1.0);
      }
    }
    return out;
  }

  static List<double> _estimatePaperBgr(
    Uint8List bgr,
    Uint8List mask,
    int w,
    int h,
  ) {
    final samples = <({int luma, int b, int g, int r})>[];
    final step = max(1, (w * h ~/ 4000));
    for (var i = 0; i < w * h; i += step) {
      if (mask[i] != 0) continue;
      final p = i * 3;
      final b = bgr[p];
      final g = bgr[p + 1];
      final r = bgr[p + 2];
      final luma = (b * 114 + g * 587 + r * 299) ~/ 1000;
      samples.add((luma: luma, b: b, g: g, r: r));
    }
    if (samples.isEmpty) return const [245.0, 245.0, 245.0];

    samples.sort((a, b) => b.luma.compareTo(a.luma));
    final keep = max(1, (samples.length * 0.35).round());
    var sumB = 0.0, sumG = 0.0, sumR = 0.0;
    for (var i = 0; i < keep; i++) {
      sumB += samples[i].b;
      sumG += samples[i].g;
      sumR += samples[i].r;
    }
    return [sumB / keep, sumG / keep, sumR / keep];
  }

  /// Wraps raw tightly-packed BGR bytes into a 24-bit uncompressed BMP and
  /// decodes via cv.imdecode (already proven across the codebase) to avoid
  /// dartcv4 Mat.fromList constructor signature drift.
  static cv.Mat _matFromBgrBytes(Uint8List bgr, int width, int height) {
    final rowStride = width * 3;
    final paddedRowStride = (rowStride + 3) & ~3;
    final pixelDataSize = paddedRowStride * height;
    const headerSize = 54;
    final fileSize = headerSize + pixelDataSize;
    final bmp = Uint8List(fileSize);
    final bd = ByteData.sublistView(bmp);

    // BITMAPFILEHEADER (14 bytes)
    bmp[0] = 0x42; // 'B'
    bmp[1] = 0x4D; // 'M'
    bd.setUint32(2, fileSize, Endian.little);
    bd.setUint32(10, headerSize, Endian.little);

    // BITMAPINFOHEADER (40 bytes)
    bd.setUint32(14, 40, Endian.little);
    bd.setInt32(18, width, Endian.little);
    // Negative height = top-down row order matching OpenCV Mat.
    bd.setInt32(22, -height, Endian.little);
    bd.setUint16(26, 1, Endian.little); // planes
    bd.setUint16(28, 24, Endian.little); // bits per pixel
    bd.setUint32(34, pixelDataSize, Endian.little);

    for (var y = 0; y < height; y++) {
      final srcStart = y * rowStride;
      final dstStart = headerSize + y * paddedRowStride;
      bmp.setRange(dstStart, dstStart + rowStride, bgr, srcStart);
    }
    return cv.imdecode(bmp, cv.IMREAD_COLOR);
  }
}
