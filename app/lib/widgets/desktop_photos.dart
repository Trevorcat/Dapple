import 'package:flutter/material.dart';

import '../models.dart';import '../camera/receiver/ftp_backend.dart';
import '../theme/tokens.dart';
import 'photo_art.dart';
import 'controls.dart' show ChangedDot;

/// A desktop thumbnail and its filename share one selection and hit target.
class DesktopThumbnail extends StatelessWidget {
  const DesktopThumbnail({super.key, required this.photo, required this.selected, required this.onTap, this.onOpen, this.transfer});
  final Photo photo;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onOpen;
  final FtpEvent? transfer;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      selected: selected,
      label: photo.edit.isAdjusted ? '${photo.name}，已调整' : photo.name,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onDoubleTap: onOpen,
        // the chosen thumbnail sits in a groove with a tertiary-glaze ring (on / in effect), not a blue frame
        child: Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(MatRadii.chip),
            border: Border.all(color: selected ? c.glaze.on.b : Colors.transparent, width: 2),
            color: selected ? c.ceramic.wellTop : null,
          ),
          child: transfer != null ? _ReceivingTile(transfer!) : Column(
            children: [
              Expanded(
                child: SizedBox.expand(child: ClipRRect(borderRadius: BorderRadius.circular(MatRadii.thumb), child: PhotoArt(photo, cacheWidth: 400))),
              ),
              const SizedBox(height: 3),
              Row(
                children: [
                  if (photo.edit.isAdjusted)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: ChangedDot(size: 6),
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

class _ReceivingTile extends StatelessWidget {
  const _ReceivingTile(this.transfer);
  final FtpEvent transfer;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return ColoredBox(
      color: c.surfaceHi,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          SizedBox.square(
            dimension: 26,
            child: CircularProgressIndicator(value: transfer.fraction, strokeWidth: 3, color: c.accent, backgroundColor: c.track, semanticsLabel: '正在接收'),
          ),
          const SizedBox(height: 6),
          Text(transfer.filename, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.small(c.text)),
          if (transfer.folder case final folder?) Text(folder, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.cap(c.text2)),
        ]),
      ),
    );
  }
}

/// The desktop library's thumbnail-size slider: a small control, so it is the platform slider dressed in the material's colours (a well
/// track, the tertiary glaze for the filled part, a white ceramic knob) rather than the labelled row of [DSlider].
class ThumbnailSize extends StatelessWidget {
  const ThumbnailSize({super.key, required this.value, required this.onChanged});
  final double value;
  final ValueChanged<double> onChanged;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Tooltip(
      message: '缩略图大小',
      child: SizedBox(
        width: 104,
        child: SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 8,
            activeTrackColor: c.glaze.on.stops[1],
            inactiveTrackColor: c.ceramic.wellTop,
            thumbColor: c.ceramic.raisedTop,
            overlayColor: c.glaze.on.stops[1].withValues(alpha: .15),
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 11, elevation: 2, pressedElevation: 2),
          ),
          child: Slider(value: value, onChanged: onChanged, semanticFormatterCallback: (v) => '${(v * 100).round()}%'),
        ),
      ),
    );
  }
}
