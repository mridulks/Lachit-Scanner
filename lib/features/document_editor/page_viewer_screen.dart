// Full-screen page viewer with direct editing & export controls.
// Doubles as the "confirm my rotation" view (rotate controls stay in the
// app bar) and adds a bottom action bar for Enhance, Dewarp, Crop, Markup,
// and Share so users can inspect and refine a page without bouncing back
// to the document list.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:opencv_dart/opencv_dart.dart' as cv;

import '../../core/cv/page_dewarp.dart';
import '../../core/cv/warp.dart';
import '../../core/providers.dart';
import '../../models/document.dart';
import '../../models/page.dart';
import '../export/export_screen.dart';
import 'crop_screen.dart';
import 'image_enhancement_screen.dart';
import 'markup_screen.dart';

class PageViewerScreen extends ConsumerStatefulWidget {
  final ScanPage page;
  final int index;
  final int total;
  final ScanDocument? document;

  const PageViewerScreen({
    super.key,
    required this.page,
    required this.index,
    required this.total,
    this.document,
  });

  @override
  ConsumerState<PageViewerScreen> createState() => _PageViewerScreenState();
}

class _PageViewerScreenState extends ConsumerState<PageViewerScreen> {
  bool _busy = false;
  int _imageVersion = 0;

  void _refreshImage() {
    FileImage(File(widget.page.imagePath)).evict();
    _imageVersion++;
    ref.read(documentVersionProvider.notifier).state++;
    if (mounted) setState(() {});
  }

  Future<void> _rotate({required bool clockwise}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final storage = ref.read(storageProvider);
      await storage.rotatePage(widget.page, clockwise: clockwise);
      ref.read(documentVersionProvider.notifier).state++;
      if (mounted) setState(() {});
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openEnhance() async {
    if (_busy) return;
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ImageEnhancementScreen(page: widget.page),
      ),
    );
    if (changed == true) _refreshImage();
  }

  Future<void> _openCrop() async {
    if (_busy) return;
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => CropScreen(page: widget.page),
      ),
    );
    if (changed == true) _refreshImage();
  }

  Future<void> _openMarkup() async {
    if (_busy) return;
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => MarkupScreen(page: widget.page),
      ),
    );
    if (changed == true) _refreshImage();
  }

  Future<void> _dewarpPage() async {
    if (_busy) return;
    setState(() => _busy = true);
    cv.Mat? source;
    DewarpResult? res;
    try {
      final file = File(widget.page.imagePath);
      final bytes = await file.readAsBytes();
      source = cv.imdecode(bytes, cv.IMREAD_COLOR);
      res = PageDewarper.dewarp(source);
      if (res.applied) {
        final encoded = ImageWarper.encodeJpeg(res.image);
        await file.writeAsBytes(encoded.jpegBytes);
        _refreshImage();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Flattened curved text lines.')),
          );
        }
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Page already looks flat — no curve change needed.'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Curve flattening failed: $e')),
        );
      }
    } finally {
      source?.dispose();
      res?.image.dispose();
      if (mounted) setState(() => _busy = false);
    }
  }

  void _sharePage() {
    if (_busy || widget.document == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ExportScreen(
          document: widget.document!,
          singlePage: widget.page,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text('Page ${widget.index + 1} of ${widget.total}'),
        actions: [
          IconButton(
            onPressed: _busy ? null : () => _rotate(clockwise: false),
            icon: const Icon(Icons.rotate_left_rounded),
            tooltip: 'Rotate left',
          ),
          IconButton(
            onPressed: _busy ? null : () => _rotate(clockwise: true),
            icon: const Icon(Icons.rotate_right_rounded),
            tooltip: 'Rotate right',
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: InteractiveViewer(
              minScale: 1,
              maxScale: 5,
              key: ValueKey('${widget.page.rotation}_$_imageVersion'),
              child: RotatedBox(
                quarterTurns: widget.page.rotation ~/ 90,
                child: Image.file(File(widget.page.imagePath)),
              ),
            ),
          ),
          if (_busy)
            const ColoredBox(
              color: Color(0x55000000),
              child: Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Container(
          color: const Color(0xFF141414),
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _ViewerAction(
                icon: Icons.tune_rounded,
                label: 'Enhance',
                onTap: _busy ? null : _openEnhance,
              ),
              _ViewerAction(
                icon: Icons.straighten_rounded,
                label: 'Dewarp',
                onTap: _busy ? null : _dewarpPage,
              ),
              _ViewerAction(
                icon: Icons.crop_rounded,
                label: 'Crop',
                onTap: _busy ? null : _openCrop,
              ),
              _ViewerAction(
                icon: Icons.brush_rounded,
                label: 'Markup',
                onTap: _busy ? null : _openMarkup,
              ),
              if (widget.document != null)
                _ViewerAction(
                  icon: Icons.ios_share_rounded,
                  label: 'Share',
                  onTap: _busy ? null : _sharePage,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ViewerAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  const _ViewerAction({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = onTap == null ? Colors.white38 : Colors.white;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 22),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(color: color, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }
}
