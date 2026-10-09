import 'dart:math';

/// Geometry for an approximately rectified open book spread.
///
/// This deliberately separates the book representation from document quads:
/// a book has an outer boundary and a potentially curved centre gutter.
class BookGeometry {
  final List<Point<double>> outerBoundary;
  final GutterPath? gutterPath;
  final double confidence;

  const BookGeometry({
    required this.outerBoundary,
    this.gutterPath,
    this.confidence = 0,
  }) : assert(outerBoundary.length == 4);

  BookGeometry copyWith({GutterPath? gutterPath, double? confidence}) {
    return BookGeometry(
      outerBoundary: outerBoundary,
      gutterPath: gutterPath ?? this.gutterPath,
      confidence: confidence ?? this.confidence,
    );
  }
}

/// A top-to-bottom, piecewise-linear gutter. Points are in image pixels.
///
/// Keeping a path instead of a two-endpoint line lets the current UI edit a
/// curve and leaves a natural input for a future page-surface dewarper.
class GutterPath {
  final List<Point<double>> points;

  GutterPath(List<Point<double>> points)
      : assert(points.length >= 2),
        points = List.unmodifiable(
          [...points]..sort((a, b) => a.y.compareTo(b.y)),
        );

  factory GutterPath.centered({
    required double width,
    required double height,
    int controlPointCount = 3,
  }) {
    final x = width / 2;
    return GutterPath(
      List.generate(
        controlPointCount,
        (index) => Point(x, height * index / (controlPointCount - 1)),
      ),
    );
  }

  /// Straight-line compatibility bridge for the old split-and-warp pipeline.
  factory GutterPath.fromLine({
    required double topX,
    required double bottomX,
    required double height,
  }) =>
      GutterPath([Point(topX, 0), Point(bottomX, height)]);

  /// Converts gutter controls anchored to the source photo into coordinates
  /// on the flattened spread produced from [corners].
  factory GutterPath.fromImagePoints({
    required List<Point<double>> imagePoints,
    required List<Point<double>> corners,
    required double width,
    required double height,
    required bool rotated,
  }) {
    assert(corners.length == 4);
    return GutterPath([
      for (final point in imagePoints)
        _spreadPoint(
          point,
          corners: corners,
          width: width,
          height: height,
          rotated: rotated,
        ),
    ]);
  }

  GutterPath withPoint(int index, Point<double> point) {
    final next = [...points];
    next[index] = point;
    return GutterPath(next);
  }

  /// Interpolated horizontal position for [y].
  double xAt(double y) {
    if (y <= points.first.y) return points.first.x;
    if (y >= points.last.y) return points.last.x;
    for (var i = 0; i < points.length - 1; i++) {
      final a = points[i];
      final b = points[i + 1];
      if (y >= a.y && y <= b.y) {
        final t = (y - a.y) / (b.y - a.y);
        return a.x + (b.x - a.x) * t;
      }
    }
    return points.last.x;
  }

  static Point<double> _spreadPoint(
    Point<double> point, {
    required List<Point<double>> corners,
    required double width,
    required double height,
    required bool rotated,
  }) {
    final topLeft = corners[0];
    final topRight = corners[1];
    final bottomRight = corners[2];
    final bottomLeft = corners[3];
    final horizontal = topRight - topLeft;
    final vertical = bottomLeft - topLeft;
    final bilinear = bottomRight - bottomLeft - topRight + topLeft;

    var u = 0.5;
    var v = 0.5;
    for (var i = 0; i < 16; i++) {
      final estimate =
          topLeft + horizontal * u + vertical * v + bilinear * (u * v);
      final error = point - estimate;
      final derivativeU = horizontal + bilinear * v;
      final derivativeV = vertical + bilinear * u;
      final determinant =
          derivativeU.x * derivativeV.y - derivativeV.x * derivativeU.y;
      if (determinant.abs() < 1e-12) break;
      final deltaU =
          (error.x * derivativeV.y - derivativeV.x * error.y) / determinant;
      final deltaV =
          (derivativeU.x * error.y - error.x * derivativeU.y) / determinant;
      u += deltaU;
      v += deltaV;
      if (deltaU.abs() + deltaV.abs() < 1e-10) break;
    }

    final boundedU = u.clamp(0.0, 1.0);
    final boundedV = v.clamp(0.0, 1.0);
    return rotated
        ? Point(boundedV * width, (1 - boundedU) * height)
        : Point(boundedU * width, boundedV * height);
  }
}
