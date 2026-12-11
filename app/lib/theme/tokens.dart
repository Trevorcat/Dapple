// Design tokens: the colour roles every page reads through `context.c`, plus fixed colours, type scale, spacing and radii.
// Colour values come from docs/design/ui/color.md (the new visual language, MAT-04..06): a neutral stage / ceramic / paper
// base, and two glazes (primary, tertiary) derived from the system theme seed. Nothing here is a system-platform copy.

import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';
import 'package:material_color_utilities/material_color_utilities.dart' show Hct, SchemeTonalSpot;

/// Visual platform language. Only [material] is implemented in this pass; the
/// enum exists so Cupertino variants can be added without touching call sites.
enum DStyle { material, cupertino }

class DC extends ThemeExtension<DC> {
  const DC({
    required this.bg,
    required this.surface,
    required this.surfaceHi,
    required this.text,
    required this.text2,
    required this.sep,
    required this.accent,
    required this.accentBtn,
    required this.accentSoft,
    required this.onAccent,
    required this.track,
    required this.glass,
    required this.chip,
    required this.stage,
    required this.focusStage,
    required this.placeholder,
    required this.warn,
    required this.warnBg,
    required this.okBg,
    required this.okIcon,
    required this.danger,
    required this.scrim,
    required this.navAnd,
    required this.primaryContainer,
    required this.onPrimaryContainer,
    required this.secContainer,
    required this.onSecContainer,
    required this.outline,
    required this.histFill,
    required this.zoneA,
    required this.snackBg,
    required this.snackText,
    required this.snackAct,
    required this.tick,
    required this.paletteTop,
    required this.paletteMid,
    required this.paletteBot,
    required this.dark,
    required this.ceramic,
    required this.glaze,
    required this.paperBg,
    required this.paperText,
    this.highContrast = false,
  });

  final Color bg, surface, surfaceHi, text, text2, sep, accent, accentBtn, accentSoft, track, glass, chip;

  /// Text and icons on an `accentBtn` fill (the primary glaze's ink; white on the light glaze, tone 20 on the dark one).
  final Color onAccent;
  final Color stage, focusStage, placeholder, warn, warnBg, okBg, okIcon, danger, scrim, navAnd;
  final Color primaryContainer, onPrimaryContainer, secContainer, onSecContainer, outline;
  final Color histFill, zoneA, snackBg, snackText, snackAct, tick;
  final Color paletteTop, paletteMid, paletteBot;
  final bool dark;

  /// The materials of this theme (docs/design/ui/material.md): ceramic values, both glazes, the paper colours.
  final Ceramic ceramic;
  final GlazeSet glaze;
  final Color paperBg, paperText;

  /// System "increase contrast" (material.md 3): ceramic and paper get a 1 dp text-colour outline, glaze is flat, no gradient.
  final bool highContrast;

  /// The colour role set for [seed] (the system theme's primary seed, or [kDefaultSeed]).
  factory DC.build({Color seed = kDefaultSeed, required bool dark, bool highContrast = false}) {
    final cer = dark ? Ceramic.dark : Ceramic.light;
    final g = buildGlaze(seed, dark: dark, flat: highContrast);
    final paperBg = dark ? Paper.bgDark : Paper.bgLight;
    final paperText = dark ? Paper.textDark : Paper.textLight;
    return DC(
      bg: cer.stage,
      surface: cer.glaze[1],
      surfaceHi: dark ? cer.glaze[0] : cer.glaze[2],
      text: cer.text,
      text2: cer.text2,
      sep: dark ? const Color(0x12FFFFFF) : const Color(0x1A5A503C),
      accent: g.action.text,
      accentBtn: g.action.b,
      accentSoft: cer.wellTop,
      onAccent: g.action.ink,
      track: cer.wellTop,
      glass: cer.glaze[1],
      chip: cer.wellTop,
      stage: cer.stage,
      focusStage: dark ? const Color(0xFF3A3A3A) : const Color(0xFF808080),
      placeholder: dark ? const Color(0xFF1F1F1E) : const Color(0xFFD9D8D4),
      warn: dark ? const Color(0xFFF0B65A) : const Color(0xFF8A4B00),
      warnBg: paperBg,
      okBg: paperBg,
      okIcon: dark ? const Color(0xFF5FD08A) : const Color(0xFF1E7A3D),
      danger: dark ? const Color(0xFFF2736D) : const Color(0xFFC62828),
      scrim: dark ? const Color(0x99000000) : const Color(0x52000000),
      navAnd: cer.glaze[1],
      primaryContainer: g.action.b,
      onPrimaryContainer: g.action.ink,
      secContainer: g.on.b,
      onSecContainer: g.on.ink,
      outline: const Color(0xFF8A867E),
      histFill: dark ? const Color(0x38ECEAE5) : const Color(0x2E24221E),
      zoneA: dark ? const Color(0x17ECEAE5) : const Color(0x1224221E),
      snackBg: paperBg,
      snackText: paperText,
      snackAct: g.action.text,
      tick: dark ? const Color(0x80ECEAE5) : const Color(0x6624221E),
      paletteTop: dark ? const Color(0xFF8A5A2A) : const Color(0xFFFFBE7A),
      paletteMid: dark ? const Color(0xFF3A3633) : const Color(0xFFF6EFE6),
      paletteBot: dark ? const Color(0xFF2C4668) : const Color(0xFF8FB8EF),
      dark: dark,
      ceramic: cer,
      glaze: g,
      paperBg: paperBg,
      paperText: paperText,
      highContrast: highContrast,
    );
  }

