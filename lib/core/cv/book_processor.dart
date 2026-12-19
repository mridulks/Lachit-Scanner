// Book Mode processing pipeline (design doc §4, step 3 — split + re-warp).
//
// Step 2 (gutter marking) is handled entirely by the UI now
// (GutterAdjustScreen) — the user marks it directly on the already-
// flattened spread this module produces, so this file has no detection
// logic of its own to get wrong.
//
// Step 4 (curvature/mesh dewarping near the spine) is explicitly deferred
// per the design doc — out of scope for v1.

import 'dart:math';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

import '../../models/page.dart';
import 'book_geometry.dart';
import 'finger_remover.dart';
import 'page_dewarp.dart';
import 'warp.dart';

/// A straight line marking where to split the flattened spread —
/// [topX]/[bottomX] are x-coordinates at y=0 and y=[height] respectively,
/// in the FLATTENED spread's own coordinate space (not the raw photo's).
@Deprecated('Use GutterPath. Kept for source compatibility with V1 callers.')
class GutterLine {
  final double topX;
  final double bottomX;
  const GutterLine(this.topX, this.bottomX);
}

class BookSplitResult {
  final WarpResult left;
  final WarpResult right;
  BookSplitResult(this.left, this.right);
}

class BookProcessor {
  /// Stage 1 (design doc §4 step 1): flatten the whole open-spread quad
  /// the user adjusted on the corner-adjust screen. Raw color, no
  /// enhancement — enhancement happens per-half, after the split.
  static WarpResult flattenSpread({
    required Uint8List imageBytes,
    required List<Point<double>> outerCorners,
  }) {
    final spread = ImageWarper.warpOnly(
      imageBytes: imageBytes,
      corners: outerCorners,
    );
    // The gutter detector and the simple split fallback operate on a
    // left/right book layout. A phone can be held sideways, producing a
    // perfectly valid but portrait rectified spread with the spine running
    // horizontally. Canonicalise that case before either UI is shown.
    return spread.height > spread.width
        ? ImageWarper.rotateCounterClockwise(spread)
        : spread;
  }

  /// Stage 3 + 4 (design doc §4 step 3): split the already-flattened
  /// [spread] at [gutter], independently re-warp each half (this is what
  /// corrects any tilt the gutter line captured — a plain crop wouldn't),
  /// then apply optional finger removal, spine-curve dewarping, and
  /// [colorMode] enhancement.
  static BookSplitResult splitAndWarp({
    required WarpResult spread,
    required GutterLine gutter,
    required ColorMode colorMode,
    bool dewarp = false,
    bool removeFingers = true,
  }) =>
      splitAndWarpPath(
        spread: spread,
        gutter: GutterPath.fromLine(
          topX: gutter.topX,
          bottomX: gutter.bottomX,
          height: spread.height.toDouble(),
        ),
        colorMode: colorMode,
        dewarp: dewarp,
        removeFingers: removeFingers,
      );

  /// V3 entry point: splits at [gutter], optionally removes border fingers
  /// and flattens bowed text lines near the spine before applying [colorMode].
  ///
  /// [dewarp] defaults to false so multi-page book scanning stays fast; users
  /// can still trigger curve flattening on demand in ImageEnhancementScreen.
  static BookSplitResult splitAndWarpPath({
    required WarpResult spread,
    required GutterPath gutter,
    required ColorMode colorMode,
    bool dewarp = false,
    bool removeFingers = true,
  }) {
    final spreadMat = cv.imdecode(spread.jpegBytes, cv.IMREAD_COLOR);
    cv.Mat leftWarped = cv.Mat.empty();
    cv.Mat rightWarped = cv.Mat.empty();
    cv.Mat leftCleaned = cv.Mat.empty();
    cv.Mat rightCleaned = cv.Mat.empty();
    cv.Mat leftDewarped = cv.Mat.empty();
    cv.Mat rightDewarped = cv.Mat.empty();
    cv.Mat leftEnhanced = cv.Mat.empty();
    cv.Mat rightEnhanced = cv.Mat.empty();
    try {
      final w = spread.width.toDouble();
      final h = spread.height.toDouble();

      final leftQuad = [
        const Point(0.0, 0.0),
        Point(gutter.xAt(0), 0.0),
        Point(gutter.xAt(h), h),
        Point(0.0, h),
      ];
      final rightQuad = [
        Point(gutter.xAt(0), 0.0),
        Point(w, 0.0),
        Point(w, h),
        Point(gutter.xAt(h), h),
      ];

      leftWarped = ImageWarper.warpMatToQuadFlat(spreadMat, leftQuad);
      rightWarped = ImageWarper.warpMatToQuadFlat(spreadMat, rightQuad);

      if (removeFingers) {
        leftCleaned = FingerRemover.remove(leftWarped).image;
        rightCleaned = FingerRemover.remove(rightWarped).image;
      } else {
        leftCleaned = leftWarped.clone();
        rightCleaned = rightWarped.clone();
      }

      if (dewarp) {
        leftDewarped = PageDewarper.dewarp(leftCleaned).image;
        rightDewarped = PageDewarper.dewarp(rightCleaned).image;
      } else {
        leftDewarped = leftCleaned.clone();
        rightDewarped = rightCleaned.clone();
      }

      leftEnhanced = ImageWarper.applyColorMode(leftDewarped, colorMode);
      rightEnhanced = ImageWarper.applyColorMode(rightDewarped, colorMode);

      final leftResult = ImageWarper.encodeJpeg(leftEnhanced);
      final rightResult = ImageWarper.encodeJpeg(rightEnhanced);

      return BookSplitResult(leftResult, rightResult);
    } finally {
      spreadMat.dispose();
      leftWarped.dispose();
      rightWarped.dispose();
      leftCleaned.dispose();
      rightCleaned.dispose();
      leftDewarped.dispose();
      rightDewarped.dispose();
      leftEnhanced.dispose();
      rightEnhanced.dispose();
    }
  }

