// Document-boundary detection.
//
// Pipeline (see design doc §3):
//   downscale -> grayscale -> gaussian blur -> canny -> dilate ->
//   findContours -> approxPolyDP -> score candidates -> best 4-point quad
//
// Scoring change (accuracy fine-tuning pass): originally the largest
// area-qualifying 4-point contour won outright. On a cluttered/patterned
// background, a big non-rectangular blob can out-area the actual book/
// document. Candidates are now scored on BOTH area fraction AND how close
// their corner angles are to 90° ("rectangularity"), so a smaller but
// genuinely rectangular candidate can beat a larger but skewed one. Canny
// is also now tried at two threshold pairs (not just one fixed pair) and
// candidates from both passes are pooled, since a single fixed threshold
// doesn't hold up across different lighting/contrast conditions.
//
// NOTE: opencv_dart's exact API surface shifts a bit between versions —
// every call below is one that's already been confirmed working (see
// warp.dart's history); the new logic here is calling those same proven
// functions twice (once per threshold pair) plus pure-Dart scoring math,
// so this shouldn't reopen prior API-drift issues.

import 'dart:math';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

class DetectedQuad {
  /// Corners in image-pixel coordinates, ordered
  /// [topLeft, topRight, bottomRight, bottomLeft].
  final List<Point<double>> corners;

  /// Fraction of the (downscaled) frame area the quad covers — useful for
  /// confidence display / gating auto-capture.
  final double areaFraction;

  DetectedQuad(this.corners, this.areaFraction);
}

class _Candidate {
  final List<Point<double>> corners;
  final double areaFraction;
  final double score;
  _Candidate(this.corners, this.areaFraction, this.score);
}

class EdgeDetector {
  /// Width we downscale to before running multi-cue edge detection —
  /// full res is only used once we actually warp.
  static const int detectionWidth = 640;

  /// Minimum contour area, as a fraction of frame area, to be considered
  /// a candidate document boundary.
  static const double minAreaFraction = 0.20;

  /// Ignore quads covering essentially the entire image (frame border).
  static const double maxAreaFraction = 0.97;

  /// (low, high) Canny threshold pairs for luminance edge detection.
  static const _cannyThresholdPairs = [(50, 150), (30, 100)];

  /// (low, high) Canny threshold pairs for LAB chroma (a/b) channels,
  /// which separate white/cream paper from tinted desks even when
  /// grayscale brightness matches.
  static const _chromaThresholdPairs = [(25, 80), (15, 55)];

  /// Runs detection on a full-resolution image (bytes) and returns the
  /// best-SCORING 4-point quad, scaled back to full-resolution
  /// coordinates, or null if nothing qualified at all. [minAreaFraction]
  /// can be lowered for Book Mode, where a book on a desk may reasonably
  /// occupy less of the frame than a single document held/placed close-up.
  static DetectedQuad? detect(Uint8List imageBytes, {double? minAreaFraction}) {
    final full = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    try {
      return _detectOnMat(
        full,
        minAreaFraction ?? EdgeDetector.minAreaFraction,
      );
    } finally {
      full.dispose();
    }
  }