  /// The default-seed sets (tests, and pages that are built without the app theme).
  static final light = DC.build(dark: false);
  static final darkTheme = DC.build(dark: true);

  /// The changed mark's red glaze (fixed colour, does not follow the system theme).
  List<Color> get changedGlaze => dark ? MatFixed.changedDark : MatFixed.changedLight;

  /// A photo-badge background: dark translucent, raised to 0.75 when transparency should be reduced (material.md 3).
  Color badge(Color base) => highContrast ? base.withValues(alpha: base.a < 0.75 ? 0.75 : base.a) : base;

  @override
  DC copyWith() => this;
  @override
  DC lerp(ThemeExtension<DC>? other, double t) => t < 0.5 ? this : (other as DC? ?? this);
}

extension DappleContext on BuildContext {
  DC get c => Theme.of(this).extension<DC>()!;
}

/// Colours that do not change with the theme.
class Fx {
  static const amber = Color(0xFFF0A020);
  static const onAmber = Color(0xFF1D1200);

  /// The "adjusted" mark on a photo tile: the middle stop of the changed red glaze (color.md 1.5); use [Dot.changed] to draw it.
  static const adjusted = Color(0xFFC23A26);
  static const disconnected = Color(0xFFD64545);

  /// The base-frame star, set: Dapple's own amber (color.md 1.5; the star sits in a dark badge).
  static const star = amber;
  static const onStar = onAmber;
  static const overlay35 = Color(0x59000000);
  static const overlay45 = Color(0x73000000);
  static const overlay55 = Color(0x8C000000);
  static const overlay60 = Color(0x99000000);
  static const onPhoto = Color(0xFFFFFFFF);

  /// Curve channels: the master channel is "no colour" (a neutral grey; color.md 1.5 says ceramic text2, a fixed neutral here
  /// because this const is theme-less); red / green / blue are the real channels.
  static const chRgb = Color(0xFF8A867E);
  static const chR = Color(0xFFE5484D);
  static const chG = Color(0xFF30A46C);
  static const chB = Color(0xFF0091FF);
  static const tempTrack = [Color(0xFF3B82F6), Color(0xFFE5E7EB), Color(0xFFF59E0B)];
  /// Tone band of the 局部 tool strip: dark -> light.
  static const toneTrack = [Color(0xFF0B0B0C), Color(0xFFF7F7F5)];

  /// Distance band (远近): near (warm, strong) -> far (hazy blue), an air-perspective hint.
  static const depthTrack = [Color(0xFF6B4A33), Color(0xFFB9A58F), Color(0xFFCFDCE8)];

  /// A name label on a pad (the colour-style dots): the pad is a light gradient in both themes.
  static const padLabel = Color(0xE6FFFFFF);
  static const onPadLabel = Color(0xFF15171A);

  /// A white handle / outline drawn on the photo or a pad, and its thin dark rim.
  static const handle = Color(0xFFFFFFFF);
  static const handleRim = Color(0x59000000);

