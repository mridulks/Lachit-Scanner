import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../core/cv/cv_runner.dart';
import '../../core/storage/storage_service.dart';
import '../../models/page.dart';
import 'erase_brush_screen.dart';

class ImageEnhancementScreen extends StatefulWidget {
  final ScanPage page;

  const ImageEnhancementScreen({super.key, required this.page});

  @override
  State<ImageEnhancementScreen> createState() => _ImageEnhancementScreenState();
}

class _ImageEnhancementScreenState extends State<ImageEnhancementScreen> {
  static const _previewMaxDim = 720;
  static const _previewJpegQuality = 80;
  static const _previewDebounce = Duration(milliseconds: 180);

  /// Untouched pre-enhancement source (loaded from `_orig` backup if present,
  /// otherwise from `widget.page.imagePath`).
  Uint8List? _origBytes;

  /// Base image that slider/color-mode adjustments are applied onto.
  /// Starts equal to [_origBytes] and is updated when the user runs
  /// "Remove fingers" or "Flatten curve".
  Uint8List? _workingBaseBytes;

  /// Downscaled OpenCV preview bytes matching the current sliders/mode.
  Uint8List? _previewBytes;

  late ColorMode _colorMode;
  double _brightness = 0;
  double _contrast = 1;
  double _shadowRemoval = 0;
  double _sharpness = 0;

  bool _saving = false;
  bool _applyingTool = false;
  bool _updatingPreview = false;
  bool _hasBackup = false;

  Timer? _debounceTimer;
  int _previewGen = 0;

  String get _backupPath =>
      StorageService.originalPathFor(widget.page.imagePath);

  @override
  void initState() {
    super.initState();
    _colorMode = widget.page.colorMode;
    _load();
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    super.dispose();
  }

  bool get _isIdentity =>
      _colorMode == ColorMode.color &&
      _brightness == 0 &&
      _contrast == 1 &&
      _shadowRemoval == 0 &&
      _sharpness == 0;

  Future<void> _load() async {
    final backupFile = File(_backupPath);
    final hasBackup = await backupFile.exists();
    final sourceFile = hasBackup ? backupFile : File(widget.page.imagePath);
    final sourceBytes = await sourceFile.readAsBytes();
    final currentBytes = hasBackup
        ? await File(widget.page.imagePath).readAsBytes()
        : sourceBytes;
    if (!mounted) return;
    setState(() {
      _hasBackup = hasBackup;
      _origBytes = sourceBytes;
      _workingBaseBytes = sourceBytes;
      _previewBytes = currentBytes;
    });
    // Render a fresh downscaled preview only if the user wasn't already
    // looking at the saved file, or keep current saved pixels until adjusted.
  }

  void _schedulePreview({bool immediate = false}) {
    _debounceTimer?.cancel();
    if (_workingBaseBytes == null) return;

    if (immediate) {
      _renderPreview();
    } else {
      _debounceTimer = Timer(_previewDebounce, _renderPreview);
    }
  }

  Future<void> _renderPreview() async {
    final base = _workingBaseBytes;
    if (base == null || !mounted) return;
    final gen = ++_previewGen;

    if (_isIdentity) {
      setState(() {
        _previewBytes = base;
        _updatingPreview = false;
      });
      return;
    }

    setState(() => _updatingPreview = true);
    try {
      final bytes = await CvRunner.adjustPage(
        imageBytes: base,
        colorMode: _colorMode,
        brightness: _brightness,
        contrast: _contrast,
        shadowRemoval: _shadowRemoval,
        sharpness: _sharpness,
        previewMaxDim: _previewMaxDim,
        jpegQuality: _previewJpegQuality,
      );
      if (!mounted || gen != _previewGen) return;
      setState(() {
        _previewBytes = bytes;
        _updatingPreview = false;
      });
    } catch (_) {
      if (!mounted || gen != _previewGen) return;
      setState(() => _updatingPreview = false);
    }
  }

  Future<void> _runFingerRemoval() async {
    final base = _workingBaseBytes;
    if (base == null || _saving || _applyingTool) return;
    setState(() => _applyingTool = true);
    try {
      final res = await CvRunner.removeFingers(base);
      if (!mounted) return;
      if (res.removedRegions > 0) {
        setState(() {
          _workingBaseBytes = res.jpegBytes;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Removed ${res.removedRegions} edge region(s). Tap Save to keep.',
            ),
          ),
        );
        await _renderPreview();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No fingers detected along the page margins.'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Finger removal failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _applyingTool = false);
    }
  }

