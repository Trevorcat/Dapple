import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../camera/sony/ptp/sony_frame_metadata.dart';
import '../../camera/sony/ptp/sony_properties.dart';
import '../../theme/tokens.dart';
import '../../widgets/icons.dart';

@immutable
class SonyCameraInfo {
  const SonyCameraInfo({
    this.mode, this.shutter, this.aperture, this.iso, this.exposureComp,
    this.wb, this.drive, this.batteryPercent, this.shotsRemaining, this.focusState,
  });

  final String? mode, shutter, aperture, iso, exposureComp, wb, drive;
  final int? batteryPercent, shotsRemaining;
  final String? focusState;

  /// Standard PTP units: FNumber / 100, exposure bias / 1000 EV;
  /// Sony ShutterSpeed packs numerator and denominator into two uint16s.
  /// Unverified enums and slot selection are deliberately not guessed.
  factory SonyCameraInfo.fromProperties(SonyPropertyDataset properties) {
    Object? value(int code) {
      final p = properties.byCode(code);
      return p?.enabled == true ? p?.current : null;
    }
    int? integer(int code) {
      final v = value(code);
      return v is int ? v : null;
    }
    String? text(int code) {
      final v = value(code);
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }
    int? nonnegative(int code) {
      final v = integer(code);
      return v != null && v >= 0 && v < 0xffffffff ? v : null;
    }
    final f = integer(20487);
    final shutter = integer(53773);
    final numerator = shutter == null ? 0 : (shutter >> 16) & 0xffff;
    final denominator = shutter == null ? 0 : shutter & 0xffff;
    final iso = nonnegative(53790);
    final ev = integer(20496);
    final battery = integer(53784);
    final slot1 = nonnegative(53833);
    final slot2 = nonnegative(53847);
    return SonyCameraInfo(
      mode: text(20494) ?? _exposureMode(integer(20494)),
      aperture: text(20487) ?? (f != null && f > 0 && f < 0xffff ? _decimal(f / 100) : null),
      shutter: text(53773) ?? (shutter != null && shutter > 0 && shutter < 0xffffffff && numerator > 0 && denominator > 0 ? '$numerator/$denominator' : null),
      iso: text(53790) ?? _iso(iso),
      exposureComp: text(20496) ?? (ev != null && ev.abs() <= 10000 ? '${ev > 0 ? '+' : ''}${(ev / 1000).toStringAsFixed(1)}' : null),
      wb: text(20485), drive: text(20499), focusState: text(53779),
      batteryPercent: battery != null && battery >= 0 && battery <= 100 ? battery : null,
      shotsRemaining: slot1 == null ? slot2 : (slot2 == null ? slot1 : null),
    );
  }
}

/// EnumExposureProgramMode's wire values (1-based) shortened for a HUD chip.
String? _exposureMode(int? code) => switch (code) {
  1 => 'M',
  2 => 'P',
  3 => 'A',
  4 => 'S',
  5 || 6 => 'P*',
  7 => '人像',
  8 => 'AUTO',
  9 => 'AUTO+',
  10 => 'P/A',
  11 => 'P/S',
  12 => '运动',
  13 => '日落',
  14 => '夜景',
  15 => '风景',
  16 => '微距',
  17 => '手持夜景',
  18 => '夜景人像',
  19 => '抗模糊',
  20 => '宠物',
  21 => '美食',
  22 => '烟花',
  23 => '高感',
  24 => 'MR',
  25 || 26 || 27 || 28 => '连拍',
  29 => '3D全景',
  30 => '全景',
  31 => '视频P',
  32 => '视频A',
  _ => null,
};

/// 0xFFFFFF is Sony's "auto ISO" sentinel on ISOSensitivity.
String? _iso(int? value) {
  if (value == null || value <= 0) return null;
  if (value == 0xffffff) return 'AUTO';
  return value < 0xffffff ? '$value' : null;
}

String _decimal(double value) => value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

/// Two compact, horizontally scrollable rows retain legibility on small screens.
class SonyHudInfoBar extends StatelessWidget {
  const SonyHudInfoBar({super.key, required this.info});
  final SonyCameraInfo info;