  /// Shadows of a docked panel and of a surface floating over the photo: ceramic's contact + drop pair (material.md 1.1),
  /// neutral enough to read on the light and the dark stage alike (the big diffuse shadows of the old guide are gone).
  static const shadowPanel = [
    BoxShadow(color: Color(0x24282319), blurRadius: 2, offset: Offset(0, 1)),
    BoxShadow(color: Color(0x1A282319), blurRadius: 20, offset: Offset(0, 8)),
  ];
  static const shadowFloat = [
    BoxShadow(color: Color(0x33000000), blurRadius: 2, offset: Offset(0, 1)),
    BoxShadow(color: Color(0x40000000), blurRadius: 24, offset: Offset(0, 10)),
  ];

  static const tintTrack = [Color(0xFF22C55E), Color(0xFFE5E7EB), Color(0xFFD946EF)];

  /// The hue bar: seven stops every 60 degrees, HSL(hue, 78 %, 52 %) (color.md 1.5; the same formula as the mixing dot).
  static final hueTrack = [
    for (var h = 0; h <= 360; h += 60) HSLColor.fromAHSL(1, h.toDouble() % 360, 0.78, 0.52).toColor(),
  ];
}

/// Spacing (guidelines 4).
class Sp {
  static const double grid = 2, xs = 4, s = 8, m = 12, l = 16, xl = 24;
}

/// Radii (guidelines 5), Android column, plus the steps of the scale the editor uses: 14 (menu, inner panel blocks), 18 (a 36-tall
/// capsule: chip, pill button), 20 (floating strip, alert), 24 (floating panel, popup). Nothing outside the scale.
class Rd {
  static const double thumb = 8, tile = 12, card = 12, block = 14, cardLg = 16, chip = 18, float = 20, ctaMd = 24, panel = 24, cta = 26, sheet = 28, dialog = 28;
}

/// Motion (guidelines 9 / 15.3): the three spring tiers as durations, and the fixed hold times.
class Mo {
  static const small = Duration(milliseconds: 150), medium = Duration(milliseconds: 200), large = Duration(milliseconds: 350);

  /// Press-and-hold on a dock item before the pad pops up (editor-panel 3) and the film map's magnification (editor-panel 4).
  static const hold = Duration(milliseconds: 260);

  /// A semantic tap on a press-and-hold control shows its held state this long.
  static const peek = Duration(milliseconds: 900);

  /// Long press on a photo tile enters multi-select (guidelines 9).
  static const multiSelect = Duration(milliseconds: 450);
}

/// Type scale (guidelines 3.1). Android weights 400 / 500; never above 600 (3.2).
class T {
  static const _tab = [FontFeature.tabularFigures()];
  static TextStyle _s(double size, double h, Color color, FontWeight w, {bool tabular = false}) => TextStyle(
        fontSize: size,
        height: h / size,
        color: color,
        fontWeight: w,
        fontFeatures: tabular ? _tab : null,
        letterSpacing: 0,
      );

  static TextStyle title(Color c) => _s(22, 28, c, FontWeight.w400); // Android top bar
  static TextStyle h1(Color c) => _s(28, 34, c, FontWeight.w500);
  static TextStyle h2(Color c) => _s(22, 28, c, FontWeight.w500);
  static TextStyle body17(Color c, {FontWeight w = FontWeight.w400}) => _s(17, 24, c, w);
  static TextStyle body(Color c, {FontWeight w = FontWeight.w400, bool tabular = false}) =>
      _s(15, 22, c, w, tabular: tabular);
  static TextStyle small(Color c, {FontWeight w = FontWeight.w400, bool tabular = false}) =>
      _s(13, 18, c, w, tabular: tabular);
  static TextStyle cap(Color c, {FontWeight w = FontWeight.w400, bool tabular = false}) =>
      _s(12, 16, c, w, tabular: tabular);
  /// 11 is for pure digits / Latin only (counts, badge numbers, ticks, times); Chinese is 12 or larger (guidelines 3.2).
  static TextStyle mini(Color c, {FontWeight w = FontWeight.w400}) => _s(11, 14, c, w);

  // Multi-line Chinese (guidelines 3.2): descriptions, dialog bodies, empty states, hints, warning bodies. Single-line labels,
  // buttons and values keep the 3.1 heights above.
  static TextStyle body17L(Color c, {FontWeight w = FontWeight.w400, bool tabular = false}) => _s(17, 28, c, w, tabular: tabular);
  static TextStyle bodyL(Color c, {FontWeight w = FontWeight.w400, bool tabular = false}) => _s(15, 24, c, w, tabular: tabular);
  static TextStyle smallL(Color c, {FontWeight w = FontWeight.w400, bool tabular = false}) => _s(13, 20, c, w, tabular: tabular);
  static TextStyle capL(Color c, {FontWeight w = FontWeight.w400, bool tabular = false}) => _s(12, 18, c, w, tabular: tabular);
}

