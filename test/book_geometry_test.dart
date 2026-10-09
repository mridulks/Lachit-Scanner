import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:lachit_scanner/core/cv/book_geometry.dart';

void main() {
  group('GutterPath', () {
    test('interpolates a curved path at arbitrary rows', () {
      final path = GutterPath([
        const Point(100, 0),
        const Point(140, 50),
        const Point(120, 100),
      ]);

      expect(path.xAt(25), 120);
      expect(path.xAt(75), 130);
      expect(path.xAt(-1), 100);
      expect(path.xAt(101), 120);
    });

    test('centred path has evenly spaced vertical controls', () {
      final path = GutterPath.centered(width: 200, height: 120);

      expect(path.points, hasLength(3));
      expect(path.points.every((point) => point.x == 100), isTrue);
      expect(path.points.first.y, 0);
      expect(path.points.last.y, 120);
    });

    test('two-control centred path exposes only top and bottom handles', () {
      final path = GutterPath.centered(
        width: 200,
        height: 120,
        controlPointCount: 2,
      );

      expect(path.points, hasLength(2));
      expect(path.points, const [Point(100, 0), Point(100, 120)]);
    });

    test('converts source-photo controls to flattened spread coordinates', () {
      final path = GutterPath.fromImagePoints(
        imagePoints: const [Point(50, 0), Point(50, 50), Point(50, 100)],
        corners: const [
          Point(0, 0),
          Point(100, 0),
          Point(100, 100),
          Point(0, 100),
        ],
        width: 100,
        height: 100,
        rotated: false,
      );

      expect(path.points, const [Point(50, 0), Point(50, 50), Point(50, 100)]);
    });

    test('converts rotated source-photo controls correctly', () {
      final path = GutterPath.fromImagePoints(
        imagePoints: const [Point(0, 20), Point(50, 50), Point(100, 80)],
        corners: const [
          Point(0, 0),
          Point(100, 0),
          Point(100, 100),
          Point(0, 100),
        ],
        width: 100,
        height: 100,
        rotated: true,
      );

      expect(path.points, const [Point(80, 0), Point(50, 50), Point(20, 100)]);
    });
  });
}
