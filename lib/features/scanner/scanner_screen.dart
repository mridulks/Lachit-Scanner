// Scanner screen: live camera preview with offline smoothed border tracking,
// tap-to-capture, and portrait-locked UI whose cues rotate smoothly with the
// phone's hardware orientation.

import 'dart:io';
import 'dart:math';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/cv/book_detector.dart';
import '../../core/cv/edge_detector.dart';
import '../../core/cv/live_quad_detector.dart';
import '../../core/scan_kind.dart';
import '../corner_adjust/corner_adjust_screen.dart';

class ScannerScreen extends StatefulWidget {
  final ScanKind scanKind;
  final BookScanMode bookScanMode;

  const ScannerScreen({
    super.key,
    this.scanKind = ScanKind.document,
    this.bookScanMode = BookScanMode.twoPage,
  });

  @override
  State<ScannerScreen> createState() => _ScannerScreenState();
}

class _ScannerScreenState extends State<ScannerScreen> {
  static const _streamInterval = Duration(milliseconds: 220);

  CameraController? _controller;
  Future<void>? _initFuture;
  bool _capturing = false;
  bool _popping = false;
  bool _changingFlash = false;
  bool _streaming = false;
  bool _detectingFrame = false;
  DateTime _lastFrameAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _sensorOrientation = 90;

  final QuadSmoother _quadSmoother = QuadSmoother();
  NormalizedQuad? _liveQuad;