/// The app theme for [b]. [seed] is the system theme seed (null = [kDefaultSeed]); [highContrast] is the system increase-contrast
/// switch (material.md 3).
ThemeData buildTheme(Brightness b, {Color? seed, bool highContrast = false}) {
  final dark = b == Brightness.dark;
  final c = seed == null && !highContrast ? (dark ? DC.darkTheme : DC.light) : DC.build(seed: seed ?? kDefaultSeed, dark: dark, highContrast: highContrast);
  final scheme = ColorScheme(
    brightness: b,
    primary: c.accentBtn,
    onPrimary: c.onAccent,
    secondary: c.secContainer,
    onSecondary: c.onSecContainer,
    error: c.danger,
    onError: dark ? const Color(0xFF2B0A09) : Colors.white,
    surface: c.surface,
    onSurface: c.text,
    primaryContainer: c.primaryContainer,
    onPrimaryContainer: c.onPrimaryContainer,
    secondaryContainer: c.secContainer,
    onSecondaryContainer: c.onSecContainer,
    outline: c.outline,
    surfaceContainerHighest: c.chip,
  );
  return ThemeData(
    useMaterial3: true,
    brightness: b,
    colorScheme: scheme,
    scaffoldBackgroundColor: c.bg,
    canvasColor: c.bg,
    dividerColor: c.sep,
    splashFactory: InkRipple.splashFactory,
    // Menus, sheets and dialogs are ceramic with smooth corners (panels.md); the floating-with-an-8-dp-margin layout comes with each page.
    dialogTheme: DialogThemeData(
      backgroundColor: c.surface,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedSuperellipseBorder(borderRadius: BorderRadius.all(Radius.circular(MatRadii.dialog))),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: c.surface,
      modalBackgroundColor: c.surface,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedSuperellipseBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(MatRadii.panel))),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: c.surface,
      surfaceTintColor: Colors.transparent,
      shadowColor: const Color(0x66000000),
      elevation: 6,
      shape: const RoundedSuperellipseBorder(borderRadius: BorderRadius.all(Radius.circular(MatRadii.menu))),
    ),
    extensions: [c],
    textTheme: Typography.material2021(platform: TargetPlatform.android)
        .black
        .apply(bodyColor: c.text, displayColor: c.text),
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
    }),
  );
}

// =====================================================================================================================
// 新视觉语言的取值表（docs/design/ui/…）。
//
// The value tables of the new visual language (MAT-01..07 of the design repository, material-language 0.3.2, trial). `DC` above
// is built from them, and the material widgets (lib/widgets/material/) draw with them. The dp / pt numbers are Dapple's own (the
// prototype's 360-wide layout numbers are not product numbers). Nothing here is verified on a device.
// =====================================================================================================================

/// MAT-06 ceramic (a held, raised, opaque component) for one theme: the glaze runs top -> bottom through three stops.
class Ceramic {
  const Ceramic({
    required this.glaze,
    required this.wellTop,
    required this.wellBottom,
    required this.raisedTop,
    required this.raisedBottom,
    required this.knobTop,
    required this.knobBottom,
    required this.stage,
    required this.text,
    required this.text2,
    required this.raisedText,
  });

  /// Ceramic glaze, top -> middle (45 %) -> bottom.
  final List<Color> glaze;

  /// The groove an unselected chip / segment / switch track sits in (top -> bottom).
  final Color wellTop, wellBottom;

  /// The raised "current" block (top -> bottom).
  final Color raisedTop, raisedBottom;

  /// The white-ceramic knob (top -> bottom).
  final Color knobTop, knobBottom;

  /// Photo stage (MAT-05) and text on ceramic.
  final Color stage, text, text2;

  /// Text on the raised current item (dark: #F4F2EC, 4.63 on the raised block; secondary text is not used there, color.md 2).
  final Color raisedText;