  @override
  Widget build(BuildContext context) {
    final exposure = <String>[];
    final status = <String>[];
    void add(List<String> row, String label, String? value) {
      if (value != null && value.trim().isNotEmpty) row.add('$label $value');
    }
    add(exposure, '光圈', info.aperture);
    add(exposure, '快门', info.shutter);
    add(exposure, 'ISO', info.iso);
    add(exposure, 'EV', info.exposureComp);
    add(status, '模式', info.mode);
    if (info.batteryPercent != null) status.add('电量 ${info.batteryPercent}%');
    if (info.shotsRemaining != null) status.add('剩余 ${info.shotsRemaining} 张');
    if (exposure.isEmpty && status.isEmpty) return const SizedBox.shrink();
    Widget row(List<String> values) => SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(children: [
        for (var i = 0; i < values.length; i++) ...[
          if (i > 0) const SizedBox(width: Sp.l),
          Text(values[i], style: T.small(context.c.text, tabular: true)),
        ],
      ]),
    );
    return DecoratedBox(
      decoration: BoxDecoration(color: context.c.glass, borderRadius: BorderRadius.circular(Rd.card)),
      child: Padding(
        padding: const EdgeInsets.all(Sp.s),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (exposure.isNotEmpty) row(exposure),
          if (exposure.isNotEmpty && status.isNotEmpty) const SizedBox(height: Sp.xs),
          if (status.isNotEmpty) row(status),
        ]),
      ),
    );
  }
}

bool _validSize(Size size) => size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0;
Rect _imageBounds(Size image, Size canvas) {
  final scale = math.min(canvas.width / image.width, canvas.height / image.height);
  return Rect.fromCenter(center: canvas.center(Offset.zero), width: image.width * scale, height: image.height * scale);
}

/// Maps normalized center/extents to a centered BoxFit.contain image.
/// Invalid input returns Rect.zero; off-image rectangles collapse at the edge.
Rect mapSonyFrameRect(SonyFrameRect rect, {required Size imageSize, required Size canvasSize}) {
  if (!_validSize(imageSize) || !_validSize(canvasSize) || rect.xDenominator <= 0 || rect.yDenominator <= 0 || rect.w < 0 || rect.h < 0) return Rect.zero;
  final bounds = _imageBounds(imageSize, canvasSize);
  double x(double v) => bounds.left + (v / rect.xDenominator).clamp(0.0, 1.0) * bounds.width;
  double y(double v) => bounds.top + (v / rect.yDenominator).clamp(0.0, 1.0) * bounds.height;
  return Rect.fromLTRB(x(rect.x - rect.w / 2), y(rect.y - rect.h / 2), x(rect.x + rect.w / 2), y(rect.y + rect.h / 2));
}

/// Returns calibrated pitch/roll in degrees, or null when unavailable.
/// Raw Sony axes have unverified units and orientation; the caller supplies
/// a hardware-specific conversion rather than the HUD inventing one.
typedef SonyHudLevelResolver = ({double pitch, double roll})? Function(SonyLevel level);

/// Use with CustomPaint over the same centered BoxFit.contain video bounds.
class SonyHudOverlay extends CustomPainter {
  const SonyHudOverlay({
    required this.metadata, required this.imageSize,
    this.colors = DC.darkTheme, this.isAfFocused, this.resolveLevel,
  });
  final SonyFrameMetadata metadata;
  final Size imageSize;
  final DC colors;
  /// Unknown AF wire states use the neutral color unless classified by caller.
  final bool Function(SonyAfFrame frame)? isAfFocused;
  final SonyHudLevelResolver? resolveLevel;