  Future<void> _runDewarp() async {
    final base = _workingBaseBytes;
    if (base == null || _saving || _applyingTool) return;
    setState(() => _applyingTool = true);
    try {
      final res = await CvRunner.dewarpPage(base);
      if (!mounted) return;
      if (res.applied) {
        setState(() {
          _workingBaseBytes = res.jpegBytes;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Flattened curved text lines. Tap Save to keep.'),
          ),
        );
        await _renderPreview();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Page already looks flat — no curve correction needed.'),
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
      if (mounted) setState(() => _applyingTool = false);
    }
  }

  Future<void> _openEraseBrush() async {
    final base = _workingBaseBytes;
    if (base == null || _saving || _applyingTool) return;
    final edited = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(
        builder: (_) => EraseBrushScreen(imageBytes: base),
      ),
    );
    if (edited == null || !mounted) return;
    setState(() {
      _workingBaseBytes = edited;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Brush edits applied. Tap Save to keep.'),
      ),
    );
    await _renderPreview();
  }

  void _resetToOriginal() {
    final orig = _origBytes;
    if (orig == null || _saving || _applyingTool) return;
    setState(() {
      _workingBaseBytes = orig;
      _colorMode = ColorMode.color;
      _brightness = 0;
      _contrast = 1;
      _shadowRemoval = 0;
      _sharpness = 0;
      _previewBytes = orig;
    });
    _debounceTimer?.cancel();
    _previewGen++;
    if (_updatingPreview) setState(() => _updatingPreview = false);
  }

  void _preset(String name) {
    setState(() {
      switch (name) {
        case 'Original':
          _colorMode = ColorMode.color;
          _brightness = 0;
          _contrast = 1;
          _shadowRemoval = 0;
          _sharpness = 0;
        case 'Clean':
          _colorMode = ColorMode.grayscale;
          _brightness = 35;
          _contrast = 1.3;
          _shadowRemoval = 0.35;
          _sharpness = 1.0;
        case 'Text':
          _colorMode = ColorMode.bw;
          _brightness = 35;
          _contrast = 1.3;
          _shadowRemoval = 0.4;
          _sharpness = 1.0;
      }
    });
    _schedulePreview(immediate: true);
  }

