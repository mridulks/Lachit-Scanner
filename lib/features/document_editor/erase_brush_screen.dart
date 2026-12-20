import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// Manual touch-up brush that paints over leftover finger slivers, dark margin
/// shadows, or smudges using the page's own background paper color.
///
/// Returns updated PNG bytes when the user taps **Apply**, or `null` if
/// cancelled. Keeping the intermediate output lossless avoids stacking an extra
/// JPEG round-trip before `ImageEnhancementScreen` saves the final file.
class EraseBrushScreen extends StatefulWidget {
  final Uint8List imageBytes;

  const EraseBrushScreen({super.key, required this.imageBytes});

  @override
  State<EraseBrushScreen> createState() => _EraseBrushScreenState();
}

class _BrushStroke {
  final List<Offset> imagePoints;
  final double imageRadius;
  final Color color;

  _BrushStroke({
    required this.imagePoints,
    required this.imageRadius,
    required this.color,
  });
}

class _EraseBrushScreenState extends State<EraseBrushScreen> {
  ui.Image? _image;
  final List<_BrushStroke> _strokes = [];
  _BrushStroke? _activeStroke;

  Color _paperColor = const Color(0xFFF5F5F0);
  double _brushSize = 36; // screen-space diameter in logical pixels
  bool _pickingColor = false;
  bool _applying = false;