  /// Fast single-pass entry point for direct two-page splitting from the
  /// CornerAdjustScreen. Keeps the flattened spread in memory as a `cv.Mat`
  /// instead of doing 1–2 slow lossless PNG encode/decode round-trips.
  static BookSplitResult flattenAndSplitDirect({
    required Uint8List imageBytes,
    required List<Point<double>> outerCorners,
    required List<Point<double>> gutterImagePoints,
    required ColorMode colorMode,
    bool dewarp = false,
    bool removeFingers = true,
  }) {
    final src = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    cv.Mat warped = cv.Mat.empty();
    cv.Mat spreadMat = cv.Mat.empty();
    cv.Mat leftWarped = cv.Mat.empty();
    cv.Mat rightWarped = cv.Mat.empty();
    cv.Mat leftWorking = cv.Mat.empty();
    cv.Mat rightWorking = cv.Mat.empty();
    cv.Mat leftEnhanced = cv.Mat.empty();
    cv.Mat rightEnhanced = cv.Mat.empty();
    try {
      warped = ImageWarper.warpMatToQuadFlat(src, outerCorners);
      final rotated = warped.rows > warped.cols;
      if (rotated) {
        spreadMat = cv.rotate(warped, cv.ROTATE_90_COUNTERCLOCKWISE);
      } else {
        spreadMat = warped;
        warped = cv.Mat.empty();
      }

      final w = spreadMat.cols.toDouble();
      final h = spreadMat.rows.toDouble();
      final gutter = GutterPath.fromImagePoints(
        imagePoints: gutterImagePoints,
        corners: outerCorners,
        width: w,
        height: h,
        rotated: rotated,
      );

      final leftQuad = [
        const Point(0.0, 0.0),
        Point(gutter.xAt(0), 0.0),
        Point(gutter.xAt(h), h),
        Point(0.0, h),
      ];
      final rightQuad = [
        Point(gutter.xAt(0), 0.0),
        Point(w, 0.0),
        Point(w, h),
        Point(gutter.xAt(h), h),
      ];

      leftWarped = ImageWarper.warpMatToQuadFlat(spreadMat, leftQuad);
      rightWarped = ImageWarper.warpMatToQuadFlat(spreadMat, rightQuad);

      if (removeFingers) {
        leftWorking = FingerRemover.remove(leftWarped).image;
        rightWorking = FingerRemover.remove(rightWarped).image;
      } else {
        leftWorking = leftWarped;
        rightWorking = rightWarped;
        leftWarped = cv.Mat.empty();
        rightWarped = cv.Mat.empty();
      }

      if (dewarp) {
        final ld = PageDewarper.dewarp(leftWorking).image;
        leftWorking.dispose();
        leftWorking = ld;
        final rd = PageDewarper.dewarp(rightWorking).image;
        rightWorking.dispose();
        rightWorking = rd;
      }

      leftEnhanced = ImageWarper.applyColorMode(leftWorking, colorMode);
      rightEnhanced = ImageWarper.applyColorMode(rightWorking, colorMode);

      return BookSplitResult(
        ImageWarper.encodeJpeg(leftEnhanced),
        ImageWarper.encodeJpeg(rightEnhanced),
      );
    } finally {
      src.dispose();
      warped.dispose();
      spreadMat.dispose();
      leftWarped.dispose();
      rightWarped.dispose();
      leftWorking.dispose();
      rightWorking.dispose();
      leftEnhanced.dispose();
      rightEnhanced.dispose();
    }
  }
}
