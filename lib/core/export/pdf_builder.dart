// Builds a multi-page PDF from already-processed page images.
// Design doc §6: "iterate pages in order, add each as a full-page image
// respecting original aspect ratio, set page size to match image (or
// standard A4/Letter with fit — offer as a toggle)."

import 'dart:io';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:image/image.dart' as img;

import '../../models/page.dart';

enum PdfPageSizing { matchImage, uniform, a4Fit, letterFit }

class PdfBuilder {
  /// Builds a PDF from [pages] (already in display order) and writes it to
  /// [outputPath]. Rotation stored on each ScanPage is applied here, at
  /// export time, rather than destructively baked into the source file
  /// (design doc §5 — keeps retake/undo cheap).
  static Future<File> build({
    required List<ScanPage> pages,
    required String outputPath,
    PdfPageSizing sizing = PdfPageSizing.matchImage,
  }) async {
    final doc = pw.Document();

    // Decode/rotate all pages up front so `PdfPageSizing.uniform` can compute
    // one consistent median page size across the entire document.
    final rendered = <_RotatedImage>[];
    for (final page in pages) {
      final bytes = await File(page.imagePath).readAsBytes();
      rendered.add(_applyRotation(bytes, page.rotation));
    }

    PdfPageFormat? uniformFormat;
    if (sizing == PdfPageSizing.uniform && rendered.isNotEmpty) {
      final widths = rendered.map((r) => r.width).toList()..sort();
      final heights = rendered.map((r) => r.height).toList()..sort();
      final mid = rendered.length ~/ 2;
      uniformFormat = PdfPageFormat(
        widths[mid].toDouble(),
        heights[mid].toDouble(),
        marginAll: 0,
      );
    }

    for (final rotated in rendered) {
      final image = pw.MemoryImage(rotated.bytes);

      final pageFormat = switch (sizing) {
        PdfPageSizing.matchImage => PdfPageFormat(
            rotated.width.toDouble(),
            rotated.height.toDouble(),
            marginAll: 0,
          ),
        PdfPageSizing.uniform => uniformFormat!,
        PdfPageSizing.a4Fit => PdfPageFormat.a4,
        PdfPageSizing.letterFit => PdfPageFormat.letter,
      };

      doc.addPage(
        pw.Page(
          pageFormat: pageFormat,
          margin: pw.EdgeInsets.zero,
          build: (context) => pw.Center(
            child: sizing == PdfPageSizing.matchImage
                ? pw.Image(image, fit: pw.BoxFit.fill)
                : pw.Image(image, fit: pw.BoxFit.contain),
          ),
        ),
      );
    }

    final file = File(outputPath);
    await file.writeAsBytes(await doc.save());
    return file;
  }

  static _RotatedImage _applyRotation(Uint8List bytes, int rotationDegrees) {
    if (rotationDegrees == 0) {
      final decoded = img.decodeImage(bytes)!;
      return _RotatedImage(bytes, decoded.width, decoded.height);
    }
    final decoded = img.decodeImage(bytes)!;
    final rotated = img.copyRotate(decoded, angle: rotationDegrees);
    final encoded = Uint8List.fromList(img.encodeJpg(rotated, quality: 92));
    return _RotatedImage(encoded, rotated.width, rotated.height);
  }
}

class _RotatedImage {
  final Uint8List bytes;
  final int width;
  final int height;
  _RotatedImage(this.bytes, this.width, this.height);
}
