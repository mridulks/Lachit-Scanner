// Perspective correction + post-warp enhancement (design doc §3).
//
// Refactored (Book Mode addition, design doc §4) so the underlying
// "warp a quad to a flat rectangle" and "apply a color mode" primitives
// are reusable by BookProcessor, which needs to warp the whole spread
// once and then warp each half independently against an already-decoded
// Mat, rather than always going bytes-in/bytes-out.

import 'dart:math';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

import 'finger_remover.dart';
import 'page_dewarp.dart';
import '../../models/page.dart';

class WarpResult {
  final Uint8List jpegBytes;
  final int width;
  final int height;
  WarpResult(this.jpegBytes, this.width, this.height);
}

class ImageWarper {
  /// Warps [imageBytes] using the 4 [corners] (in the SAME pixel space as
  /// the image, ordered TL, TR, BR, BL) into a flat rectangle, optionally
  /// removing border fingers and flattening curved text lines, then applies
  /// the requested [colorMode]. This is the Document & single-page Book
  /// Mode entry point.
  static WarpResult warpAndEnhance({
    required Uint8List imageBytes,
    required List<Point<double>> corners,
    required ColorMode colorMode,
    bool removeFingers = false,
    bool dewarp = false,
  }) {
    final src = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    cv.Mat warped = cv.Mat.empty();
    cv.Mat cleaned = cv.Mat.empty();
    cv.Mat dewarped = cv.Mat.empty();
    cv.Mat enhanced = cv.Mat.empty();
    try {
      warped = warpMatToQuadFlat(src, corners);
      cleaned = removeFingers ? FingerRemover.remove(warped).image : warped.clone();
      dewarped = dewarp ? PageDewarper.dewarp(cleaned).image : cleaned.clone();
      enhanced = applyColorMode(dewarped, colorMode);
      return encodeJpeg(enhanced);
    } finally {
      src.dispose();
      warped.dispose();
      cleaned.dispose();
      dewarped.dispose();
      enhanced.dispose();
    }
  }

  /// Warps [imageBytes] using [corners] into a flat rectangle and returns
  /// the raw perspective-corrected COLOR image (no enhancement applied).
  /// This is Book Mode's stage 1 (design doc §4 step 1): flatten the
  /// whole spread first, so gutter detection runs on an already-rectified
  /// image, and so each half can be independently re-warped in stage 3.
  ///
  /// Encoded as PNG (lossless), not JPEG, despite the field being named
  /// `jpegBytes` — this is an INTERMEDIATE result that Book Mode decodes
  /// and re-encodes AGAIN after the per-half re-warp (see
  /// BookProcessor), and stacking two lossy JPEG round-trips was a real
  /// source of extra pixelation/noise in Book Mode output vs. Document
  /// Mode's single round-trip. Both opencv's imdecode() and the `image`
  /// package's decodeImage() sniff format from the bytes themselves, not
  /// a filename, so nothing downstream needs to know or care.
  static WarpResult warpOnly({
    required Uint8List imageBytes,
    required List<Point<double>> corners,
  }) {
    final src = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    cv.Mat warped = cv.Mat.empty();
    try {
      warped = warpMatToQuadFlat(src, corners);
      return encodePng(warped);
    } finally {
      src.dispose();
      warped.dispose();
    }
  }

  /// Rotates an intermediate Book Mode spread into its canonical landscape
  /// orientation. PNG is retained because another warp follows this stage.
  static WarpResult rotateCounterClockwise(WarpResult input) {
    final source = cv.imdecode(input.jpegBytes, cv.IMREAD_COLOR);
    cv.Mat rotated = cv.Mat.empty();
    try {
      rotated = cv.rotate(source, cv.ROTATE_90_COUNTERCLOCKWISE);
      return encodePng(rotated);
    } finally {
      source.dispose();
      rotated.dispose();
    }
  }

  /// Flips a canonical book spread while keeping the gutter vertical. This
  /// recovers from a phone held the opposite way round during capture.
  static WarpResult rotate180(WarpResult input) {
    final source = cv.imdecode(input.jpegBytes, cv.IMREAD_COLOR);
    cv.Mat rotated = cv.Mat.empty();
    try {
      rotated = cv.rotate(source, cv.ROTATE_180);
      return encodePng(rotated);
    } finally {
      source.dispose();
      rotated.dispose();
    }
  }

