# Lachit Scanner — V4

Free, 100% offline, no-watermark, no-account document and book scanner built with Flutter for Android and iOS. Everything is processed and stored locally on device — the app never requests `INTERNET` permission or uses cloud services.

## Features

- **Document & Book Scanning**
  - **Live Preview Border Tracking (V4)**: offline, vFlat-style live detected border overlay on the camera preview (`LiveQuadDetector` + `QuadSmoother`) using downsampled YUV420/BGRA8888 frames, multi-frame EMA smoothing, and an amber (`Hold steady…`) → green (`Page locked — tap shutter`) lock indicator before capture.
  - **Multi-Cue Border Detection (V4)**: combines CLAHE Canny, LAB chroma Canny, Otsu binary close, a center-sampled chroma-weighted LAB paper color-distance mask (**Cue 4**), and a pure-Dart edge-projection + fitted-line intersection fallback (**Cue 5**) for broken or finger-occluded edges.
  - **Document Mode**: single-page capture with 8-handle manual corner/edge adjustment (`CornerAdjustScreen`).
  - **Book Mode**: single-page and two-page spread scanning with portrait-locked UI and automatic viewfinder orientation cue rotation.
  - **Two-Page Book Splitting**: single-pass direct half-page warping from the raw photo (`BookProcessor.splitQuadsInSource`) processed in parallel across background isolates with draggable gutter guides.
  - **Camera Controls**: `ResolutionPreset.max` (with fallback to `veryHigh`), auto focus/exposure, tap-to-focus indicator, flash toggle, and resilient CameraX stream lifecycle handling across **Back** / **Retake** transitions.
- **Image Enhancement & Cleanup**
  - **Color / Grayscale / B&W Modes**: cubic perspective warp (`INTER_CUBIC` + `BORDER_REPLICATE`), CIE LAB illumination/shadow flattening, CLAHE grayscale polish, adaptive B&W thresholding, and crisp unsharp masking.
  - **Non-Destructive Editing & Real Preview**: `ImageEnhancementScreen` saves an untouched `_orig` backup copy alongside each page, renders a debounced downscaled OpenCV preview as you adjust sliders or modes, and includes a **Reset** button.
  - **Finger Removal**: relative-to-paper YCrCb margin detection with widened dilation and feathered paper-color blending to clear fingers and their contact-shadow halo.
  - **Spine Curve Dewarping (On-Demand)**: horizontal ribbon baseline quadratic dewarping available from both the full-page viewer and **Enhance page**.
  - **Erase to Paper Brush**: manual touch-up screen (`EraseBrushScreen`) that auto-samples the page's natural paper color (plus an eyedropper **Pick paper** tool, brush size slider, Undo, and Clear all) to cover leftover marks or smudges.
- **Performance**
  - All heavy OpenCV operations run off the UI thread in background isolates through `CvRunner` (`Isolate.run()`).
- **Library, Viewer & Export**
  - Local Hive storage (`StorageService`) with document renaming, batch selection, multi-page reordering, rotation, retake/replace, crop, and markup.
  - **Full-Page Viewer**: horizontal swipe (`PageView`) across all pages with zoom-aware scroll locking and a bottom action bar for Enhance, Dewarp, Crop, Markup, and Share.
  - **Statistics**: accessible from the Home screen 3-dot menu (below *Tips for better scanning*), showing books scanned, documents scanned, and total pages.
  - **Export**: single- or multi-page PDF and JPEG export (`ExportQuality.balanced` / `small` / `best`), including **Uniform (match book size)** PDF sizing (`PdfPageSizing.uniform`), and native share sheet support.

## Building & Running

```bash
flutter pub get
flutter analyze
flutter run
```

For a debug APK:

```bash
flutter build apk --debug
```

### Dependencies & Compatibility Notes

Packages are intentionally pinned on compatible major versions (`opencv_dart: ^1.4.5`, `dartcv4: 1.1.8`, `camera: ^0.11.0+2`, `flutter_riverpod: ^2.5.1`, `hive: ^2.2.3`, `share_plus: ^10.1.2`, `gal: ^2.3.3`). Avoid upgrading major versions without migrating the corresponding API calls.

- **Android**: `android/build.gradle.kts` sets `compileSdkVersion(36)` across subprojects and adds `androidx.concurrent:concurrent-futures:1.2.0` to `:camera_android_camerax`.
- **iOS**: `ios/Runner/Info.plist` includes `NSCameraUsageDescription` and uses the display name `Lachit Scanner`.
- **No `INTERNET` permission**: deliberately omitted from `AndroidManifest.xml` to preserve strict offline privacy.

## Project Layout

```text
lib/
 ├─ core/
 │   ├─ cv/        # cv_runner, live_quad_detector, edge_detector,
 │   │             # book_detector, book_processor, gutter_detector,
 │   │             # finger_remover, page_dewarp, warp
 │   ├─ export/    # pdf_builder, image_export
 │   ├─ storage/   # storage_service (Hive + local files + _orig backups)
 │   ├─ providers.dart
 │   └─ scan_kind.dart
 ├─ features/
 │   ├─ home/            # Library list, 3-dot menu, Statistics dialog
 │   ├─ scanner/         # Camera preview, live quad overlay, tap-to-focus
 │   ├─ corner_adjust/   # 8-handle quad & gutter guide editor
 │   ├─ gutter_adjust/   # Post-flatten gutter review & 180° flip
 │   ├─ document_editor/ # Page list, swipe viewer, enhance, erase brush, crop, markup
 │   └─ export/          # PDF (match/uniform/A4/Letter) & JPEG export screen
 ├─ models/        # ScanDocument, ScanPage & Hive adapters
 └─ main.dart
```