  static const light = Ceramic(
    glaze: [Color(0xFFFFFFFF), Color(0xFFF6F5F0), Color(0xFFEEECE5)],
    wellTop: Color(0xFFE7E5DE),
    wellBottom: Color(0xFFEFEDE7),
    raisedTop: Color(0xFFFFFFFF),
    raisedBottom: Color(0xFFF4F2EC),
    knobTop: Color(0xFFFFFFFF),
    knobBottom: Color(0xFFF3F1EB),
    stage: Color(0xFFE5E5E4),
    text: Color(0xFF24221E),
    text2: Color(0xFF66625A),
    raisedText: Color(0xFF24221E),
  );

  /// "Neutral black glaze": not warm; layered by depth and a thin bright edge instead of shadows.
  static const dark = Ceramic(
    glaze: [Color(0xFF3E3D3B), Color(0xFF2E2D2B), Color(0xFF1F1E1D)],
    wellTop: Color(0xFF090909),
    wellBottom: Color(0xFF0F0F0E),
    raisedTop: Color(0xFF6E6D69),
    raisedBottom: Color(0xFF5C5B58),
    knobTop: Color(0xFFF4F2EC),
    knobBottom: Color(0xFFD8D5CD),
    stage: Color(0xFF0D0D0D),
    text: Color(0xFFECEAE5),
    text2: Color(0xFFADA9A1),
    raisedText: Color(0xFFF4F2EC),
  );

  /// Knob shadow, light theme (MAT-03 0.3.2): no outline; a hair of shade hugging the knob, a contact shadow, a soft drop.
  static const knobShadowLight = [
    BoxShadow(color: Color(0x8C281E0F), blurRadius: 1, spreadRadius: 0.5),
    BoxShadow(color: Color(0x80281E0F), blurRadius: 2, offset: Offset(0, 1.5)),
    BoxShadow(color: Color(0x33282319), blurRadius: 10, offset: Offset(0, 4)),
  ];
  static const knobShadowDark = [
    BoxShadow(color: Color(0x99000000), blurRadius: 2, offset: Offset(0, 1)),
    BoxShadow(color: Color(0x66000000), blurRadius: 8, offset: Offset(0, 3)),
  ];
}

/// MAT-02/03 paper (text to be read): thin, flat, matte; no outline, no highlight, only a faint contact shadow.
class Paper {
  static const bgLight = Color(0xFFF5F1E8), bgDark = Color(0xFF23211E);
  static const textLight = Color(0xFF4E4A43), textDark = Color(0xFFC4BEB3);
  static const shadowLight = [BoxShadow(color: Color(0x1A3C321E), blurRadius: 1, offset: Offset(0, 0.5))];
  static const shadowDark = [BoxShadow(color: Color(0x99000000), blurRadius: 1, offset: Offset(0, 0.5))];
}

/// MAT-05 fixed colours (they do not follow the system theme): the changed mark is a red glaze, three stops, no white ring.
class MatFixed {
  static const changedLight = [Color(0xFFE8735C), Color(0xFFC23A26), Color(0xFFA92F1E)];
  static const changedDark = [Color(0xFFF4886F), Color(0xFFD94933), Color(0xFFBC3B27)];
}

/// One glaze: three gradient stops (lightest end first), the ink for text and icons on it, and the colour of text-sized
/// accents (a toast action) of the same hue.
class GlazeTones {
  const GlazeTones({required this.a, required this.b, required this.c, required this.ink, required this.text});
  final Color a, b, c, ink, text;
  List<Color> get stops => [a, b, c];
}

/// The two glazes MAT-04 derives from the seed: [action] (primary) is the main action; [on] (tertiary) is "on / selected /
/// in effect". Their hues are about 60 degrees apart, so emphasis is not one colour.
class GlazeSet {
  const GlazeSet({required this.action, required this.on});
  final GlazeTones action, on;
}

/// MAT-04 default seed (iOS, Android below 12, or dynamic colour off).
const Color kDefaultSeed = Color(0xFF2F6656);

