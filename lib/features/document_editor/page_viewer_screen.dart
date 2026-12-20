// Full-screen page viewer with horizontal swipe navigation and direct editing
// & export controls. Users can swipe left/right across all pages of the
// document without bouncing back to the page list, while Rotate, Enhance,
// Dewarp, Crop, Markup, and Share always act on the currently visible page.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/cv/cv_runner.dart';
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
  late final PageController _pageController;
  late List<ScanPage> _pages;
  late int _currentIndex;
  final Map<String, int> _imageVersions = {};
  bool _busy = false;
  bool _isZoomed = false;

  ScanPage get _currentPage => _pages[_currentIndex];

  @override
  void initState() {
    super.initState();
    if (widget.document != null) {
      final storage = ref.read(storageProvider);
      final loaded = storage.pagesFor(widget.document!);
      _pages = loaded.isNotEmpty ? loaded : [widget.page];
      final foundIdx = _pages.indexWhere((p) => p.id == widget.page.id);
      _currentIndex = foundIdx >= 0
          ? foundIdx
          : widget.index.clamp(0, _pages.length - 1);
    } else {
      _pages = [widget.page];
      _currentIndex = 0;
    }
    _pageController = PageController(initialPage: _currentIndex);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _refreshCurrentImage() {
    final page = _currentPage;
    FileImage(File(page.imagePath)).evict();
    _imageVersions[page.id] = (_imageVersions[page.id] ?? 0) + 1;
    ref.read(documentVersionProvider.notifier).state++;
    if (mounted) setState(() {});
  }

  Future<void> _rotate({required bool clockwise}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final storage = ref.read(storageProvider);
      await storage.rotatePage(_currentPage, clockwise: clockwise);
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
        builder: (_) => ImageEnhancementScreen(page: _currentPage),
      ),
    );
    if (changed == true) _refreshCurrentImage();
  }

  Future<void> _openCrop() async {
    if (_busy) return;
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => CropScreen(page: _currentPage),
      ),
    );
    if (changed == true) _refreshCurrentImage();
  }

  Future<void> _openMarkup() async {
    if (_busy) return;
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => MarkupScreen(page: _currentPage),
      ),
    );
    if (changed == true) _refreshCurrentImage();
  }

  Future<void> _dewarpPage() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = File(_currentPage.imagePath);
      final bytes = await file.readAsBytes();
      final res = await CvRunner.dewarpPage(bytes);
      if (res.applied) {
        await file.writeAsBytes(res.jpegBytes);
        _refreshCurrentImage();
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
      if (mounted) setState(() => _busy = false);
    }
  }

  void _sharePage() {
    if (_busy || widget.document == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ExportScreen(
          document: widget.document!,
          singlePage: _currentPage,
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
        title: Text('Page ${_currentIndex + 1} of ${_pages.length}'),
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
          PageView.builder(
            controller: _pageController,
            physics: _isZoomed
                ? const NeverScrollableScrollPhysics()
                : const PageScrollPhysics(),
            itemCount: _pages.length,
            onPageChanged: (index) {
              setState(() {
                _currentIndex = index;
                _isZoomed = false;
              });
            },
            itemBuilder: (context, index) {
              final page = _pages[index];
              final version = _imageVersions[page.id] ?? 0;
              return _ZoomablePageView(
                key: ValueKey('${page.id}_${page.rotation}_$version'),
                page: page,
                onZoomChanged: (zoomed) {
                  if (index == _currentIndex && zoomed != _isZoomed) {
                    setState(() => _isZoomed = zoomed);
                  }
                },
              );
            },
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

class _ZoomablePageView extends StatefulWidget {
  final ScanPage page;
  final ValueChanged<bool> onZoomChanged;

  const _ZoomablePageView({
    super.key,
    required this.page,
    required this.onZoomChanged,
  });

  @override
  State<_ZoomablePageView> createState() => _ZoomablePageViewState();
}

class _ZoomablePageViewState extends State<_ZoomablePageView> {
  final TransformationController _controller = TransformationController();
  bool _zoomed = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_handleTransform);
  }

  @override
  void dispose() {
    _controller.removeListener(_handleTransform);
    _controller.dispose();
    super.dispose();
  }

  void _handleTransform() {
    final scale = _controller.value.getMaxScaleOnAxis();
    final isZoomed = scale > 1.05;
    if (isZoomed != _zoomed) {
      _zoomed = isZoomed;
      widget.onZoomChanged(isZoomed);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: InteractiveViewer(
        transformationController: _controller,
        minScale: 1,
        maxScale: 5,
        child: RotatedBox(
          quarterTurns: widget.page.rotation ~/ 90,
          child: Image.file(File(widget.page.imagePath)),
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
