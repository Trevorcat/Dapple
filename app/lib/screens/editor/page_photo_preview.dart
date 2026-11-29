import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../models.dart';
import '../../services/session_cache.dart' show imageFromRgba;
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/photo_art.dart';

/// A retained neighbor preview. File/ImageCache or embedded JPEG work starts once per source, never per drag tick.
class PagePhotoPreview extends StatefulWidget {
  const PagePhotoPreview({
    super.key,
    required this.app,
    required this.photo,
    required this.aspect,
    this.onReady,
  });
  final AppState app;
  final Photo photo;
  final double aspect;
  /// Borrowed image; callers retaining it after this widget is disposed must clone it.
  final ValueChanged<ui.Image>? onReady;
  @override
  State<PagePhotoPreview> createState() => _PagePhotoPreviewState();
}

class _PagePhotoPreviewState extends State<PagePhotoPreview> {
  ui.Image? image;
  bool failedFile = false;
  int generation = 0;
  ImageStream? fileStream;
  ImageStreamListener? fileListener;
  String get source => '${widget.photo.id}|${widget.photo.previewPath}';
  late String loadedSource = source;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PagePhotoPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (loadedSource != source) {
      generation++;
      _stopFile();
      image?.dispose();
      image = null;
      failedFile = false;
      loadedSource = source;
      _load();
    }
  }

  void _load() {
    final path = widget.photo.previewPath;
    if (path == null) { unawaited(_embedded()); return; }
    final gen = ++generation;
    final stream = ResizeImage.resizeIfNeeded(400, null, FileImage(File(path))).resolve(ImageConfiguration.empty);
    fileStream = stream;
    fileListener = ImageStreamListener((info, _) {
      if (!mounted || gen != generation) { info.dispose(); return; }
      final decoded = info.image.clone();
      info.dispose();
      setState(() { image?.dispose(); image = decoded; });
      widget.onReady?.call(decoded);
    }, onError: (Object _, StackTrace? _) { if (mounted && gen == generation) _missing(); });
    stream.addListener(fileListener!);
  }

  void _stopFile() {
    final listener = fileListener;
    if (listener != null) fileStream?.removeListener(listener);
    fileStream = null;
    fileListener = null;
  }

  Future<void> _embedded() async {
    if (widget.app.isDemo || !widget.photo.isRaw) return;
    final gen = ++generation;
    try {
      final pixels = await widget.app.sessions.preview(widget.photo);
      if (pixels == null || !mounted || gen != generation) return;
      final decoded = await imageFromRgba(pixels);
      if (!mounted || gen != generation) {
        decoded.dispose();
        return;
      }
      setState(() => image = decoded);
      widget.onReady?.call(decoded);
    } catch (_) {
      /* An unavailable neighbor remains a quiet placeholder, never a failed paging operation. */
    }
  }

  void _missing() {
    if (!mounted || failedFile) return;
    setState(() => failedFile = true);
    unawaited(_embedded());
  }

  @override
  void dispose() {
    generation++;
    _stopFile();
    image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Center(
    child: AspectRatio(
      aspectRatio: widget.aspect,
      child: Semantics(
        key: ValueKey('page-preview-${widget.photo.id}'),
        label: widget.photo.title,
        child: image != null
            ? RawImage(image: image, fit: BoxFit.contain)
            : failedFile
            ? ColoredBox(color: context.c.placeholder)
            : PhotoArt(
                widget.photo,
                demoEdit: widget.photo.demo == null
                    ? null
                    : DemoEdit.of(widget.app, widget.photo),
                cacheWidth: 400, // Same ImageCache entry as the editor's immediate file placeholder.
                fit: BoxFit.contain,
                onMissing: _missing,
              ),
      ),
    ),
  );
}