  @override
  void paint(Canvas canvas, Size size) {
    if (!_validSize(imageSize) || !_validSize(size)) return;
    final bounds = _imageBounds(imageSize, size);
    canvas.save();
    canvas.clipRect(bounds);
    final pen = Paint()..style = PaintingStyle.stroke..strokeWidth = 2..strokeCap = StrokeCap.round..strokeJoin = StrokeJoin.round;
    void box(SonyFrameRect source, Color color) {
      final rect = mapSonyFrameRect(source, imageSize: imageSize, canvasSize: size);
      if (rect.isEmpty) return;
      pen.color = color;
      canvas.drawRect(rect, pen);
    }
    for (final frame in metadata.afFrames) {
      box(frame.rect, isAfFocused?.call(frame) == true ? colors.okIcon : colors.warn);
    }
    for (final frame in metadata.faceFrames) { box(frame.rect, colors.text); }
    for (final frame in metadata.trackingFrames) { box(frame.rect, colors.accent); }
    final raw = metadata.level;
    final level = raw != null && raw.status == 2 && raw.errorInformation == 0 ? resolveLevel?.call(raw) : null;
    if (level != null && level.pitch.isFinite && level.roll.isFinite) {
      final half = math.min(48.0, bounds.width / 4);
      final center = bounds.center;
      pen.color = colors.text2;
      canvas.drawLine(center - Offset(half, 0), center + Offset(half, 0), pen);
      canvas.save();
      canvas.translate(center.dx, center.dy + level.pitch.clamp(-45.0, 45.0) / 45 * bounds.height / 4);
      canvas.rotate(level.roll.clamp(-90.0, 90.0) * math.pi / 180);
      pen.color = level.pitch.abs() < 2 && level.roll.abs() < 2 ? colors.okIcon : colors.warn;
      canvas.drawLine(Offset(-half, 0), Offset(half, 0), pen);
      canvas.drawLine(const Offset(0, -Sp.s), const Offset(0, Sp.s), pen);
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant SonyHudOverlay oldDelegate) =>
      oldDelegate.metadata != metadata || oldDelegate.imageSize != imageSize ||
      oldDelegate.colors != colors || oldDelegate.isAfFocused != isAfFocused || oldDelegate.resolveLevel != resolveLevel;
}

/// Transport-free controls. The owner translates callbacks into S1/S2 commands.
/// onFocusUp must remain able to send S1 release even when busy/disabled.
class SonyHudControls extends StatefulWidget {
  const SonyHudControls({
    super.key, required this.onFocusDown, required this.onFocusUp,
    required this.onShutter, this.onTouchFocus, this.disabled = false, this.busy = false,
  });
  final VoidCallback onFocusDown, onFocusUp, onShutter;
  final VoidCallback? onTouchFocus;
  final bool disabled, busy;

  @override
  State<SonyHudControls> createState() => _SonyHudControlsState();
}

class _SonyHudControlsState extends State<SonyHudControls> {
  int? _pointer;
  VoidCallback? _release;
  bool get _enabled => !widget.disabled && !widget.busy;
  void _up() {
    final release = _release;
    _release = null;
    _pointer = null;
    release?.call();
  }
  @override
  void didUpdateWidget(covariant SonyHudControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_enabled) _up();
  }
  @override
  void dispose() {
    _up();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    Widget button(String label, DI icon, VoidCallback? onTap, {bool primary = false, bool hold = false}) {
      final active = _enabled && (hold || onTap != null);
      final color = primary ? c.onAccent : c.text;
      return Semantics(
        button: true, enabled: active, label: label, excludeSemantics: true,
        onTap: !active ? null : (hold ? () {
          if (_pointer != null) return;
          widget.onFocusDown();
          widget.onFocusUp();
        } : onTap),
        child: Opacity(
          opacity: active ? 1 : 0.4,
          child: Listener(
            onPointerDown: !hold || !active ? null : (event) {
              if (_pointer != null) return;
              _pointer = event.pointer;
              _release = widget.onFocusUp;
              widget.onFocusDown();
            },
            onPointerUp: hold ? (event) { if (event.pointer == _pointer) _up(); } : null,
            onPointerCancel: hold ? (event) { if (event.pointer == _pointer) _up(); } : null,
            child: Material(
              color: primary ? c.accentBtn : c.chip,
              borderRadius: BorderRadius.circular(Rd.cta),
              child: InkWell(
                onTap: active ? (hold ? () {} : onTap) : null,
                borderRadius: BorderRadius.circular(Rd.cta),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.m),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    DIcon(icon, size: 24, color: color),
                    const SizedBox(width: Sp.s),
                    Text(label, style: T.small(color)),
                  ]),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return Wrap(alignment: WrapAlignment.center, spacing: Sp.s, runSpacing: Sp.s, children: [
      button('半按对焦', DI.viewfinder, null, hold: true),
      button(widget.busy ? '处理中' : '快门', DI.camera, widget.onShutter, primary: true),
      if (widget.onTouchFocus != null) button('触摸对焦', DI.viewfinder, widget.onTouchFocus),
    ]);
  }
}
