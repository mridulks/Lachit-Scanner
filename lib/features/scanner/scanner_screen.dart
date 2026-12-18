// Scanner screen: live camera preview, tap-to-capture, then run static
// (single-shot) edge detection on the captured frame before handing off
// to the corner-adjust screen.
//
// Keeps the app UI rock-solid in portrait (like native camera apps) while
// reading the camera plugin's hardware deviceOrientation stream so rotating
// the phone sideways for a two-page book spread smoothly rotates only the
// viewfinder icons, hint pill, and framing guide — never jarring OS screen
// rotation or misaligned shutter buttons.

import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
  CameraController? _controller;
  Future<void>? _initFuture;
  bool _capturing = false;
  bool _changingFlash = false;
  FlashMode _flashMode = FlashMode.auto;
  DeviceOrientation _deviceOrientation = DeviceOrientation.portraitUp;
  Offset? _focusRingOffset;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Keep the app chrome locked in portrait so rotating the phone sideways
    // for wide two-page spreads never flips or clips the shutter UI.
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
          imageFormatGroup: ImageFormatGroup.jpeg,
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
      } catch (_) {
        // Some cameras do not expose a flash; the preview remains usable.
      }
      try {
        await _controller!.setFocusMode(FocusMode.auto);
      } catch (_) {
        // Device does not allow explicit focus-mode selection.
      }
      try {
        await _controller!.setExposureMode(ExposureMode.auto);
      } catch (_) {
        // Device does not allow explicit exposure-mode selection.
      }
      try {
        await _controller!.unlockCaptureOrientation();
      } catch (_) {
        // Some platforms do not support unlocking capture orientation.
      }
      if (mounted) setState(() {});
    } catch (e) {
      setState(() => _error = 'Camera unavailable: $e');
    }
  }

  bool get _isHeldLandscape =>
      _deviceOrientation == DeviceOrientation.landscapeLeft ||
      _deviceOrientation == DeviceOrientation.landscapeRight;

  /// Turns (in 90° steps) to rotate icons and hint pill so they stay
  /// upright relative to how the user is holding the phone.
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
    } catch (_) {
      // Ignore on cameras that don't support manual focus/exposure points.
    }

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
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Capture failed: $e')));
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

    return Scaffold(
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
          // App stays locked to portrait, so preview box always uses the
          // portrait sensor ratio (1 / rawAspect when rawAspect > 1).
          final previewAspect = rawAspect > 1 ? 1 / rawAspect : rawAspect;

          final guideWidth = _isHeldLandscape ? 0.92 : 0.86;
          final guideHeight = _isHeldLandscape ? 0.62 : 0.82;

          return Column(
            children: [
              // Clean top bar for hint + flash so nothing ever sits on top
              // of the book pages.
              SafeArea(
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: isBook
                            ? Text(
                                _isHeldLandscape
                                    ? 'Wide book mode — hold steady'
                                    : 'Place open book on a plain surface',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 13,
                                ),
                              )
                            : const SizedBox.shrink(),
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
                              Center(
                                child: AnimatedFractionallySizedBox(
                                  duration: const Duration(milliseconds: 220),
                                  widthFactor: guideWidth,
                                  heightFactor: guideHeight,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      border: Border.all(
                                        color: Colors.white
                                            .withValues(alpha: 0.65),
                                        width: 2,
                                      ),
                                    ),
                                  ),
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
                            color: Colors.white.withValues(alpha: 0.4),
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
    );
  }
}

/// Utility used by later screens to load the raw bytes of a just-captured
/// frame for CV processing.
Future<List<int>> readCapturedBytes(String path) => File(path).readAsBytes();
