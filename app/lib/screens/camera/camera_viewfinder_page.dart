import 'dart:async';

import 'package:flutter/material.dart';

import '../../camera/core/camera_settings.dart';
import '../../camera/core/copy.dart';
import '../../camera/core/capabilities.dart';
import '../../camera/viewfinder/viewfinder_controller.dart';
import '../../camera/viewfinder/viewfinder_state.dart';
import '../../models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/press.dart';
import '../editor/editor_overlays.dart' show GlassCapsule;
import '../editor/editor_page.dart';
import 'viewfinder_canvas.dart';
import 'viewfinder_controls.dart';

/// The live view and the camera's controls. Always dark: the live picture is the
/// content and is shown whole on its own black matte; the controls are ceramic
/// discs and capsules outside the picture (portrait: above and below it; wide:
/// beside it) and nothing but the AF frame and the grid is drawn over it.
///
/// Layout (docs/design/foldables.md): portrait = top bar, picture, strip, dock
/// and shutter row stacked; wide or landscape = the controls move to a column
/// at the outer edge and the picture takes the rest.
class CameraViewfinderPage extends StatefulWidget {
  const CameraViewfinderPage({
    super.key,
    required this.controller,
    required this.capabilities,
    required this.brand,
    this.cameraName,
    this.app,
    this.onDetails,
  });
  final ViewfinderController controller;
  final CameraCapabilities capabilities;

  /// The driver's display name, for copy.
  final String brand;
  final String? cameraName;
  final AppState? app;
  final VoidCallback? onDetails;

  @override
  State<CameraViewfinderPage> createState() => _CameraViewfinderPageState();
}

class _CameraViewfinderPageState extends State<CameraViewfinderPage> {
  ViewfinderController get ctl => widget.controller;
  SettingKey? _selected;
  bool _grid = false, _menu = false;

  @override
  void initState() {
    super.initState();
    unawaited(ctl.start());
  }

  @override
  void dispose() {
    ctl.dispose();
    super.dispose();
  }

  Future<void> _close() async {
    await ctl.stop();
    if (mounted) Navigator.of(context).maybePop();
  }

  /// Leaves the viewfinder (it stops the live view) and opens the photo.
  Future<void> _openRecent(Photo photo) async {
    final nav = Navigator.of(context);
    final app = widget.app;
    await ctl.stop();
    if (app == null) return;
    nav.pop();
    if (nav.mounted) openEditor(nav.context, app, photo.id);
  }

  List<DockEntry> _entries(ViewfinderState s, {bool second = false}) {
    final caps = widget.capabilities;
    final live = s.phase == ViewfinderPhase.streaming;
    return [
      for (final item in second ? s.settings.secondLayer : s.settings.firstLayer)
        if (caps.reads(item.key))
          DockEntry(
            item,
            settable: live && item.writable && caps.writes(item.key),
            pending: s.settingsPending.containsKey(item.key),
          ),
    ];
  }

  Widget _strip(ViewfinderState s, {bool vertical = false}) {
    final key = _selected;
    final setting = key == null ? null : s.settings.byKey(key);
    if (setting == null) return const SizedBox.shrink();
    final entry = [..._entries(s), ..._entries(s, second: true)]
        .where((e) => e.setting.key == key)
        .firstOrNull;
    if (entry == null || !entry.settable) {
      final hint = spaced('${setting.label} · ${setting.reason ?? '现在不能更改'}');
      return vertical
          ? SizedBox(width: 88, child: Center(child: Text(hint, textAlign: TextAlign.center, style: T.cap(context.c.text2))))
          : Padding(padding: const EdgeInsets.fromLTRB(Sp.m, 0, Sp.m, Sp.s), child: StripHint(hint));
    }
    return Padding(
      padding: vertical ? const EdgeInsets.symmetric(vertical: Sp.s) : const EdgeInsets.fromLTRB(Sp.m, 0, Sp.m, Sp.s),
      child: ValueStrip(
        vertical: vertical,
        setting: setting,
        pending: entry.pending,
        onPick: (raw) => ctl.setSetting(setting.key, raw),
      ),
    );
  }

  void _toggle(SettingKey key) => setState(() => _selected = _selected == key ? null : key);

