import 'package:flutter/material.dart';

import '../models.dart';
import '../theme/tokens.dart';
import 'photo_art.dart';
import 'controls.dart' show Dot;

/// A desktop thumbnail and its filename share one selection and hit target.
class DesktopThumbnail extends StatelessWidget {
  const DesktopThumbnail({super.key, required this.photo, required this.selected, required this.onTap, this.onOpen});
  final Photo photo;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      selected: selected,
      label: photo.edit.isAdjusted ? '${photo.name}，已调整' : photo.name,
      child: InkWell(
        onTap: onTap,
        onDoubleTap: onOpen,
        child: Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: selected ? c.accent : Colors.transparent, width: 2),
            color: selected ? c.accentSoft : null,
          ),
          child: Column(
            children: [
              Expanded(
                child: SizedBox.expand(child: ClipRect(child: PhotoArt(photo, cacheWidth: 400))),
              ),
              const SizedBox(height: 3),
              Row(
                children: [
                  if (photo.edit.isAdjusted)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Dot(c.accent, size: 6),
                    ),
                  Expanded(
                    child: Text(photo.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.small(c.text)),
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

class ThumbnailSize extends StatelessWidget {
  const ThumbnailSize({super.key, required this.value, required this.onChanged});
  final double value;
  final ValueChanged<double> onChanged;
  @override
  Widget build(BuildContext context) => Tooltip(
    message: '缩略图大小',
    child: SizedBox(
      width: 104,
      child: Slider(value: value, onChanged: onChanged, semanticFormatterCallback: (v) => '${(v * 100).round()}%'),
    ),
  );
}