/// Glaze tones of a TonalSpot scheme: light 45 / 40 / 33 with white ink; dark 85 / 78 / 70 with the tone-20 ink.
/// On Android 12+ pass the system's primary seed; elsewhere [kDefaultSeed].
GlazeSet buildGlaze(Color seed, {required bool dark, bool flat = false}) {
  final scheme = SchemeTonalSpot(sourceColorHct: Hct.fromInt(seed.toARGB32()), isDark: dark, contrastLevel: 0);
  Color p(int tone) => Color(scheme.primaryPalette.get(tone));
  Color t(int tone) => Color(scheme.tertiaryPalette.get(tone));
  // increase-contrast: one flat tone (light 30, dark 90), ink white / tone 10 (material.md 3)
  final tones = flat ? (dark ? const [90, 90, 90] : const [30, 30, 30]) : (dark ? const [85, 78, 70] : const [45, 40, 33]);
  return GlazeSet(
    action: GlazeTones(
      a: p(tones[0]),
      b: p(tones[1]),
      c: p(tones[2]),
      ink: dark ? p(flat ? 10 : 20) : const Color(0xFFFFFFFF),
      text: dark ? p(85) : p(40),
    ),
    on: GlazeTones(
      a: t(tones[0]),
      b: t(tones[1]),
      c: t(tones[2]),
      ink: dark ? t(flat ? 10 : 20) : const Color(0xFFFFFFFF),
      text: dark ? t(85) : t(40),
    ),
  );
}

/// MAT-01 radii in dp / pt (one number for both platforms), as outer / gap / inner. Inner = outer - gap (concentric).
/// Draw them with a superellipse border; see docs/design/ui/geometry.md for the Flutter caveats.
class MatRadii {
  static const double panel = 34, panelGap = 12, panelInner = 22;
  static const double dock = 26, dockGap = 5, dockItem = 21;
  static const double segment = 16, segmentGap = 3, segmentItem = 13;
  static const double menu = 22, menuGap = 6, menuItem = 16;
  static const double dialog = 34, card = 26, chip = 14, topButton = 22, cta = 22, tile = 16, thumb = 8, badge = 8;
  static const double paperInfo = 10, paperToast = 8;

  /// Concentric inner radius.
  static double inner(double outer, double gap) => outer - gap;
}

/// MAT-07 brush curve (the CSS `linear()` points of the prototype): slow start, fast middle, a blunt end that passes the
/// target by about 1 % near 80 % and settles back. Piecewise linear between the points.
class BrushCurve extends Curve {
  const BrushCurve();

  /// (progress, value) pairs; the first is (0, 0), the last (1, 1).
  static const points = <(double, double)>[
    (0.0, 0.0),
    (0.10, 0.012),
    (0.18, 0.045),
    (0.26, 0.12),
    (0.36, 0.3),
    (0.47, 0.58),
    (0.58, 0.82),
    (0.68, 0.95),
    (0.80, 1.012),
    (0.89, 1.006),
    (1.0, 1.0),
  ];

  @override
  double transformInternal(double t) {
    for (var i = 1; i < points.length; i++) {
      final (x1, y1) = points[i];
      if (t <= x1) {
        final (x0, y0) = points[i - 1];
        return y0 + (y1 - y0) * ((t - x0) / (x1 - x0));
      }
    }
    return 1.0;
  }
}

/// MAT-07 motion values.
class MatMotion {
  static const brush = BrushCurve();

  /// Press: down fast, back steady, never bounce; a quick tap still shows the pressed state for [minPressVisible].
  static const pressDown = Duration(milliseconds: 70), pressUp = Duration(milliseconds: 180);
  static const minPressVisible = Duration(milliseconds: 80);

  /// A knob / handle sliding to a new value.
  static const knob = Duration(milliseconds: 460);

  /// Dock / segment indicator: 370 ms + 60 ms per cell crossed.
  static Duration indicator(int cells) => Duration(milliseconds: 370 + 60 * cells.abs());

  /// Dry-brush trail attached to the indicator's trailing edge: reaches back [trailLagMs] in time, dries over [trailDryMs] after the
  /// move, at most [trailPeakOpacity] strong (colour of the raised block). Softened on owner feedback 2026-12-11.
  static const trailLagMs = 110.0, trailDryMs = 120.0, trailPeakOpacity = 0.28;

  /// Glaze appearing (fade) and the one sheen that passes through it.
  static const glazeFade = Duration(milliseconds: 250), sheen = Duration(milliseconds: 770);

  /// A switch knob sliding (brush curve).
  static const switchKnob = Duration(milliseconds: 260);

  /// Interruptible springs of the editor tiers (docs/design/ui/motion.md): the old tiers' stiffness, damping raised to
  /// critical (c = 2 * sqrt(k), mass 1), so nothing overshoots. Index 0 small, 1 medium, 2 large.
  static const stiffness = [1100.0, 600.0, 200.0];
  static SpringDescription spring(int tier) =>
      SpringDescription.withDampingRatio(mass: 1, stiffness: stiffness[tier], ratio: 1.0);
}