  Widget _shutterRow(ViewfinderState s, {required bool column}) {
    final caps = widget.capabilities;
    final movie = caps.movie && s.settings.isMovie;
    final live = s.phase == ViewfinderPhase.streaming && !s.shooting;
    final shutter = ShutterButton(
      halfPressed: s.halfPressed,
      busy: s.shooting,
      enabled: live,
      recording: movie ? s.settings.recording : null,
      onDown: movie || !caps.halfPress ? () {} : ctl.shutterDown,
      onUp: movie
          ? ctl.toggleRecord
          : caps.halfPress
          ? ctl.shutterUp
          : ctl.shoot,
      onCancel: ctl.shutterCancel,
    );
    final thumb = RecentThumb(app: widget.app, onOpen: _openRecent, onLibrary: _close);
    return column
        ? Column(mainAxisSize: MainAxisSize.min, children: [shutter, const SizedBox(height: Sp.l), thumb])
        : Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [thumb, shutter, const SizedBox(width: 48)],
          );
  }

  Widget _topBar(ViewfinderState s) {
    final c = context.c;
    final parts = [
      ?widget.cameraName,
      if (s.settings.batteryPercent != null) '${s.settings.batteryPercent}%',
      if (s.settings.shotsRemaining != null) '${s.settings.shotsRemaining} 张',
    ];
    final rec = s.recordElapsed ?? (s.settings.recording ? Duration.zero : null);
    final text = s.message != null && s.phase == ViewfinderPhase.streaming ? s.message! : parts.join(' · ');
    final degraded = s.phase == ViewfinderPhase.reconnecting;
    return Row(
      children: [
        DIconButton(DI.back, label: '返回', ceramic: true, key: const ValueKey('vf-back'), onPressed: _close),
        const SizedBox(width: Sp.s),
        Expanded(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: GlassCapsule(
                radius: 24,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.s),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (rec != null) ...[
                        const Dot(Fx.disconnected, size: 8),
                        const SizedBox(width: Sp.s),
                        Text(_clock(rec), style: T.small(c.text, tabular: true)),
                        const SizedBox(width: Sp.s),
                      ] else if (degraded) ...[
                        const Dot(Fx.amber, size: 8),
                        const SizedBox(width: Sp.s),
                      ],
                      Flexible(
                        child: Text(
                          spaced(text),
                          key: const ValueKey('vf-status'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: T.small(s.message != null ? c.warn : c.text, tabular: true),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: Sp.s),
        DIconButton(
          DI.more,
          label: '更多',
          ceramic: true,
          key: const ValueKey('vf-more'),
          pressed: _menu,
          onPressed: () => setState(() => _menu = !_menu),
        ),
      ],
    );
  }

  static String _clock(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  Widget _menuPanel(ViewfinderState s) {
    final c = context.c;
    final second = _entries(s, second: true);
    Widget row(String label, {String? value, bool on = true, required VoidCallback tap, Key? key}) => Semantics(
      button: true,
      enabled: on,
      label: value == null ? label : '$label，$value',
      excludeSemantics: true,
      child: Pressable(
        key: key,
        onTap: tap,
        focusRadius: MatRadii.menuItem,
        builder: (context, p) => Opacity(
          opacity: on ? 1 : .4,
          child: DecoratedBox(
            decoration: BoxDecoration(color: c.ceramic.wellTop.withValues(alpha: p), borderRadius: BorderRadius.circular(MatRadii.menuItem)),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: [
                    Expanded(child: Text(label, style: T.body(c.text))),
                    if (value != null) Text(value, style: T.body(c.text2, tabular: true)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    Widget divider() => Container(height: 1, margin: const EdgeInsets.symmetric(vertical: Sp.xs, horizontal: 8), color: c.sep);
    return SizedBox(
      width: 236,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height - 24),
        child: CeramicSurface(
          radius: MatRadii.menu,
          padding: const EdgeInsets.all(MatRadii.menuGap),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final e in second)
                  row(
                    e.setting.label,
                    value: e.setting.value,
                    on: e.settable,
                    key: ValueKey('menu-${e.setting.key.name}'),
                    tap: () => setState(() {
                      _selected = e.setting.key;
                      _menu = false;
                    }),
                  ),
                if (second.isNotEmpty) divider(),
                row('网格线', value: _grid ? '开' : '关', key: const ValueKey('menu-grid'), tap: () => setState(() {
                  _grid = !_grid;
                  _menu = false;
                })),
                if (s.touchPoint != null)
                  row('取消对焦点', key: const ValueKey('menu-untouch'), tap: () {
                    ctl.cancelTouch();
                    setState(() => _menu = false);
                  }),
                row('连接详情', key: const ValueKey('menu-details'), tap: () {
                  setState(() => _menu = false);
                  widget.onDetails?.call();
                }),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _menuLayer(ViewfinderState s, {bool short = false}) => [
    if (_menu) ...[
      Positioned.fill(
        child: GestureDetector(
          key: const ValueKey('menu-scrim'),
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _menu = false),
        ),
      ),
      Positioned(
        top: short ? Sp.s : 56,
        left: short ? 64 : null,
        right: short ? null : Sp.m,
        child: _menuPanel(s),
      ),
    ],
  ];

  Widget _shortBody(BuildContext context, ViewfinderState s, Widget canvas, List<DockEntry> dockEntries) {
    final c = context.c;
    final rec = s.recordElapsed ?? (s.settings.recording ? Duration.zero : null);
    final rail = SizedBox(
      width: 56,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Sp.s, Sp.s, 0, Sp.s),
        child: Column(
          children: [
            DIconButton(DI.back, label: '返回', ceramic: true, key: const ValueKey('vf-back'), onPressed: _close),
            const SizedBox(height: Sp.s),
            if (rec != null) ...[
              const Dot(Fx.disconnected, size: 8),
              const SizedBox(height: Sp.xs),
              Text(_clock(rec), style: T.cap(c.text, tabular: true)),
            ] else if (s.phase == ViewfinderPhase.reconnecting)
              const Dot(Fx.amber, size: 8),
            const Spacer(),
            DIconButton(DI.more, label: '更多', ceramic: true, key: const ValueKey('vf-more'), pressed: _menu, onPressed: () => setState(() => _menu = !_menu)),
          ],
        ),
      ),
    );
    final params = dockEntries.isEmpty
        ? const SizedBox.shrink()
        : SingleChildScrollView(
            child: ParamDock(entries: dockEntries, selected: _selected, onTap: _toggle, vertical: true, compact: true),
          );
    final shutter = SizedBox(
      width: 96,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _shutterRow(s, column: true),
          if (s.message != null)
            Padding(
              padding: const EdgeInsets.only(top: Sp.s),
              child: Text(spaced(s.message!), key: const ValueKey('vf-status'), maxLines: 4, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: T.cap(c.warn)),
            ),
        ],
      ),
    );
    return Row(
      children: [
        rail,
        Expanded(child: canvas),
        _strip(s, vertical: true),
        Padding(padding: const EdgeInsets.symmetric(vertical: Sp.s), child: params),
        shutter,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = buildTheme(Brightness.dark);
    return Theme(
      data: dark,
      child: Builder(
        builder: (context) => Scaffold(
          backgroundColor: context.c.bg,
          body: ListenableBuilder(
            listenable: ctl,
            builder: (context, _) => _body(context, ctl.value),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, ViewfinderState s) {
    final mq = MediaQuery.of(context);
    final size = mq.size;
    final side = size.width > size.height || size.width >= 600;
    final caps = widget.capabilities;
    final canvas = ViewfinderCanvas(
        state: s,
        grid: _grid,
        brand: widget.brand,
        touchEnabled: caps.touchFocus && s.phase == ViewfinderPhase.streaming,
        onTapImage: ctl.touchFocus,
        onCancelTouch: ctl.cancelTouch,
        onRetry: () => ctl.start(),
    );
    final dockEntries = _entries(s);
    final main = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Sp.m, Sp.s, Sp.m, Sp.s),
          child: _topBar(s),
        ),
        Expanded(child: canvas),
      ],
    );
    final Widget content;
    if (!side) {
      content = Column(
        children: [
          Expanded(child: main),
          const SizedBox(height: Sp.s),
          _strip(s),
          if (dockEntries.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Sp.m),
              child: ParamDock(entries: dockEntries, selected: _selected, onTap: _toggle),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(Sp.xl, Sp.m, Sp.xl, Sp.m),
            child: _shutterRow(s, column: false),
          ),
        ],
      );
    } else {
      // A short landscape screen: the top bar is a rail on the left edge, the picture takes the full height, the
      // parameters are a column and the shutter a column on the right (like the editor's landscape).
      if (size.height < 440) return SafeArea(child: Stack(children: [_shortBody(context, s, canvas, dockEntries), ..._menuLayer(s, short: true)]));
      final dock = dockEntries.isEmpty
          ? const SizedBox.shrink()
          : ParamDock(entries: dockEntries, selected: _selected, onTap: _toggle, vertical: true);
      content = Row(
        children: [
          Expanded(child: Column(children: [Expanded(child: main), _strip(s)])),
          Padding(
            padding: const EdgeInsets.fromLTRB(Sp.s, Sp.s, Sp.m, Sp.m),
            child: Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [dock, const SizedBox(height: Sp.xl), _shutterRow(s, column: true)],
              ),
            ),
          ),
        ],
      );
    }
    return SafeArea(
      child: Stack(
        children: [
          content,
          ..._menuLayer(s),
        ],
      ),
    );
  }
}
