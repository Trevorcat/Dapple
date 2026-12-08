import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../camera/core/camera_settings.dart';
import '../../models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/brush.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/glaze.dart';
import '../../widgets/material/paper.dart';
import '../../widgets/photo_art.dart';

/// One item of the parameter dock: a setting as the camera reports it.
class DockEntry {
  const DockEntry(this.setting, {required this.settable, this.pending = false});
  final CameraSetting setting;

  /// The camera accepts a new value now (and the driver can write it).
  final bool settable;

  /// A write is in flight.
  final bool pending;
}

/// A ceramic capsule of parameter items (selection.md): the items sit in a well and one raised block marks the open one (value over
/// label). Horizontal, the block slides with the brush curve (370 ms + 60 ms per cell, dry-brush trail); in the side column it fades in
/// behind the item. An item that cannot be set stays at 38 %.
class ParamDock extends StatelessWidget {
  const ParamDock({
    super.key,
    required this.entries,
    required this.selected,
    required this.onTap,
    this.vertical = false,
    this.compact = false,
  });
  final List<DockEntry> entries;
  final SettingKey? selected;
  final ValueChanged<SettingKey> onTap;
  final bool vertical;

  /// Item height 52 instead of 56 (short landscape).
  final bool compact;

  static const double _pad = 4;

  @override
  Widget build(BuildContext context) {
    final idx = entries.indexWhere((e) => e.setting.key == selected);
    final items = [
      for (var i = 0; i < entries.length; i++)
        _DockItem(
          entries[i],
          on: i == idx,
          onTap: () => onTap(entries[i].setting.key),
          vertical: vertical,
          compact: compact,
        ),
    ];
    final outer = vertical ? MatRadii.dock : 30.0;
    final wellR = outer - _pad;
    return CeramicSurface(
      radius: outer,
      overChild: false,
      padding: const EdgeInsets.all(_pad),
      child: CeramicWell(
        radius: wellR,
        overChild: false,
        child: vertical
            ? Column(mainAxisSize: MainAxisSize.min, children: items)
            : Stack(children: [
                Positioned.fill(
                  child: AnimatedOpacity(
                    opacity: idx < 0 ? 0 : 1,
                    duration: const Duration(milliseconds: 150),
                    child: BrushIndicator(key: const ValueKey('param-indicator'), count: entries.length, index: idx < 0 ? 0 : idx, radius: wellR - 3),
                  ),
                ),
                Row(children: [for (final i in items) Expanded(child: i)]),
              ]),
      ),
    );
  }
}

