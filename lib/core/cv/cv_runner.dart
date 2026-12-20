// Background isolate wrappers for heavy OpenCV/image work.
//
// Keeps the UI thread responsive during edge detection, perspective warping,
// shadow removal, finger removal, page dewarping, and two-page book splits.
// Only pure-Dart values (Uint8List, enums, primitives, Points) cross isolate
// boundaries — native cv.Mat handles are created and disposed inside each
// isolate call.

import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:opencv_dart/opencv_dart.dart' as cv;

import '../../models/page.dart';
import 'book_detector.dart';
import 'book_geometry.dart';
import 'book_processor.dart';
import 'edge_detector.dart';
import 'finger_remover.dart';
import 'gutter_detector.dart';
import 'page_dewarp.dart';
import 'warp.dart';

class FingerRemovalOutput {
  final Uint8List jpegBytes;
  final int removedRegions;
  const FingerRemovalOutput(this.jpegBytes, this.removedRegions);
}

class DewarpOutput {
  final Uint8List jpegBytes;
  final bool applied;
  final double maxCorrectionPx;
  const DewarpOutput(this.jpegBytes, this.applied, this.maxCorrectionPx);
}

class CvRunner {
  static Future<DetectedQuad?> detectDocument(
    Uint8List imageBytes, {
    double? minAreaFraction,
  }) {
    return Isolate.run(
      () => EdgeDetector.detect(imageBytes, minAreaFraction: minAreaFraction),
    );
  }

  static Future<DetectedQuad?> detectBookOuter(Uint8List imageBytes) {
    return Isolate.run(() {
      final book = BookDetector.detect(imageBytes);
      return book == null
          ? null
          : DetectedQuad(book.outerBoundary, book.confidence);
    });
  }

  static Future<GutterDetection?> detectGutter(Uint8List imageBytes) {
    return Isolate.run(() => GutterDetector.detect(imageBytes));
  }

  static Future<WarpResult> warpAndEnhance({
    required Uint8List imageBytes,
    required List<Point<double>> corners,
    required ColorMode colorMode,
    bool removeFingers = false,
    bool dewarp = false,
  }) {
    final safeCorners = List<Point<double>>.of(corners);
    return Isolate.run(
      () => ImageWarper.warpAndEnhance(
        imageBytes: imageBytes,
        corners: safeCorners,
        colorMode: colorMode,
        removeFingers: removeFingers,
        dewarp: dewarp,
      ),
    );
  }

  static Future<BookSplitResult> flattenAndSplitBook({
    required Uint8List imageBytes,
    required List<Point<double>> outerCorners,
    required List<Point<double>> gutterImagePoints,
    required ColorMode colorMode,
    bool removeFingers = true,
    bool dewarp = false,
  }) async {
    final (leftQuad, rightQuad) = BookProcessor.splitQuadsInSource(
      outerCorners: List<Point<double>>.of(outerCorners),
      gutterImagePoints: List<Point<double>>.of(gutterImagePoints),
    );
    // Warp, clean, enhance, and JPEG-encode both halves in parallel across
    // two background isolates instead of running sequentially on one core.
    final results = await Future.wait([
      warpAndEnhance(
        imageBytes: imageBytes,
        corners: leftQuad,
        colorMode: colorMode,
        removeFingers: removeFingers,
        dewarp: dewarp,
      ),
      warpAndEnhance(
        imageBytes: imageBytes,
        corners: rightQuad,
        colorMode: colorMode,
        removeFingers: removeFingers,
        dewarp: dewarp,
      ),
    ]);
    return BookSplitResult(results[0], results[1]);
  }

  static Future<WarpResult> rotate180(WarpResult input) {
    return Isolate.run(() => ImageWarper.rotate180(input));
  }

  static Future<BookSplitResult> splitAndWarpPath({
    required WarpResult spread,
    required List<Point<double>> gutterPoints,
    required ColorMode colorMode,
    bool removeFingers = true,
    bool dewarp = false,
  }) {
    final safeGutter = List<Point<double>>.of(gutterPoints);
    return Isolate.run(
      () => BookProcessor.splitAndWarpPath(
        spread: spread,
        gutter: GutterPath(safeGutter),
        colorMode: colorMode,
        removeFingers: removeFingers,
        dewarp: dewarp,
      ),
    );
  }

  static Future<FingerRemovalOutput> removeFingers(Uint8List imageBytes) {
    return Isolate.run(() {
      cv.Mat? source;
      FingerRemovalResult? res;
      try {
        source = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
        res = FingerRemover.remove(source);
        if (res.removedRegions <= 0) {
          return FingerRemovalOutput(imageBytes, 0);
        }
        final encoded = ImageWarper.encodeJpeg(res.image);
        return FingerRemovalOutput(encoded.jpegBytes, res.removedRegions);
      } finally {
        source?.dispose();
        res?.image.dispose();
      }
    });
  }

  static Future<DewarpOutput> dewarpPage(Uint8List imageBytes) {
    return Isolate.run(() {
      cv.Mat? source;
      DewarpResult? res;
      try {
        source = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
        res = PageDewarper.dewarp(source);
        if (!res.applied) {
          return DewarpOutput(imageBytes, false, 0);
        }
        final encoded = ImageWarper.encodeJpeg(res.image);
        return DewarpOutput(encoded.jpegBytes, true, res.maxCorrectionPx);
      } finally {
        source?.dispose();
        res?.image.dispose();
      }
    });
  }

  static Future<Uint8List> adjustPage({
    required Uint8List imageBytes,
    required ColorMode colorMode,
    double brightness = 0,
    double contrast = 1,
    double shadowRemoval = 0,
    double sharpness = 0,
    int? previewMaxDim,
    int jpegQuality = 95,
  }) {
    return Isolate.run(() {
      cv.Mat? source;
      cv.Mat? working;
      cv.Mat? adjusted;
      try {
        source = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
        if (previewMaxDim != null &&
            max(source.cols, source.rows) > previewMaxDim) {
          final scale = previewMaxDim / max(source.cols, source.rows);
          working = cv.resize(
            source,
            (
              max(16, (source.cols * scale).round()),
              max(16, (source.rows * scale).round()),
            ),
            interpolation: cv.INTER_AREA,
          );
        } else {
          working = source.clone();
        }
        adjusted = ImageWarper.adjustPage(
          working,
          colorMode: colorMode,
          brightness: brightness,
          contrast: contrast,
          shadowRemoval: shadowRemoval,
          sharpness: sharpness,
        );
        return ImageWarper.encodeJpeg(adjusted, quality: jpegQuality).jpegBytes;
      } finally {
        source?.dispose();
        working?.dispose();
        adjusted?.dispose();
      }
    });
  }
}