  /// Core primitive: warps the quad [corners] within already-decoded [src]
  /// to a flat rectangle sized from the corners' own side lengths. Caller
  /// owns and must dispose the returned Mat (and [src]).
  static cv.Mat warpMatToQuadFlat(cv.Mat src, List<Point<double>> corners) {
    final tl = corners[0], tr = corners[1], br = corners[2], bl = corners[3];
    final (outW, outH) = outputSizeForQuad(corners);

    final srcPts = cv.VecPoint2f.fromList([
      cv.Point2f(tl.x, tl.y),
      cv.Point2f(tr.x, tr.y),
      cv.Point2f(br.x, br.y),
      cv.Point2f(bl.x, bl.y),
    ]);
    final dstPts = cv.VecPoint2f.fromList([
      cv.Point2f(0, 0),
      cv.Point2f(outW.toDouble(), 0),
      cv.Point2f(outW.toDouble(), outH.toDouble()),
      cv.Point2f(0, outH.toDouble()),
    ]);

    // dartcv4 splits getPerspectiveTransform into an int-point overload
    // (getPerspectiveTransform, takes VecPoint) and a float-point one
    // (getPerspectiveTransform2f, takes VecPoint2f) — we need the 2f
    // version since corners are sub-pixel Point2f.
    final m = cv.getPerspectiveTransform2f(srcPts, dstPts);
    try {
      // INTER_CUBIC keeps small printed text much sharper than the default
      // bilinear INTER_LINEAR; BORDER_REPLICATE avoids dark edge bleed.
      return cv.warpPerspective(
        src,
        m,
        (outW, outH),
        flags: cv.INTER_CUBIC,
        borderMode: cv.BORDER_REPLICATE,
      );
    } finally {
      m.dispose();
    }
  }

  /// Output rectangle size for warping [corners] (TL,TR,BR,BL) flat — the
  /// max of the two width/height estimates, so we don't upsample past the
  /// source resolution unnecessarily.
  static (int, int) outputSizeForQuad(List<Point<double>> corners) {
    final tl = corners[0], tr = corners[1], br = corners[2], bl = corners[3];
    final widthTop = _dist(tl, tr);
    final widthBottom = _dist(bl, br);
    final heightLeft = _dist(tl, bl);
    final heightRight = _dist(tr, br);
    final outW = max(widthTop, widthBottom).round();
    final outH = max(heightLeft, heightRight).round();
    return (outW, outH);
  }