class _DockItem extends StatelessWidget {
  const _DockItem(this.entry, {required this.on, required this.onTap, required this.vertical, required this.compact});
  final DockEntry entry;
  final bool on, vertical, compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final s = entry.setting;
    return Semantics(
      button: true,
      selected: on,
      enabled: entry.settable,
      label: '${s.label} ${s.value}${entry.settable ? '' : '，不可更改'}',
      excludeSemantics: true,
      child: GestureDetector(
        key: ValueKey('dock-${s.key.name}'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Opacity(
          opacity: entry.settable ? 1 : .38,
          child: Stack(children: [
            // vertical: the raised block of the open item (horizontal: the sliding indicator of the dock)
            if (vertical)
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: AnimatedOpacity(opacity: on ? 1 : 0, duration: const Duration(milliseconds: 150), child: CeramicRaised(radius: MatRadii.dock - 4 - 3)),
                ),
              ),
            Container(
              constraints: BoxConstraints(minHeight: compact ? 52 : 56, minWidth: vertical ? 72 : 48),
              padding: const EdgeInsets.symmetric(horizontal: Sp.xs, vertical: Sp.xs),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      s.value.isEmpty ? '--' : s.value,
                      maxLines: 1,
                      style: T.body(c.text, w: on ? FontWeight.w600 : FontWeight.w500, tabular: true),
                    ),
                  ),
                  Text(
                    s.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: T.cap(on ? c.text : c.text2, w: on ? FontWeight.w600 : FontWeight.w400),
                  ),
                ],
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The ruler for one setting: the camera's own values, centre = current,
/// snapping with a tick per step, applied when it settles.
class ValueStrip extends StatefulWidget {
  const ValueStrip({super.key, required this.setting, required this.onPick, this.pending = false, this.vertical = false});
  final CameraSetting setting;

  /// A vertical ruler for the side column of a short landscape screen.
  final bool vertical;
  final ValueChanged<int> onPick;
  final bool pending;

  @override
  State<ValueStrip> createState() => _ValueStripState();
}

class _ValueStripState extends State<ValueStrip> {
  PageController? _ctl;
  double _width = 0;
  int _page = 0;
  bool _dragging = false;

  int get _current => widget.setting.currentIndex < 0 ? 0 : widget.setting.currentIndex;

  @override
  void didUpdateWidget(ValueStrip old) {
    super.didUpdateWidget(old);
    // The camera's confirmed value wins when the strip is at rest.
    final ctl = _ctl;
    if (!_dragging && ctl != null && ctl.hasClients && _page != _current) {
      _page = _current;
      ctl.animateToPage(_current, duration: MatMotion.knob, curve: MatMotion.brush);
    }
  }

  @override
  void dispose() {
    _ctl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final s = widget.setting;
    return SizedBox(
      key: ValueKey('strip-${s.key.name}'),
      height: widget.vertical ? null : 56,
      width: widget.vertical ? 64 : null,
      child: LayoutBuilder(
        builder: (context, box) {
          final itemW = widget.vertical ? 48.0 : 72.0;
          final extent = widget.vertical ? box.maxHeight : box.maxWidth;
          if (_ctl == null || _width != extent) {
            _ctl?.dispose();
            _width = extent;
            _page = _current;
            _ctl = PageController(
              initialPage: _current,
              viewportFraction: (itemW / extent).clamp(.1, 1.0),
            );
          }
          return Stack(
            alignment: Alignment.center,
            children: [
              // the ruler is a well; the current value sits on one raised block in the middle (selection.md)
              Positioned.fill(child: CeramicWell(radius: 20, moves: false, overChild: false)),
              SizedBox(
                width: widget.vertical ? 56 : itemW - 8,
                height: widget.vertical ? itemW - 8 : 40,
                child: const IgnorePointer(child: CeramicRaised(radius: 15)),
              ),
              NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (n is ScrollStartNotification) _dragging = true;
                  if (n is ScrollEndNotification) {
                    _dragging = false;
                    final p = (_ctl!.page ?? _page.toDouble()).round();
                    if (p != _current && !widget.pending) widget.onPick(s.options[p].raw);
                  }
                  return false;
                },
                child: PageView.builder(
                  controller: _ctl,
                  scrollDirection: widget.vertical ? Axis.vertical : Axis.horizontal,
                  itemCount: s.options.length,
                  onPageChanged: (i) {
                    _page = i;
                    HapticFeedback.selectionClick();
                    setState(() {});
                  },
                  itemBuilder: (context, i) => Center(
                    child: Text(
                      s.options[i].text,
                      maxLines: 1,
                      style: T.body(i == _page ? c.text : c.text2, w: i == _page ? FontWeight.w600 : FontWeight.w500, tabular: true),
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

/// A quiet one-line hint where the strip would be (a setting that cannot be set): information, so on paper.
class StripHint extends StatelessWidget {
  const StripHint(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => SizedBox(
    height: 56,
    child: Center(
      child: PaperSurface(
        padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.s),
        child: Text(text, maxLines: 2, textAlign: TextAlign.center, style: T.small(context.c.paperText)),
      ),
    ),
  );
}

/// The camera's shutter button: touch down half-presses, lifting on it shoots,
/// lifting away from it releases without a shot (a camera without a half press
/// shoots on lift only).
class ShutterButton extends StatelessWidget {
  const ShutterButton({
    super.key,
    required this.halfPressed,
    required this.busy,
    required this.enabled,
    required this.onDown,
    required this.onUp,
    required this.onCancel,
    this.recording,
  });
  final bool halfPressed, busy, enabled;
  final VoidCallback onDown, onUp, onCancel;

  /// Non-null in movie mode: the button starts or stops a recording.
  final bool? recording;

  static const size = 72.0;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final movie = recording != null;
    final inner = movie
        ? (recording! ? 28.0 : 52.0)
        : halfPressed
        ? 48.0
        : busy
        ? 40.0
        : 56.0;
    return Semantics(
      button: true,
      enabled: enabled,
      label: movie ? (recording! ? '停止录像' : '开始录像') : '快门',
      excludeSemantics: true,
      child: Listener(
        key: const ValueKey('shutter'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: enabled ? (_) => onDown() : null,
        onPointerUp: enabled
            ? (e) {
                final inside = e.localPosition.dx >= -8 &&
                    e.localPosition.dy >= -8 &&
                    e.localPosition.dx <= size + 8 &&
                    e.localPosition.dy <= size + 8;
                inside ? onUp() : onCancel();
              }
            : null,
        onPointerCancel: enabled ? (_) => onCancel() : null,
        child: Opacity(
          opacity: enabled ? 1 : .38,
          // a ceramic disc with the primary glaze in it (the one main action of the page); movie mode shows the fixed red of a recording
          child: SizedBox(
            width: size,
            height: size,
            child: Stack(alignment: Alignment.center, children: [
              const Positioned.fill(child: CeramicSurface(radius: size / 2, smooth: false)),
              AnimatedContainer(
                duration: Mo.small,
                width: inner,
                height: inner,
                child: movie
                    ? DecoratedBox(decoration: BoxDecoration(color: Fx.disconnected, borderRadius: BorderRadius.circular(recording! ? 8 : 40)))
                    : GlazeFill(tones: c.glaze.action, radius: inner / 2, smooth: false, button: true, press: halfPressed ? 1 : 0),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The newest photo that arrived from the camera: arriving shows progress, a
/// finished one opens in the editor.
final _none = ChangeNotifier();

class RecentThumb extends StatelessWidget {
  const RecentThumb({super.key, required this.app, required this.onOpen, required this.onLibrary});
  final AppState? app;
  final ValueChanged<Photo> onOpen;

  /// No photo has arrived yet: the slot leads to the library instead.
  final VoidCallback onLibrary;

  @override
  Widget build(BuildContext context) {
    final a = app;
    return ListenableBuilder(
      listenable: a ?? _none,
      builder: (context, _) {
        final received = a == null ? <Photo>[] : a.photos.where((p) => p.id.startsWith('ftp:')).toList()
          ..sort((l, r) => r.addedMs.compareTo(l.addedMs));
        final c = context.c;
        if (received.isEmpty) {
          return Semantics(
            button: true,
            label: '照片',
            excludeSemantics: true,
            child: GestureDetector(
              key: const ValueKey('recent-library'),
              behavior: HitTestBehavior.opaque,
              onTap: onLibrary,
              child: SizedBox(
                width: 48,
                height: 56,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    DIcon(DI.photos, size: 24, color: c.text2),
                    Text('照片', maxLines: 1, style: T.cap(c.text2)),
                  ],
                ),
              ),
            ),
          );
        }
        final photo = received.first;
        final arriving = photo.status == PhotoStatus.arriving;
        return Semantics(
          button: photo.openable,
          label: arriving ? '照片正在接收' : '查看最近收到的照片',
          excludeSemantics: true,
          child: GestureDetector(
            key: const ValueKey('recent-photo'),
            behavior: HitTestBehavior.opaque,
            onTap: photo.openable ? () => onOpen(photo) : null,
            child: SizedBox(
              width: 48,
              height: 48,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(Rd.thumb),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    PhotoArt(photo, cacheWidth: 120),
                    if (arriving)
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: Padding(
                          padding: const EdgeInsets.all(Sp.xs),
                          child: DProgress(photo.progress.clamp(0.0, 1.0), height: 3),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