  static DetectedQuad? _detectOnMat(cv.Mat full, double minAreaFraction) {
    final scale = detectionWidth / full.cols;
    final small = cv.resize(
      full,
      (detectionWidth, (full.rows * scale).round()),
      interpolation: cv.INTER_AREA,
    );

    cv.Mat gray = cv.Mat.empty();
    cv.Mat claheGray = cv.Mat.empty();
    cv.Mat blurred = cv.Mat.empty();
    cv.Mat lab = cv.Mat.empty();
    cv.VecMat? labChannels;
    _Candidate? best;

    try {
      final frameArea = (small.cols * small.rows).toDouble();
      final kernel = cv.getStructuringElement(cv.MORPH_RECT, (3, 3));
      final closeKernel = cv.getStructuringElement(cv.MORPH_RECT, (7, 7));

      try {
        // Cue 1: Luminance with CLAHE boost for subtle brightness edges.
        gray = cv.cvtColor(small, cv.COLOR_BGR2GRAY);
        final clahe = cv.CLAHE(2.0, (8, 8));
        claheGray = clahe.apply(gray);
        blurred = cv.gaussianBlur(claheGray, (5, 5), 0);

        for (final pair in _cannyThresholdPairs) {
          best = _scoreCannyPass(
            blurred,
            pair.$1.toDouble(),
            pair.$2.toDouble(),
            kernel,
            frameArea,
            minAreaFraction,
            scale,
            best,
          );
        }

        // Cue 2: LAB chroma (a & b) channels — separates neutral paper from
        // pink, wood, or grey-tinted desks when brightness contrast is weak.
        lab = cv.cvtColor(small, cv.COLOR_BGR2Lab);
        labChannels = cv.split(lab);
        for (final chIndex in const [1, 2]) {
          cv.Mat chBlur = cv.Mat.empty();
          try {
            chBlur = cv.gaussianBlur(labChannels[chIndex], (5, 5), 0);
            for (final pair in _chromaThresholdPairs) {
              best = _scoreCannyPass(
                chBlur,
                pair.$1.toDouble(),
                pair.$2.toDouble(),
                kernel,
                frameArea,
                minAreaFraction,
                scale,
                best,
              );
            }
          } finally {
            chBlur.dispose();
          }
        }

        // Cue 3: Otsu binary fallback with morphological close for very
        // low-contrast pages where Canny breaks the contour.
        cv.Mat rawBlur = cv.Mat.empty();
        cv.Mat otsu = cv.Mat.empty();
        cv.Mat closed = cv.Mat.empty();
        try {
          rawBlur = cv.gaussianBlur(gray, (5, 5), 0);
          final (_, thresh) = cv.threshold(
            rawBlur,
            0,
            255,
            cv.THRESH_BINARY + cv.THRESH_OTSU,
          );
          otsu = thresh;
          closed = cv.morphologyEx(otsu, cv.MORPH_CLOSE, closeKernel);
          best = _scoreContoursFromBinary(
            closed,
            frameArea,
            minAreaFraction,
            scale,
            best,
          );
        } finally {
          rawBlur.dispose();
          otsu.dispose();
          closed.dispose();
        }
      } finally {
        kernel.dispose();
        closeKernel.dispose();
      }
    } finally {
      small.dispose();
      gray.dispose();
      claheGray.dispose();
      blurred.dispose();
      lab.dispose();
      labChannels?.dispose();
    }

    if (best == null) return null;
    return DetectedQuad(best.corners, best.areaFraction);
  }

  static _Candidate? _scoreCannyPass(
    cv.Mat input,
    double low,
    double high,
    cv.Mat kernel,
    double frameArea,
    double minAreaFraction,
    double scale,
    _Candidate? currentBest,
  ) {
    cv.Mat edges = cv.Mat.empty();
    cv.Mat dilated = cv.Mat.empty();
    try {
      edges = cv.canny(input, low, high);
      dilated = cv.dilate(edges, kernel);
      return _scoreContoursFromBinary(
        dilated,
        frameArea,
        minAreaFraction,
        scale,
        currentBest,
      );
    } finally {
      edges.dispose();
      dilated.dispose();
    }
  }