  FlashMode _flashMode = FlashMode.auto;
  DeviceOrientation _deviceOrientation = DeviceOrientation.portraitUp;
  Offset? _focusRingOffset;
  String? _error;

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
    _setup();
  }

  void _onControllerChanged() {
    final controller = _controller;
    if (controller == null || !mounted) return;
    final next = controller.value.deviceOrientation;
    if (next != _deviceOrientation) {
      setState(() => _deviceOrientation = next);
    }
  }

  Future<void> _setup() async {
    try {
      final cameras = await availableCameras();
      final back = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      _sensorOrientation = back.sensorOrientation;

      final imageFormat =
          Platform.isIOS ? ImageFormatGroup.bgra8888 : ImageFormatGroup.yuv420;

      // Prefer the sensor's full resolution for crisp text detail; fall
      // back to veryHigh on devices that fail to initialize max preset.
      CameraController? initializedController;
      Object? lastError;
      for (final preset in const [
        ResolutionPreset.max,
        ResolutionPreset.veryHigh,
      ]) {
        final candidate = CameraController(
          back,
          preset,
          enableAudio: false,
          imageFormatGroup: imageFormat,
        );
        try {
          _initFuture = candidate.initialize();
          await _initFuture;
          initializedController = candidate;
          break;
        } catch (e) {
          lastError = e;
          await candidate.dispose();
        }
      }

      if (initializedController == null) {
        throw lastError ?? StateError('No supported camera resolution found.');
      }
      _controller = initializedController;
      _controller!.addListener(_onControllerChanged);
      _deviceOrientation = _controller!.value.deviceOrientation;

      try {
        await _controller!.setFlashMode(_flashMode);
      } catch (_) {}
      try {
        await _controller!.setFocusMode(FocusMode.auto);
      } catch (_) {}
      try {
        await _controller!.setExposureMode(ExposureMode.auto);
      } catch (_) {}
      try {
        await _controller!.unlockCaptureOrientation();
      } catch (_) {}

      await _startLiveDetection();
      if (mounted) setState(() {});
    } catch (e) {
      setState(() => _error = 'Camera unavailable: $e');
    }
  }

  Future<void> _startLiveDetection({int attempt = 0}) async {
    final controller = _controller;
    if (controller == null ||
        !controller.value.isInitialized ||
        _streaming ||
        _capturing ||
        _popping) {
      return;
    }
    _detectingFrame = false;
    try {
      if (!controller.value.isStreamingImages) {
        await controller.startImageStream(_onCameraFrame);
      }
      _streaming = true;
    } catch (_) {
      _streaming = false;
      // CameraX can take a moment to release the previous analyzer surface
      // after pressing Back or switching quickly to a new page. Retry with a
      // short backoff instead of permanently disabling live preview.
      const delaysMs = [250, 500, 800];
      if (attempt < delaysMs.length && mounted && !_capturing && !_popping) {
        await Future<void>.delayed(Duration(milliseconds: delaysMs[attempt]));
        await _startLiveDetection(attempt: attempt + 1);
      }
    }
  }

  Future<void> _stopLiveDetection() async {
    final controller = _controller;
    _streaming = false;
    _detectingFrame = false;
    if (controller == null) return;
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
    } catch (_) {}
  }

  void _onCameraFrame(CameraImage image) {
    if (!_streaming || _capturing || _detectingFrame || !mounted) return;
    final now = DateTime.now();
    if (now.difference(_lastFrameAt) < _streamInterval) return;
    _lastFrameAt = now;

    final isBgra = image.format.group == ImageFormatGroup.bgra8888;
    final packet = LiveQuadDetector.packFrame(
      planes: [for (final p in image.planes) p.bytes],
      bytesPerRow: [for (final p in image.planes) p.bytesPerRow],
      bytesPerPixel: [for (final p in image.planes) p.bytesPerPixel],
      rawWidth: image.width,
      rawHeight: image.height,
      sensorOrientation: _sensorOrientation,
      isBgra: isBgra,
      minAreaFraction: widget.scanKind == ScanKind.book
          ? BookDetector.minAreaFraction
          : EdgeDetector.minAreaFraction,
    );
    if (packet == null) return;

    _detectingFrame = true;
    LiveQuadDetector.detectNormalized(packet).then((corners) {
      if (!mounted || !_streaming || _capturing) return;
      final smoothed = _quadSmoother.update(corners);
      if (smoothed != _liveQuad) {
        setState(() => _liveQuad = smoothed);
      }
    }).catchError((_) {
      // Ignore individual frame analysis errors safely.
    }).whenComplete(() {
      _detectingFrame = false;
    });
  }

  bool get _isHeldLandscape =>
      _deviceOrientation == DeviceOrientation.landscapeLeft ||
      _deviceOrientation == DeviceOrientation.landscapeRight;

  double get _uiTurns => switch (_deviceOrientation) {
        DeviceOrientation.landscapeLeft => 0.25,
        DeviceOrientation.landscapeRight => -0.25,
        DeviceOrientation.portraitDown => 0.5,
        DeviceOrientation.portraitUp => 0.0,
      };

  Future<void> _onTapToFocus(
    TapUpDetails details,
    BoxConstraints constraints,
  ) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized || _capturing) {
      return;
    }
    final width = constraints.maxWidth;
    final height = constraints.maxHeight;
    if (width <= 0 || height <= 0) return;

    final local = details.localPosition;
    final point = Offset(
      (local.dx / width).clamp(0.0, 1.0),
      (local.dy / height).clamp(0.0, 1.0),
    );

    setState(() => _focusRingOffset = local);
    try {
      await controller.setFocusPoint(point);
      await controller.setExposurePoint(point);
      await controller.setFocusMode(FocusMode.auto);
    } catch (_) {}

    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted && _focusRingOffset == local) {
        setState(() => _focusRingOffset = null);
      }
    });
  }

  Future<void> _capture() async {
    if (_controller == null || _capturing || _changingFlash) return;
    setState(() => _capturing = true);
    try {
      // Stop the live stream before takePicture() so strict Android CameraX
      // drivers never contend between ImageAnalysis and ImageCapture.
      await _stopLiveDetection();
      final file = await _controller!.takePicture();
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => CornerAdjustScreen(
            capturedImagePath: file.path,
            scanKind: widget.scanKind,
            bookScanMode: widget.bookScanMode,
          ),
        ),
      );
      if (mounted) {
        _quadSmoother.reset();
        setState(() {
          _capturing = false;
          _liveQuad = null;
        });
        await _startLiveDetection();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Capture failed: $e')));
        _capturing = false;
        await _startLiveDetection();
      }
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  Future<void> _setFlashMode(FlashMode mode) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    setState(() => _changingFlash = true);
    try {
      await controller.setFlashMode(mode);
      if (mounted) setState(() => _flashMode = mode);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Flash unavailable: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _changingFlash = false);
    }
  }

  String _flashLabel(FlashMode mode) {
    switch (mode) {
      case FlashMode.off:
        return 'Off';
      case FlashMode.auto:
        return 'Auto';
      case FlashMode.always:
        return 'On';
      case FlashMode.torch:
        return 'Torch';
    }
  }

  IconData _flashIcon(FlashMode mode) {
    switch (mode) {
      case FlashMode.off:
        return Icons.flash_off_outlined;
      case FlashMode.auto:
        return Icons.flash_auto_outlined;
      case FlashMode.always:
        return Icons.flash_on_outlined;
      case FlashMode.torch:
        return Icons.highlight;
    }
  }

  @override
  void dispose() {
    _stopLiveDetection();
    _controller?.removeListener(_onControllerChanged);
    _controller?.dispose();
    SystemChrome.setPreferredOrientations(const []);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isBook = widget.scanKind == ScanKind.book;

    if (_error != null) {
      return Scaffold(
        appBar: AppBar(title: Text(isBook ? 'Scan book' : 'Scan')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_error!, textAlign: TextAlign.center),
          ),
        ),
      );
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || _popping) return;
        _popping = true;
        // Wait for the image stream to stop cleanly before disposing the
        // CameraController, otherwise CameraX can hold the analyzer surface
        // and skip live preview the next time the scanner opens.
        final navigator = Navigator.of(context);
        await _stopLiveDetection();
        if (mounted) navigator.pop();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: FutureBuilder<void>(
        future: _initFuture,
        builder: (context, snapshot) {
          if (_controller == null ||
              snapshot.connectionState != ConnectionState.done) {
            return const Center(
              child: CircularProgressIndicator(color: Colors.white),
            );
          }
          final controller = _controller!;
          final rawAspect = controller.value.aspectRatio;
          final previewAspect = rawAspect > 1 ? 1 / rawAspect : rawAspect;

          final guideWidth = _isHeldLandscape ? 0.92 : 0.86;
          final guideHeight = _isHeldLandscape ? 0.62 : 0.82;
          final liveQuad = _liveQuad;

          final hintText = liveQuad?.isStable == true
              ? 'Page locked — tap shutter'
              : liveQuad != null
                  ? 'Hold steady…'
                  : isBook
                      ? (_isHeldLandscape
                          ? 'Wide book mode — hold steady'
                          : 'Place open book on a plain surface')
                      : 'Align page inside the frame';

          return Column(
            children: [
              SafeArea(
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          hintText,
                          style: TextStyle(
                            color: liveQuad?.isStable == true
                                ? const Color(0xFF34D058)
                                : Colors.white70,
                            fontSize: 13,
                            fontWeight: liveQuad?.isStable == true
                                ? FontWeight.w600
                                : FontWeight.w400,
                          ),
                        ),
                      ),
                      AnimatedRotation(
                        turns: _uiTurns,
                        duration: const Duration(milliseconds: 220),
                        child: PopupMenuButton<FlashMode>(
                          tooltip: 'Flash: ${_flashLabel(_flashMode)}',
                          enabled: !_capturing && !_changingFlash,
                          onSelected: _setFlashMode,
                          icon: Icon(
                            _flashIcon(_flashMode),
                            color: Colors.white,
                          ),
                          color: Colors.black.withValues(alpha: 0.92),
                          itemBuilder: (context) => [
                            for (final mode in FlashMode.values)
                              PopupMenuItem<FlashMode>(
                                value: mode,
                                child: Row(
                                  children: [
                                    Icon(
                                      _flashIcon(mode),
                                      color: Colors.white,
                                    ),
                                    const SizedBox(width: 12),
                                    Text(
                                      _flashLabel(mode),
                                      style: const TextStyle(
                                        color: Colors.white,
                                      ),
                                    ),
                                    const Spacer(),
                                    if (_flashMode == mode)
                                      const Icon(
                                        Icons.check,
                                        color: Colors.white,
                                      ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: previewAspect,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapUp: (details) =>
                              _onTapToFocus(details, constraints),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              CameraPreview(controller),
                              if (liveQuad == null)
                                Center(
                                  child: AnimatedFractionallySizedBox(
                                    duration:
                                        const Duration(milliseconds: 220),
                                    widthFactor: guideWidth,
                                    heightFactor: guideHeight,
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        border: Border.all(
                                          color: Colors.white
                                              .withValues(alpha: 0.55),
                                          width: 2,
                                        ),
                                      ),
                                    ),
                                  ),
                                )
                              else
                                IgnorePointer(
                                  child: CustomPaint(
                                    painter: _LiveQuadPainter(liveQuad),
                                  ),
                                ),
                              if (_focusRingOffset != null)
                                Positioned(
                                  left: _focusRingOffset!.dx - 28,
                                  top: _focusRingOffset!.dy - 28,
                                  child: IgnorePointer(
                                    child: Container(
                                      width: 56,
                                      height: 56,
                                      decoration: BoxDecoration(
                                        border: Border.all(
                                          color: Colors.amberAccent,
                                          width: 2,
                                        ),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: GestureDetector(
                      onTap: _capturing ? null : _capture,
                      child: Container(
                        width: 72,
                        height: 72,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.white,
                          border: Border.all(
                            color: liveQuad?.isStable == true
                                ? const Color(0xFF34D058)
                                : Colors.white.withValues(alpha: 0.4),
                            width: 4,
                          ),
                        ),
                        child: _capturing
                            ? const Padding(
                                padding: EdgeInsets.all(20),
                                child: CircularProgressIndicator(
                                  strokeWidth: 3,
                                ),
                              )
                            : null,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
      ),
    );
  }
}

class _LiveQuadPainter extends CustomPainter {
  final NormalizedQuad quad;
  const _LiveQuadPainter(this.quad);

  @override
  void paint(Canvas canvas, Size size) {
    final pts = quad.corners
        .map((p) => Offset(p.x * size.width, p.y * size.height))
        .toList();
    if (pts.length != 4) return;

    final color =
        quad.isStable ? const Color(0xFF34D058) : const Color(0xFFFFB020);
    final fill = Paint()
      ..color = color.withValues(alpha: quad.isStable ? 0.18 : 0.10)
      ..style = PaintingStyle.fill;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeJoin = StrokeJoin.round;

    final path = Path()..addPolygon(pts, true);
    canvas.drawPath(path, fill);
    canvas.drawPath(path, stroke);

    final cornerPaint = Paint()..color = color;
    for (final pt in pts) {
      canvas.drawCircle(pt, max(4.0, size.width * 0.011), cornerPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _LiveQuadPainter oldDelegate) =>
      oldDelegate.quad != quad;
}

/// Utility used by later screens to load the raw bytes of a just-captured
/// frame for CV processing.
Future<List<int>> readCapturedBytes(String path) => File(path).readAsBytes();