  /// Encodes [mat] to JPEG and wraps it with its dimensions. Does NOT
  /// dispose [mat] — caller still owns it.
  static WarpResult encodeJpeg(cv.Mat mat, {int quality = 95}) {
    final (success, encoded) = cv.imencode(
      '.jpg',
      mat,
      params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, quality]),
    );
    if (!success) {
      throw StateError('JPEG encode failed after warp.');
    }
    return WarpResult(Uint8List.fromList(encoded), mat.cols, mat.rows);
  }

  /// Encodes [mat] to PNG (lossless) and wraps it with its dimensions.
  /// Used for intermediate Book Mode results that get decoded again
  /// downstream — see warpOnly()'s doc comment. Does NOT dispose [mat].
  static WarpResult encodePng(cv.Mat mat) {
    final (success, encoded) = cv.imencode('.png', mat);
    if (!success) {
      throw StateError('PNG encode failed after warp.');
    }
    return WarpResult(Uint8List.fromList(encoded), mat.cols, mat.rows);
  }

  static double _dist(Point<double> a, Point<double> b) =>
      sqrt(pow(a.x - b.x, 2) + pow(a.y - b.y, 2));

  /// Flattens uneven lighting and spine/hand shadows using background
  /// illumination division on a single-channel luminance [channel].
  ///
  /// Runs the morphological dilation + Gaussian blur on a downscaled copy
  /// so it stays fast on full-resolution phone camera captures while still
  /// producing a smooth illumination estimate.
  static cv.Mat _flattenIlluminationChannel(
    cv.Mat channel, {
    required double strength,
  }) {
    final s = strength.clamp(0.0, 1.0);
    if (s <= 0.0) return channel.clone();

    const int analysisMaxDim = 320;
    final longest = max(channel.cols, channel.rows);
    final scale = longest > analysisMaxDim ? analysisMaxDim / longest : 1.0;
    final smallW = max(16, (channel.cols * scale).round());
    final smallH = max(16, (channel.rows * scale).round());

    cv.Mat small = cv.Mat.empty();
    cv.Mat kernel = cv.Mat.empty();
    cv.Mat dilated = cv.Mat.empty();
    cv.Mat bgSmall = cv.Mat.empty();
    cv.Mat bgFull = cv.Mat.empty();
    cv.Mat normalized = cv.Mat.empty();
    try {
      small = scale < 1.0
          ? cv.resize(channel, (smallW, smallH), interpolation: cv.INTER_AREA)
          : channel.clone();
      // Remove dark ink strokes so only paper tone + shadows remain.
      kernel = cv.getStructuringElement(cv.MORPH_ELLIPSE, (19, 19));
      dilated = cv.dilate(small, kernel);
      bgSmall = cv.gaussianBlur(dilated, (31, 31), 0);
      bgFull = scale < 1.0
          ? cv.resize(
              bgSmall,
              (channel.cols, channel.rows),
              interpolation: cv.INTER_LINEAR,
            )
          : bgSmall.clone();

      normalized = cv.divide(channel, bgFull, scale: 255.0);
      if (s >= 0.99) {
        final out = normalized;
        normalized = cv.Mat.empty();
        return out;
      }
      return cv.addWeighted(channel, 1.0 - s, normalized, s, 0);
    } finally {
      small.dispose();
      kernel.dispose();
      dilated.dispose();
      bgSmall.dispose();
      bgFull.dispose();
      normalized.dispose();
    }
  }

  /// Removes uneven lighting and spine/hand shadows in CIE LAB space so
  /// paper whitens naturally without shifting ink, header, or diagram colors.
  static cv.Mat removeShadowsLab(cv.Mat input, {double strength = 0.72}) {
    if (strength <= 0.0) return input.clone();
    cv.Mat lab = cv.Mat.empty();
    cv.VecMat? channels;
    cv.Mat lFlat = cv.Mat.empty();
    cv.VecMat? mergedChannels;
    cv.Mat merged = cv.Mat.empty();
    try {
      lab = cv.cvtColor(input, cv.COLOR_BGR2Lab);
      channels = cv.split(lab);
      lFlat = _flattenIlluminationChannel(channels[0], strength: strength);
      mergedChannels = cv.VecMat.fromList([lFlat, channels[1], channels[2]]);
      merged = cv.merge(mergedChannels);
      return cv.cvtColor(merged, cv.COLOR_Lab2BGR);
    } finally {
      lab.dispose();
      channels?.dispose();
      lFlat.dispose();
      mergedChannels?.dispose();
      merged.dispose();
    }
  }

  /// Subtle unsharp mask tuned for crisp printed text without strong halos.
  static cv.Mat unsharpMask(
    cv.Mat input, {
    double amount = 0.35,
    double sigma = 1.0,
  }) {
    if (amount <= 0.0) return input.clone();
    cv.Mat blurred = cv.Mat.empty();
    try {
      blurred = cv.gaussianBlur(input, (0, 0), sigma);
      return cv.addWeighted(input, 1.0 + amount, blurred, -amount, 0);
    } finally {
      blurred.dispose();
    }
  }

  /// Applies the requested enhancement. Public (was private) so
  /// BookProcessor can apply it per-half after the second-stage warp.
  static cv.Mat applyColorMode(cv.Mat input, ColorMode mode) {
    switch (mode) {
      case ColorMode.color:
        // Natural "clean scan" enhancement: flatten shadows in LAB so colors
        // stay true, add light contrast polish, then sharpen fine text.
        cv.Mat flattened = cv.Mat.empty();
        cv.Mat polished = cv.Mat.empty();
        try {
          flattened = removeShadowsLab(input, strength: 0.72);
          polished = cv.convertScaleAbs(flattened, alpha: 1.06, beta: -6);
          return unsharpMask(polished, amount: 0.35, sigma: 1.0);
        } finally {
          flattened.dispose();
          polished.dispose();
        }

      case ColorMode.grayscale:
        cv.Mat gray = cv.Mat.empty();
        cv.Mat flattened = cv.Mat.empty();
        cv.Mat equalized = cv.Mat.empty();
        try {
          gray = cv.cvtColor(input, cv.COLOR_BGR2GRAY);
          flattened = _flattenIlluminationChannel(gray, strength: 0.85);
          // CLAHE's constructor takes positional args in dartcv4 1.1.8,
          // not named params: CLAHE([clipLimit = 40, tileGridSize = (8,8)])
          final clahe = cv.CLAHE(1.5, (8, 8));
          equalized = clahe.apply(flattened);
          return unsharpMask(equalized, amount: 0.30, sigma: 1.0);
        } finally {
          gray.dispose();
          flattened.dispose();
          equalized.dispose();
        }

      case ColorMode.bw:
        cv.Mat gray = cv.Mat.empty();
        cv.Mat flattened = cv.Mat.empty();
        cv.Mat denoised = cv.Mat.empty();
        try {
          gray = cv.cvtColor(input, cv.COLOR_BGR2GRAY);
          // Flatten illumination before adaptive thresholding so spine shadows
          // do not collapse into dark patches.
          flattened = _flattenIlluminationChannel(gray, strength: 0.90);
          denoised = cv.medianBlur(flattened, 3);
          return cv.adaptiveThreshold(
            denoised,
            255,
            cv.ADAPTIVE_THRESH_GAUSSIAN_C,
            cv.THRESH_BINARY,
            31, // block size tuned for high-res phone-camera DPI
            12, // C — clears faint paper texture while preserving thin strokes
          );
        } finally {
          gray.dispose();
          flattened.dispose();
          denoised.dispose();
        }
    }
  }

  /// Applies non-destructive editor controls to a page image.
  /// Works consistently across Color, Grayscale, and B&W modes so the
  /// shadow-removal slider has a visible effect in every mode.
  /// The returned Mat is owned by the caller.
  static cv.Mat adjustPage(
    cv.Mat input, {
    required ColorMode colorMode,
    double brightness = 0,
    double contrast = 1,
    double shadowRemoval = 0,
    double sharpness = 0,
  }) {
    cv.Mat working = input.clone();
    try {
      // 1. Apply mode conversion + illumination flattening first.
      if (colorMode == ColorMode.color) {
        if (shadowRemoval > 0) {
          final flat = removeShadowsLab(working, strength: shadowRemoval);
          working.dispose();
          working = flat;
        }
      } else if (colorMode == ColorMode.grayscale) {
        final gray = cv.cvtColor(working, cv.COLOR_BGR2GRAY);
        working.dispose();
        working = gray;
        if (shadowRemoval > 0) {
          final flat =
              _flattenIlluminationChannel(working, strength: shadowRemoval);
          working.dispose();
          working = flat;
        }
        final clahe = cv.CLAHE(1.4, (8, 8));
        final eq = clahe.apply(working);
        working.dispose();
        working = eq;
      } else {
        final gray = cv.cvtColor(working, cv.COLOR_BGR2GRAY);
        working.dispose();
        working = gray;
        final bwStrength = shadowRemoval > 0 ? shadowRemoval : 0.7;
        final flat =
            _flattenIlluminationChannel(working, strength: bwStrength);
        working.dispose();
        working = flat;
        final denoised = cv.medianBlur(working, 3);
        working.dispose();
        working = denoised;
        final bw = cv.adaptiveThreshold(
          working,
          255,
          cv.ADAPTIVE_THRESH_GAUSSIAN_C,
          cv.THRESH_BINARY,
          31,
          12,
        );
        working.dispose();
        working = bw;
      }

      // 2. Apply brightness/contrast adjustment.
      if (brightness != 0 || contrast != 1) {
        final bc = cv.convertScaleAbs(
          working,
          alpha: contrast,
          beta: brightness,
        );
        working.dispose();
        working = bc;
      }

      // 3. Apply crisp unsharp mask when requested.
      if (sharpness > 0) {
        final sharp = unsharpMask(
          working,
          amount: sharpness * 0.85,
          sigma: 1.0,
        );
        working.dispose();
        working = sharp;
      }

      return working;
    } catch (_) {
      working.dispose();
      rethrow;
    }
  }
}