  static _Candidate? _scoreContoursFromBinary(
    cv.Mat binary,
    double frameArea,
    double minAreaFraction,
    double scale,
    _Candidate? currentBest,
  ) {
    var best = currentBest;
    final contours = cv.findContours(
      binary,
      cv.RETR_LIST,
      cv.CHAIN_APPROX_SIMPLE,
    );

    final contourList = contours.$1.toList()
      ..sort((a, b) => cv.contourArea(b).compareTo(cv.contourArea(a)));

    for (final c in contourList.take(10)) {
      final area = cv.contourArea(c);
      final areaFrac = area / frameArea;
      if (areaFrac < minAreaFraction || areaFrac > maxAreaFraction) continue;

      final peri = cv.arcLength(c, true);
      final ordered = _extractBestQuad(c, peri, scale);
      if (ordered == null) continue;

      final rectScore = _rectangularityScore(ordered);
      // Skip degenerate/collapsed quads.
      if (rectScore < 0.25) continue;

      // Penalize quads whose corners sit right on the raw frame boundary
      // (often a clipped adjacent page or table border) so a fully visible
      // page inside the frame wins cleanly.
      final fullW = binary.cols / scale;
      final fullH = binary.rows / scale;
      final marginX = fullW * 0.015;
      final marginY = fullH * 0.015;
      var borderCount = 0;
      for (final p in ordered) {
        if (p.x <= marginX ||
            p.x >= fullW - marginX ||
            p.y <= marginY ||
            p.y >= fullH - marginY) {
          borderCount++;
        }
      }
      final borderPenalty = borderCount * 0.07;

      final combined = (areaFrac * 0.35 + rectScore * 0.65) - borderPenalty;
      if (best == null || combined > best.score) {
        best = _Candidate(ordered, areaFrac, combined);
      }
    }
    return best;
  }

  /// Tries multiple `approxPolyDP` epsilons on the contour, then falls back
  /// to its convex hull so rounded book corners, dipped spines, or thumb
  /// notches still resolve cleanly to 4 ordered distinct corners.
  static List<Point<double>>? _extractBestQuad(
    cv.VecPoint contour,
    double peri,
    double scale,
  ) {
    for (final eps in const [0.02, 0.03, 0.04]) {
      final approx = cv.approxPolyDP(contour, eps * peri, true);
      final pts = approx.toList();
      if (pts.length == 4) {
        final ordered = _orderCorners(
          pts.map((p) => Point<double>(p.x / scale, p.y / scale)).toList(),
        );
        if (_hasDistinctCorners(ordered) && _isConvex(ordered)) {
          return ordered;
        }
      }
    }

    // Fallback: bridge slight spine dips or thumb notches using a pure-Dart
    // Andrew's monotone chain convex hull (zero native API-drift risk).
    final rawPts = contour
        .toList()
        .map((p) => Point<double>(p.x.toDouble(), p.y.toDouble()))
        .toList();
    final hull = _convexHull(rawPts);
    if (hull.length >= 4) {
      final hullVec = cv.VecPoint.fromList([
        for (final p in hull) cv.Point(p.x.round(), p.y.round()),
      ]);
      final hullPeri = cv.arcLength(hullVec, true);
      for (final eps in const [0.02, 0.03, 0.04, 0.05]) {
        final approx = cv.approxPolyDP(hullVec, eps * hullPeri, true);
        final pts = approx.toList();
        if (pts.length == 4) {
          final ordered = _orderCorners(
            pts.map((p) => Point<double>(p.x / scale, p.y / scale)).toList(),
          );
          if (_hasDistinctCorners(ordered) && _isConvex(ordered)) {
            return ordered;
          }
        }
      }
    }
    return null;
  }

  /// Pure-Dart convex hull (Andrew's monotone chain) in CCW order.
  static List<Point<double>> _convexHull(List<Point<double>> points) {
    if (points.length <= 3) return points;
    final pts = [...points]..sort((a, b) {
      final cx = a.x.compareTo(b.x);
      return cx != 0 ? cx : a.y.compareTo(b.y);
    });
    double cross(Point<double> o, Point<double> a, Point<double> b) =>
        (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);

    final lower = <Point<double>>[];
    for (final p in pts) {
      while (lower.length >= 2 &&
          cross(lower[lower.length - 2], lower.last, p) <= 0) {
        lower.removeLast();
      }
      lower.add(p);
    }
    final upper = <Point<double>>[];
    for (final p in pts.reversed) {
      while (upper.length >= 2 &&
          cross(upper[upper.length - 2], upper.last, p) <= 0) {
        upper.removeLast();
      }
      upper.add(p);
    }
    lower.removeLast();
    upper.removeLast();
    return [...lower, ...upper];
  }