  // Screen <-> image coordinate mapping updated during layout.
  double _scale = 1;
  Offset _origin = Offset.zero;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final codec = await ui.instantiateImageCodec(widget.imageBytes);
    final frame = await codec.getNextFrame();
    final image = frame.image;
    final sampled = await _samplePaperColor(image);
    if (!mounted) {
      image.dispose();
      return;
    }
    setState(() {
      _image = image;
      _paperColor = sampled;
    });
  }

  /// Estimates the page's natural paper tone from the brightest ~30% of
  /// interior sampled pixels so cream or warm pages blend naturally.
  Future<Color> _samplePaperColor(ui.Image image) async {
    try {
      final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) return _paperColor;
      final w = image.width;
      final h = image.height;
      final data = bd.buffer.asUint8List();

      final startX = (w * 0.1).round();
      final endX = (w * 0.9).round();
      final startY = (h * 0.1).round();
      final endY = (h * 0.9).round();
      final innerPixels = max(1, (endX - startX) * (endY - startY));
      final step = max(1, sqrt(innerPixels / 2500).round());

      final samples = <({int luma, int r, int g, int b})>[];
      for (var y = startY; y < endY; y += step) {
        for (var x = startX; x < endX; x += step) {
          final p = (y * w + x) * 4;
          final r = data[p];
          final g = data[p + 1];
          final b = data[p + 2];
          final luma = (r * 299 + g * 587 + b * 114) ~/ 1000;
          samples.add((luma: luma, r: r, g: g, b: b));
        }
      }
      if (samples.isEmpty) return _paperColor;

      samples.sort((a, b) => b.luma.compareTo(a.luma));
      final keep = max(1, (samples.length * 0.30).round());
      var sumR = 0.0, sumG = 0.0, sumB = 0.0;
      for (var i = 0; i < keep; i++) {
        sumR += samples[i].r;
        sumG += samples[i].g;
        sumB += samples[i].b;
      }
      return Color.fromARGB(
        255,
        (sumR / keep).round().clamp(0, 255),
        (sumG / keep).round().clamp(0, 255),
        (sumB / keep).round().clamp(0, 255),
      );
    } catch (_) {
      return _paperColor;
    }
  }

  Future<void> _pickColorAt(Offset localPos) async {
    final image = _image;
    if (image == null) return;
    final imgPt = _screenToImage(localPos);
    final x = imgPt.dx.round().clamp(0, image.width - 1);
    final y = imgPt.dy.round().clamp(0, image.height - 1);
    final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (bd == null || !mounted) return;
    final data = bd.buffer.asUint8List();

    // Average a small 5x5 patch for a steady local paper color.
    var sumR = 0.0, sumG = 0.0, sumB = 0.0;
    var count = 0;
    for (var dy = -2; dy <= 2; dy++) {
      for (var dx = -2; dx <= 2; dx++) {
        final nx = (x + dx).clamp(0, image.width - 1);
        final ny = (y + dy).clamp(0, image.height - 1);
        final p = (ny * image.width + nx) * 4;
        sumR += data[p];
        sumG += data[p + 1];
        sumB += data[p + 2];
        count++;
      }
    }
    if (count == 0) return;
    setState(() {
      _paperColor = Color.fromARGB(
        255,
        (sumR / count).round().clamp(0, 255),
        (sumG / count).round().clamp(0, 255),
        (sumB / count).round().clamp(0, 255),
      );
      _pickingColor = false;
    });
  }

  void _updateTransform(Size viewSize) {
    final image = _image;
    if (image == null) return;
    final imgW = image.width.toDouble();
    final imgH = image.height.toDouble();
    final scale = min(viewSize.width / imgW, viewSize.height / imgH);
    _scale = scale;
    _origin = Offset(
      (viewSize.width - imgW * scale) / 2,
      (viewSize.height - imgH * scale) / 2,
    );
  }

  Offset _screenToImage(Offset local) {
    final p = local - _origin;
    return Offset(p.dx / _scale, p.dy / _scale);
  }

  void _onPanStart(DragStartDetails details) {
    if (_image == null || _applying) return;
    if (_pickingColor) {
      _pickColorAt(details.localPosition);
      return;
    }
    final pt = _screenToImage(details.localPosition);
    final imgRadius = (_brushSize / 2) / max(0.01, _scale);
    final stroke = _BrushStroke(
      imagePoints: [pt],
      imageRadius: imgRadius,
      color: _paperColor,
    );
    setState(() {
      _activeStroke = stroke;
      _strokes.add(stroke);
    });
  }

  void _onPanUpdate(DragUpdateDetails details) {
    if (_pickingColor || _activeStroke == null || _applying) return;
    final pt = _screenToImage(details.localPosition);
    setState(() {
      _activeStroke!.imagePoints.add(pt);
    });
  }

  void _onPanEnd(DragEndDetails details) {
    _activeStroke = null;
  }

  void _onTapDown(TapDownDetails details) {
    if (_image == null || _applying) return;
    if (_pickingColor) {
      _pickColorAt(details.localPosition);
      return;
    }
    // Support single taps to dab away small specks.
    final pt = _screenToImage(details.localPosition);
    final imgRadius = (_brushSize / 2) / max(0.01, _scale);
    setState(() {
      _strokes.add(_BrushStroke(
        imagePoints: [pt],
        imageRadius: imgRadius,
        color: _paperColor,
      ));
    });
  }

  void _undo() {
    if (_strokes.isEmpty) return;
    setState(() => _strokes.removeLast());
  }

  void _clear() {
    if (_strokes.isEmpty) return;
    setState(() => _strokes.clear());
  }

  Future<void> _apply() async {
    final image = _image;
    if (image == null || _applying) return;
    if (_strokes.isEmpty) {
      Navigator.of(context).pop(null);
      return;
    }
    setState(() => _applying = true);
    ui.Image? rendered;
    try {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawImage(image, Offset.zero, Paint());
      for (final stroke in _strokes) {
        _drawStroke(canvas, stroke);
      }
      final picture = recorder.endRecording();
      rendered = await picture.toImage(image.width, image.height);
      final byteData =
          await rendered.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) {
        throw StateError('Failed to encode brushed image.');
      }
      if (!mounted) return;
      Navigator.of(context).pop(byteData.buffer.asUint8List());
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not apply brush edits: $e')),
        );
      }
    } finally {
      rendered?.dispose();
      if (mounted) setState(() => _applying = false);
    }
  }

  static void _drawStroke(Canvas canvas, _BrushStroke stroke) {
    final feather = max(1.0, stroke.imageRadius * 0.22);
    final paint = Paint()
      ..color = stroke.color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke.imageRadius * 2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, feather);

    if (stroke.imagePoints.length == 1) {
      final fill = Paint()
        ..color = stroke.color
        ..style = PaintingStyle.fill
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, feather);
      canvas.drawCircle(stroke.imagePoints.first, stroke.imageRadius, fill);
      return;
    }

    final path = Path()
      ..moveTo(stroke.imagePoints.first.dx, stroke.imagePoints.first.dy);
    for (var i = 1; i < stroke.imagePoints.length; i++) {
      path.lineTo(stroke.imagePoints[i].dx, stroke.imagePoints[i].dy);
    }
    canvas.drawPath(path, paint);
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Erase to paper'),
        actions: [
          TextButton(
            onPressed: _applying ? null : _apply,
            child: _applying
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text(
                    'Apply',
                    style: TextStyle(color: Colors.white),
                  ),
          ),
        ],
      ),
      body: image == null
          ? const Center(child: CircularProgressIndicator(color: Colors.white))
          : LayoutBuilder(
              builder: (context, constraints) {
                final viewSize =
                    Size(constraints.maxWidth, constraints.maxHeight);
                _updateTransform(viewSize);
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: _onTapDown,
                  onPanStart: _onPanStart,
                  onPanUpdate: _onPanUpdate,
                  onPanEnd: _onPanEnd,
                  child: CustomPaint(
                    size: viewSize,
                    painter: _EraseCanvasPainter(
                      image: image,
                      strokes: _strokes,
                      origin: _origin,
                      scale: _scale,
                    ),
                  ),
                );
              },
            ),
      bottomNavigationBar: SafeArea(
        child: Container(
          color: const Color(0xFF141414),
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _pickingColor
                    ? 'Tap a clean area of the page to sample its paper color.'
                    : 'Drag over leftover fingers, shadows, or smudges to cover them.',
                style: const TextStyle(color: Colors.white70, fontSize: 12),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  const Text('Size', style: TextStyle(color: Colors.white70)),
                  Expanded(
                    child: Slider(
                      value: _brushSize,
                      min: 12,
                      max: 80,
                      onChanged: (v) => setState(() => _brushSize = v),
                    ),
                  ),
                  Text(
                    '${_brushSize.round()}',
                    style: const TextStyle(color: Colors.white70),
                  ),
                ],
              ),
              Row(
                children: [
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: _paperColor,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white70, width: 1.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton.icon(
                    onPressed: () =>
                        setState(() => _pickingColor = !_pickingColor),
                    icon: Icon(
                      Icons.colorize,
                      size: 18,
                      color: _pickingColor ? Colors.amber : Colors.white,
                    ),
                    label: Text(
                      _pickingColor ? 'Picking…' : 'Pick paper',
                      style: TextStyle(
                        color: _pickingColor ? Colors.amber : Colors.white,
                      ),
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Undo',
                    onPressed: _strokes.isEmpty ? null : _undo,
                    icon: const Icon(Icons.undo),
                    color: Colors.white,
                    disabledColor: Colors.white30,
                  ),
                  IconButton(
                    tooltip: 'Clear all',
                    onPressed: _strokes.isEmpty ? null : _clear,
                    icon: const Icon(Icons.delete_outline),
                    color: Colors.white,
                    disabledColor: Colors.white30,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EraseCanvasPainter extends CustomPainter {
  final ui.Image image;
  final List<_BrushStroke> strokes;
  final Offset origin;
  final double scale;

  _EraseCanvasPainter({
    required this.image,
    required this.strokes,
    required this.origin,
    required this.scale,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.translate(origin.dx, origin.dy);
    canvas.scale(scale);
    canvas.clipRect(Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    ));
    canvas.drawImage(image, Offset.zero, Paint());
    for (final stroke in strokes) {
      _EraseBrushScreenState._drawStroke(canvas, stroke);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _EraseCanvasPainter oldDelegate) => true;
}