  Future<void> _save() async {
    final base = _workingBaseBytes;
    final orig = _origBytes;
    if (base == null || orig == null || _saving) return;
    setState(() => _saving = true);
    _debounceTimer?.cancel();
    try {
      // Preserve the untouched pre-enhancement image once so subsequent
      // visits to Enhance never stack lossy JPEG round-trips.
      final backupFile = File(_backupPath);
      if (!await backupFile.exists()) {
        await backupFile.writeAsBytes(orig);
      }

      final resultBytes = _isIdentity
          ? base
          : await CvRunner.adjustPage(
              imageBytes: base,
              colorMode: _colorMode,
              brightness: _brightness,
              contrast: _contrast,
              shadowRemoval: _shadowRemoval,
              sharpness: _sharpness,
            );
      await File(widget.page.imagePath).writeAsBytes(resultBytes);
      widget.page.colorMode = _colorMode;
      await widget.page.save();
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Enhancement failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final previewBytes = _previewBytes;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Enhance page'),
        actions: [
          if (_hasBackup || !_isIdentity || _workingBaseBytes != _origBytes)
            TextButton(
              onPressed: _saving || _applyingTool ? null : _resetToOriginal,
              child: const Text('Reset'),
            ),
          TextButton(
            onPressed: _saving || _applyingTool ? null : _save,
            child: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Save'),
          ),
        ],
      ),
      body: previewBytes == null
          ? const Center(child: CircularProgressIndicator())
          : Scrollbar(
              thumbVisibility: true,
              child: ListView(
                padding: EdgeInsets.fromLTRB(
                  16,
                  16,
                  16,
                  32 + MediaQuery.viewPaddingOf(context).bottom,
                ),
                children: [
                  AspectRatio(
                    aspectRatio: 0.72,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.memory(
                              previewBytes,
                              fit: BoxFit.contain,
                              gaplessPlayback: true,
                            ),
                            if (_updatingPreview || _applyingTool)
                              const Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                child: LinearProgressIndicator(minHeight: 3),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text('Cleanup tools',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _applyingTool ? null : _runFingerRemoval,
                        icon: const Icon(Icons.auto_fix_high, size: 18),
                        label: const Text('Remove fingers'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _applyingTool ? null : _runDewarp,
                        icon: const Icon(Icons.straighten, size: 18),
                        label: const Text('Flatten curve'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _applyingTool ? null : _openEraseBrush,
                        icon: const Icon(Icons.cleaning_services, size: 18),
                        label: const Text('Erase brush'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Text('Presets',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final preset in ['Original', 'Clean', 'Text'])
                        OutlinedButton(
                          onPressed: _applyingTool ? null : () => _preset(preset),
                          child: Text(preset),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Preview uses real OpenCV processing. Edits are non-destructive — Reset restores the untouched page.',
                    style: TextStyle(
                      fontStyle: FontStyle.italic,
                      color: Colors.black54,
                    ),
                  ),
                  const SizedBox(height: 18),
                  SegmentedButton<ColorMode>(
                    style: ButtonStyle(
                      side: WidgetStateProperty.resolveWith((states) {
                        return BorderSide(
                          color: Theme.of(context).colorScheme.outline,
                        );
                      }),
                      foregroundColor:
                          WidgetStateProperty.resolveWith((states) {
                        if (states.contains(WidgetState.selected)) {
                          return Theme.of(context)
                              .colorScheme
                              .onSecondaryContainer;
                        }
                        return Theme.of(context).colorScheme.onSurface;
                      }),
                      iconColor: WidgetStateProperty.resolveWith((states) {
                        if (states.contains(WidgetState.selected)) {
                          return Theme.of(context)
                              .colorScheme
                              .onSecondaryContainer;
                        }
                        return Theme.of(context).colorScheme.onSurface;
                      }),
                      textStyle: WidgetStateProperty.resolveWith((states) {
                        if (states.contains(WidgetState.selected)) {
                          return const TextStyle(fontWeight: FontWeight.w600);
                        }
                        return const TextStyle(fontWeight: FontWeight.w400);
                      }),
                    ),
                    segments: const [
                      ButtonSegment(
                          value: ColorMode.color, label: Text('Color')),
                      ButtonSegment(
                        value: ColorMode.grayscale,
                        label: Text('Gray', maxLines: 1, softWrap: false),
                      ),
                      ButtonSegment(value: ColorMode.bw, label: Text('B&W')),
                    ],
                    selected: {_colorMode},
                    onSelectionChanged: (value) {
                      final mode = value.first;
                      setState(() {
                        _colorMode = mode;
                        if (mode == ColorMode.bw) {
                          _brightness = 35;
                          _contrast = 1.3;
                          _shadowRemoval = 0.4;
                          _sharpness = 1.0;
                        } else if (mode == ColorMode.color) {
                          _brightness = 0;
                          _contrast = 1;
                          _shadowRemoval = 0;
                          _sharpness = 0;
                        }
                      });
                      _schedulePreview(immediate: true);
                    },
                  ),
                  const SizedBox(height: 14),
                  _slider(
                    'Brightness',
                    _brightness,
                    -40,
                    40,
                    (value) {
                      setState(() => _brightness = value);
                      _schedulePreview();
                    },
                  ),
                  _slider(
                    'Contrast',
                    _contrast,
                    0.7,
                    1.5,
                    (value) {
                      setState(() => _contrast = value);
                      _schedulePreview();
                    },
                  ),
                  _slider(
                    'Shadow removal',
                    _shadowRemoval,
                    0,
                    1,
                    (value) {
                      setState(() => _shadowRemoval = value);
                      _schedulePreview();
                    },
                  ),
                  _slider(
                    'Sharpness',
                    _sharpness,
                    0,
                    1,
                    (value) {
                      setState(() => _sharpness = value);
                      _schedulePreview();
                    },
                  ),
                ],
              ),
            ),
    );
  }

  Widget _slider(
    String label,
    double value,
    double min,
    double max,
    ValueChanged<double> onChanged,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label),
            Text(value.toStringAsFixed(2)),
          ],
        ),
        Slider(value: value, min: min, max: max, onChanged: onChanged),
      ],
    );
  }
}