  static bool _hasDistinctCorners(List<Point<double>> q) {
    if (q.length != 4) return false;
    for (var i = 0; i < 4; i++) {
      for (var j = i + 1; j < 4; j++) {
        if ((q[i].x - q[j].x).abs() < 1.0 && (q[i].y - q[j].y).abs() < 1.0) {
          return false;
        }
      }
    }
    return true;
  }

  /// Pure-Dart convexity test: all 4 consecutive edge cross-products must
  /// share the same sign. Rejects bowtie and concave contours.
  static bool _isConvex(List<Point<double>> q) {
    if (q.length != 4) return false;
    double? firstSign;
    for (var i = 0; i < 4; i++) {
      final a = q[i];
      final b = q[(i + 1) % 4];
      final c = q[(i + 2) % 4];
      final cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x);
      if (cross.abs() < 1e-6) continue;
      if (firstSign == null) {
        firstSign = cross;
      } else if ((cross > 0) != (firstSign > 0)) {
        return false;
      }
    }
    return firstSign != null;
  }

  /// 1.0 for a perfect rectangle (all corner angles == 90°), tapering to
  /// 0.0 as the average angle deviation reaches 45°. Cheap, pure-Dart,
  /// no opencv calls — this is what lets a smaller genuine quad beat a
  /// larger but irregular one.
  static double _rectangularityScore(List<Point<double>> quad) {
    var totalDeviation = 0.0;
    for (var i = 0; i < 4; i++) {
      final prev = quad[(i + 3) % 4];
      final curr = quad[i];
      final next = quad[(i + 1) % 4];
      final v1x = prev.x - curr.x, v1y = prev.y - curr.y;
      final v2x = next.x - curr.x, v2y = next.y - curr.y;
      final mag1 = sqrt(v1x * v1x + v1y * v1y);
      final mag2 = sqrt(v2x * v2x + v2y * v2y);
      if (mag1 < 1e-6 || mag2 < 1e-6) {
        totalDeviation += 90;
        continue;
      }
      final cosAngle = ((v1x * v2x + v1y * v2y) / (mag1 * mag2)).clamp(
        -1.0,
        1.0,
      );
      final angleDeg = acos(cosAngle) * 180 / pi;
      totalDeviation += (angleDeg - 90).abs();
    }
    final avgDeviation = totalDeviation / 4;
    return (1 - (avgDeviation / 45)).clamp(0.0, 1.0);
  }

  /// Standard sum/difference trick:
  ///  - top-left has the smallest (x + y)
  ///  - bottom-right has the largest (x + y)
  ///  - top-right has the smallest (y - x)
  ///  - bottom-left has the largest (y - x)
  static List<Point<double>> _orderCorners(List<Point<double>> pts) {
    final sums = pts.map((p) => p.x + p.y).toList();
    final diffs = pts.map((p) => p.y - p.x).toList();

    final tl = pts[sums.indexOf(sums.reduce(min))];
    final br = pts[sums.indexOf(sums.reduce(max))];
    final tr = pts[diffs.indexOf(diffs.reduce(min))];
    final bl = pts[diffs.indexOf(diffs.reduce(max))];

    return [tl, tr, br, bl];
  }

  /// Default "no detection yet" quad — an inset rectangle covering ~85% of
  /// the frame, used to seed the manual-adjust screen when auto-detect
  /// fails (dark book covers, low-contrast pages, etc.).
  static List<Point<double>> fallbackQuad(double width, double height) {
    final mx = width * 0.075;
    final my = height * 0.075;
    return [
      Point(mx, my),
      Point(width - mx, my),
      Point(width - mx, height - my),
      Point(mx, height - my),
    ];
  }

  /// Euclidean corner displacement between two quads of the same order —
  /// used by the live auto-capture stability check (design doc §3).
  static double maxCornerDisplacement(
    List<Point<double>> a,
    List<Point<double>> b,
  ) {
    double maxD = 0;
    for (var i = 0; i < a.length && i < b.length; i++) {
      final d = (a[i] - b[i]).distanceTo(const Point(0, 0));
      if (d > maxD) maxD = d;
    }
    return maxD;
  }
}

extension on Point<double> {
}
