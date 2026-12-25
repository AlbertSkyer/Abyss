// 曜石靛光（Obsidian Indigo）表面样式维护约定与修改风险提示：
// 改动本文件的颜色、边框、阴影或卡片渐变区间前，请先核对以下联动影响并确认改动风险：
// 1. 视觉联动平衡：前景色阶、0.5px 物理像素细边、分组磨砂卡片顶部 72px 定高柔光
//    （`frostedCardGradient`）、悬停微光透明度与两层阴影深度是整体配套调校的；单独修改
//    其中一项可能导致高矮卡片明暗跳变、边框叠粗或暗底对比度退化，请结合真实桌面渲染复核。
// 2. 作用域与退化兼容：保持 `ThemeSurfaceStyle.current == null` 严格短路，确保
//    Bao Dark / Bao Light 与第三方扩展主题不受影响，并保留减弱动态
//    （`MediaQuery.disableAnimations`）和高对比度模式退化。
// 3. 回归验证：任何修改后请运行 `flutter test test/theme/obsidian_indigo_theme_test.dart`
//    并在桌面端复核实际渲染效果。
//
// Maintenance invariants for the Obsidian Indigo surface style:
// Before modifying colors, rims, shadows, or gradient spans here, verify the
// cross-cutting trade-offs below and double-check visual/memory impact:
// 1. Visual balance: foreground contrast, 0.5px physical hairlines, the fixed
//    72px frosted-card top highlight (`frostedCardGradient`), specular alphas,
//    and two-layer shadow tiers are tuned together. Adjusting one token in
//    isolation can cause brightness jumps between short/tall cards, doubled
//    strokes, or contrast regressions—review real desktop captures first.
// 2. Scope & fallback: keep `ThemeSurfaceStyle.current == null` strictly
//    short-circuited so Bao Dark, Bao Light, and extension themes remain
//    unaffected, and preserve `MediaQuery.disableAnimations` and high-contrast
//    fallbacks.
// 3. Verification: run `flutter test test/theme/obsidian_indigo_theme_test.dart`
//    and verify real desktop rendering after any change.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import 'workbench_theme.dart';

/// Vertical linear gradient whose color transition finishes within a fixed
/// logical height [span] (clamped to the painted box height for short strips),
/// then clamps smoothly to the bottom color so short and tall cards share the
/// exact same body luminance.
@immutable
class _FixedSpanVerticalGradient extends LinearGradient {
  const _FixedSpanVerticalGradient({required super.colors, required this.span})
    : super(begin: Alignment.topCenter, end: Alignment.bottomCenter);

  final double span;

  @override
  ui.Shader createShader(Rect rect, {TextDirection? textDirection}) {
    final endY = math.min(rect.bottom, rect.top + span);
    if (rect.isEmpty || !endY.isFinite || endY <= rect.top) {
      return super.createShader(rect, textDirection: textDirection);
    }
    return ui.Gradient.linear(
      Offset(rect.left, rect.top),
      Offset(rect.left, endY),
      colors,
      stops,
      ui.TileMode.clamp,
    );
  }

  static _FixedSpanVerticalGradient? _lerpFixed(
    _FixedSpanVerticalGradient a,
    _FixedSpanVerticalGradient b,
    double t,
  ) {
    if (a.colors.length != b.colors.length) return null;
    return _FixedSpanVerticalGradient(
      colors: [
        for (var i = 0; i < a.colors.length; i++)
          Color.lerp(a.colors[i], b.colors[i], t)!,
      ],
      span: ui.lerpDouble(a.span, b.span, t) ?? b.span,
    );
  }

  @override
  Gradient? lerpFrom(Gradient? a, double t) => a is _FixedSpanVerticalGradient
      ? _lerpFixed(a, this, t)
      : super.lerpFrom(a, t);

  @override
  Gradient? lerpTo(Gradient? b, double t) => b is _FixedSpanVerticalGradient
      ? _lerpFixed(this, b, t)
      : super.lerpTo(b, t);

  @override
  bool operator ==(Object other) =>
      other is _FixedSpanVerticalGradient &&
      other.span == span &&
      super == other;

  @override
  int get hashCode => Object.hash(super.hashCode, span);
}

/// Size tier for cursor-tracked specular hover highlights.
enum SpecularScale { micro, compact, surface }

/// Resolved specular parameters for a given [SpecularScale], widget [Size],
/// and selection state.
@immutable
class SpecularMetrics {
  const SpecularMetrics({
    required this.radius,
    required this.strokeWidth,
    required this.peakAlpha,
    required this.midAlpha,
    required this.restRimAlpha,
    required this.surfaceGlowAlpha,
  });

  final double radius, strokeWidth, peakAlpha, midAlpha;
  final double restRimAlpha, surfaceGlowAlpha;

  factory SpecularMetrics.resolve(
    SpecularScale scale,
    Size size, {
    required bool selected,
  }) {
    final s = math.max(1.0, size.shortestSide);
    final l = math.max(1.0, size.longestSide);
    return switch (scale) {
      SpecularScale.micro => SpecularMetrics(
        radius: (s * 0.78).clamp(12.0, 22.0),
        strokeWidth: 0.85,
        peakAlpha: selected ? 0.22 : 0.18,
        midAlpha: selected ? 0.11 : 0.09,
        restRimAlpha: 0.0,
        surfaceGlowAlpha: 0.035,
      ),
      SpecularScale.compact => SpecularMetrics(
        radius: (l * 0.56).clamp(84.0, 148.0),
        strokeWidth: 1.0,
        peakAlpha: selected ? 0.28 : 0.25,
        midAlpha: selected ? 0.15 : 0.13,
        restRimAlpha: 0.0,
        surfaceGlowAlpha: selected ? 0.055 : 0.048,
      ),
      SpecularScale.surface => SpecularMetrics(
        radius: (s * 0.54).clamp(185.0, 240.0),
        strokeWidth: 1.0,
        peakAlpha: 0.48,
        midAlpha: 0.27,
        restRimAlpha: 0.0,
        surfaceGlowAlpha: 0.0,
      ),
    };
  }
}

BoxShadow _sh(int c, [double b = 0, double sp = 0, double dy = 0]) => BoxShadow(
  color: Color(c),
  blurRadius: b,
  spreadRadius: sp,
  offset: Offset(0, dy),
);

/// Optional visual surface specification active only for themes that opt in.
///
/// For all other color themes, [current] returns `null` so shared UI
/// primitives short-circuit with zero extra paint or widget overhead.
@immutable
class ThemeSurfaceStyle {
  ThemeSurfaceStyle._({
    required this.themeId,
    required this.accent,
    required this.rimColors,
    required this.topHighlightColor,
    required this.topHighlightFlankColor,
    required this.innerTopHighlightColor,
    required this.specularPeakColor,
    required this.surfaceGlowColor,
    required this.cardSurfaceColors,
    required this.cardFrostedColors,
    required this.frostedCardTop,
    required this.frostedCardBody,
    required this.cardTopAuraColor,
    required this.cardHeaderDividerColor,
    required this.listFocusOutlineColor,
    required this.compactPillHoverRimTop,
    required this.compactPillHoverRimBottom,
    required this.compactPillSpecularPeakColor,
    required this.tabTopGlowCore,
    required this.tabTopGlowFlank,
    required this.tabActiveRimTop,
    required this.tabActiveRimBottom,
    required this.composerSurfaceTop,
    required this.composerSurfaceBottom,
    required this.composerFrostedTop,
    required this.composerFrostedBottom,
    required this.composerRimTop,
    required this.composerRimBottom,
    required this.composerFocusedInnerHighlight,
    required this.focusedRingTopColor,
    required this.focusedRingBottomColor,
    required this.focusedGlowShadow,
    required this.runningBeamHaloShadow,
    required this.popoverSurfaceTop,
    required this.popoverSurfaceBottom,
    required this.popoverBlurredSurfaceTop,
    required this.popoverBlurredSurfaceBottom,
    required this.bubbleSurfaceTop,
    required this.bubbleSurfaceBottom,
    required this.bubbleRimTop,
    required this.bubbleRimBottom,
    required this.glassButtonTop,
    required this.glassButtonBottom,
    required this.glassButtonHoverTop,
    required this.glassButtonHoverBottom,
    required this.iconButtonHoverTop,
    required this.iconButtonHoverBottom,
    required this.activeTabTop,
    required this.activeTabBottom,
    required this.tabHoverTop,
    required this.tabHoverBottom,
    required this.tabHoverRimTop,
    required this.tabHoverRimBottom,
    required this.rowHoverTop,
    required this.rowHoverBottom,
    required this.hoverFillStart,
    required this.hoverFillEnd,
    required this.hoverRimTop,
    required this.hoverRimBottom,
    required this.selectedArcColors,
    required this.selectedRadialGlow,
    required this.selectedFillStart,
    required this.selectedFillEnd,
    required this.selectedOutlineTop,
    required this.selectedOutlineBottom,
    required this.menuSelectedFillStart,
    required this.menuSelectedFillEnd,
    required this.menuSelectedRimTop,
    required this.menuSelectedRimBottom,
    required this.sendButtonTop,
    required this.sendButtonBottom,
    required this.sendButtonInnerHighlight,
    required this.sendButtonShadows,
    required this.stopButtonFill,
    required this.stopButtonBorder,
    required this.stopButtonForeground,
    required this.runningBeamColors,
    required this.sparkCoreColor,
    required this.sparkMidColor,
    required this.pixelLoaderColor,
    required this.shimmerPeakColor,
    required this.inlineCodeFillColor,
    required this.inlineCodeBorderColor,
    required this.statusWarnGlowColor,
    required this.ambientColors,
    required this.backdropTopScrimHeight,
    required this.backdropTopScrimColors,
    required this.elev1Shadows,
    required this.elev2Shadows,
    required this.islandShadows,
    required this.menuShadows,
    required this.elev3Shadows,
    required this.composerIdleShadows,
    required this.composerFocusedShadows,
    required this.composerRunningShadows,
    this.cardFrostedHorizontalColors,
    this.cardFrostedHorizontalStops,
    this.backdropArtworkAsset,
    this.backdropArtworkOpacity = 0.0,
    this.celestialFiligreeColor,
    this.celestialFiligreeAccentColor,
  });

  static const _w14 = Color(0x14FFFFFF);
  static const _warm12 = Color(0x12FFF4E8);
  static const _warm14 = Color(0x14FFF4E8);

  final Color accent;
  final String themeId;

  // Rim, specular, and card surfaces.
  final double rimStrokeWidth = 0.5;
  final double selectedArcStrokeWidth = 1.2;
  double rimStrokeWidthFor(double devicePixelRatio) => rimStrokeWidth < 0.99
      ? (1.0 / (devicePixelRatio > 0 ? devicePixelRatio : 1.0)).clamp(
          rimStrokeWidth,
          1.0,
        )
      : rimStrokeWidth;

  final Color listFocusOutlineColor;
  final subtleStrokeColor = const Color(0x1EFFFFFF);
  final segmentedTrackTop = const Color(0x52080A10);
  final segmentedTrackBottom = const Color(0x660B0E16);
  final segmentedTrackRimTop = const Color(0x1CFFFFFF);
  final segmentedTrackRimBottom = const Color(0x0AFFFFFF);
  final Color compactPillHoverRimTop;
  final Color compactPillHoverRimBottom;
  final Color compactPillSpecularPeakColor;

  /// Focus outline border for list/completion rows: returns `null` for
  /// selected rows on optical non-high-contrast themes (so they keep the
  /// unified gradient hairline without an extra solid ring), switches to a
  /// refined hairline for unfocused-selection keyboard focus, and preserves
  /// [fallback] elsewhere.
  static Border? focusOutlineBorder(
    BuildContext context, {
    required Color fallback,
    required bool selected,
  }) {
    final s = current;
    if (s == null || themeColors.highContrast) {
      return Border.all(color: fallback);
    }
    if (selected) return null;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    return Border.all(
      color: s.listFocusOutlineColor,
      width: s.rimStrokeWidthFor(dpr),
    );
  }

  /// Subtle hairline border for secondary tags, code wells, and preview boxes
  /// on optical non-high-contrast themes, preserving [fallback] elsewhere.
  static Border subtleOutlineBorder(
    BuildContext context, {
    required Color fallback,
  }) {
    final s = current;
    if (s == null || themeColors.highContrast) {
      return Border.all(color: fallback);
    }
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    return Border.all(
      color: s.subtleStrokeColor,
      width: s.rimStrokeWidthFor(dpr),
    );
  }

  final List<Color> rimColors;
  final Color topHighlightColor;
  final Color topHighlightFlankColor;
  final Color innerTopHighlightColor;
  final Color specularPeakColor;
  final Color surfaceGlowColor;
  final List<Color> cardSurfaceColors;
  final List<Color> cardFrostedColors;
  final List<Color>? cardFrostedHorizontalColors;
  final List<double>? cardFrostedHorizontalStops;
  final Color frostedCardTop;
  final Color frostedCardBody;
  final double frostedCardTopSpan = 72.0;
  final Color cardTopAuraColor;
  final Color cardHeaderDividerColor;
  Color get rimTopColor => rimColors[0];
  Color get specularMidColor => accent;
  Color get cardSurfaceTop => cardSurfaceColors[0];
  Color get cardSurfaceMid => cardSurfaceColors[1];
  Color get cardFrostedTop => cardFrostedColors[0];
  Color get cardFrostedBottom => cardFrostedColors[2];

  // Optional themed character artwork backdrop and hairline corner filigree.
  final String? backdropArtworkAsset;
  final double backdropArtworkOpacity;
  final Color? celestialFiligreeColor;
  final Color? celestialFiligreeAccentColor;

  late final LinearGradient _frostedCardRestGradient =
      _FixedSpanVerticalGradient(
        colors: [frostedCardTop, frostedCardBody],
        span: frostedCardTopSpan,
      );
  late final LinearGradient _frostedCardHoverGradient =
      _FixedSpanVerticalGradient(
        colors: [
          Color.alphaBlend(rowHoverTop, frostedCardTop),
          Color.alphaBlend(rowHoverBottom, frostedCardBody),
        ],
        span: frostedCardTopSpan,
      );

  /// Cached fixed-span top-to-body gradient for grouped frosted cards.
  LinearGradient frostedCardGradient({bool hovered = false}) =>
      hovered ? _frostedCardHoverGradient : _frostedCardRestGradient;

  // Tabs, composer, popovers, and bubbles.
  final Color tabTopGlowCore;
  final Color tabTopGlowFlank;
  final Color tabActiveRimTop;
  final Color tabActiveRimBottom;
  final Color composerSurfaceTop;
  final Color composerSurfaceBottom;
  final Color composerFrostedTop;
  final Color composerFrostedBottom;
  final Color composerRimTop;
  final Color composerRimBottom;
  final Color composerFocusedInnerHighlight;
  final Color focusedRingTopColor;
  final Color focusedRingBottomColor;
  final BoxShadow focusedGlowShadow;
  final BoxShadow runningBeamHaloShadow;
  final Color popoverSurfaceTop;
  final Color popoverSurfaceBottom;
  final Color popoverBlurredSurfaceTop;
  final Color popoverBlurredSurfaceBottom;
  final double popoverBlurSigma = 16.0;
  final Color bubbleSurfaceTop;
  final Color bubbleSurfaceBottom;
  final Color bubbleRimTop;
  final Color bubbleRimBottom;

  // Interactive controls, selection, and accents.
  final Color glassButtonTop;
  final Color glassButtonBottom;
  final Color glassButtonHoverTop;
  final Color glassButtonHoverBottom;
  final Color iconButtonHoverTop;
  final Color iconButtonHoverBottom;
  final Color activeTabTop;
  final Color activeTabBottom;
  final Color tabHoverTop;
  final Color tabHoverBottom;
  final Color tabHoverRimTop;
  final Color tabHoverRimBottom;
  final Color rowHoverTop;
  final Color rowHoverBottom;
  final Color hoverFillStart;
  final Color hoverFillEnd;
  final Color hoverRimTop;
  final Color hoverRimBottom;
  final List<Color> selectedArcColors;
  final Color selectedRadialGlow;
  final Color selectedFillStart;
  final Color selectedFillEnd;
  final Color selectedOutlineTop;
  final Color selectedOutlineBottom;
  final Color menuSelectedFillStart;
  final Color menuSelectedFillEnd;
  final Color menuSelectedRimTop;
  final Color menuSelectedRimBottom;
  final Color sendButtonTop;
  final Color sendButtonBottom;
  final Color sendButtonInnerHighlight;
  final List<BoxShadow> sendButtonShadows;
  final Color stopButtonFill;
  final Color stopButtonBorder;
  final Color stopButtonForeground;
  final List<Color> runningBeamColors;
  final Color sparkCoreColor;
  final Color sparkMidColor;
  final Color pixelLoaderColor;
  final Color shimmerPeakColor;
  final Color inlineCodeFillColor;
  final Color inlineCodeBorderColor;
  final Color statusWarnGlowColor;
  final List<Color> ambientColors;
  final double backdropTopScrimHeight;
  final List<Color> backdropTopScrimColors;
  List<double> get backdropTopScrimStops => const [
    0.00,
    0.15,
    0.25,
    0.40,
    0.55,
    0.72,
    0.88,
    1.00,
  ];
  Color get selectedTimeColor => accent;
  Color get sparkOuterColor => accent;
  Color get shimmerAccentColor => accent;

  // Elevation shadows (tight contact + near ambient stacks by surface role).
  final List<BoxShadow> elev1Shadows;
  final List<BoxShadow> elev2Shadows;
  final List<BoxShadow> islandShadows;
  final List<BoxShadow> menuShadows;
  final List<BoxShadow> elev3Shadows;
  final List<BoxShadow> composerIdleShadows;
  final List<BoxShadow> composerFocusedShadows;
  final List<BoxShadow> composerRunningShadows;
  late final List<BoxShadow> _elev2HighlightedShadows = List.unmodifiable([
    focusedGlowShadow,
    ...elev2Shadows,
  ]);
  late final List<BoxShadow> _menuHighlightedShadows = List.unmodifiable([
    focusedGlowShadow,
    ...menuShadows,
  ]);
  late final List<BoxShadow> _elev3HighlightedShadows = List.unmodifiable([
    focusedGlowShadow,
    ...elev3Shadows,
  ]);

  /// Returns a cached [focusedGlowShadow]-prefixed copy for built-in tiers so
  /// highlighted dialog/menu rebuilds avoid per-frame shadow list allocations.
  List<BoxShadow> highlightedShadowsFor(List<BoxShadow> base) {
    if (identical(base, elev3Shadows)) return _elev3HighlightedShadows;
    if (identical(base, menuShadows)) return _menuHighlightedShadows;
    if (identical(base, elev2Shadows)) return _elev2HighlightedShadows;
    return [focusedGlowShadow, ...base];
  }

  static final obsidianIndigo = ThemeSurfaceStyle._(
    themeId: ThemeSettingDefaults.colorThemeObsidianIndigo,
    accent: const Color(0xFF808FFF),
    listFocusOutlineColor: const Color(0x78A7B2FF),
    compactPillHoverRimTop: const Color(0x0FA7B2FF),
    compactPillHoverRimBottom: const Color(0x05808FFF),
    compactPillSpecularPeakColor: const Color(0xFFC8D0FF),
    rimColors: const [
      Color(0x24FFFFFF),
      Color(0x11FFFFFF),
      Color(0x07FFFFFF),
    ],
    topHighlightColor: const Color(0x3CE1E6FF),
    topHighlightFlankColor: const Color(0x2B808FFF),
    innerTopHighlightColor: const Color(0x34E1E6FF),
    specularPeakColor: const Color(0xFFF0F4FF),
    surfaceGlowColor: const Color(0xFFA7B2FF),
    cardSurfaceColors: const [
      Color(0xFF11141C),
      Color(0xFF0E1015),
      Color(0xFF0C0E13),
    ],
    cardFrostedColors: const [
      Color(0xC2131722),
      Color(0xCF0E1017),
      Color(0xDB0C0E14),
    ],
    frostedCardTop: const Color(0xC8121622),
    frostedCardBody: const Color(0xD40F121B),
    cardTopAuraColor: const Color(0x1E808FFF),
    cardHeaderDividerColor: const Color(0x0DFFFFFF),
    tabTopGlowCore: const Color(0x6BD7DEFF),
    tabTopGlowFlank: const Color(0x36808FFF),
    tabActiveRimTop: const Color(0x30FFFFFF),
    tabActiveRimBottom: const Color(0x24FFFFFF),
    composerSurfaceTop: const Color(0xFF1B1F2A),
    composerSurfaceBottom: const Color(0xFF151822),
    composerFrostedTop: const Color(0xEB191F2E),
    composerFrostedBottom: const Color(0xF2121521),
    composerRimTop: const Color(0x2BFFFFFF),
    composerRimBottom: const Color(0x10FFFFFF),
    composerFocusedInnerHighlight: const Color(0x17FFFFFF),
    focusedRingTopColor: const Color(0x59A7B2FF),
    focusedRingBottomColor: const Color(0x26808FFF),
    focusedGlowShadow: _sh(0x3D808FFF, 24, -6),
    runningBeamHaloShadow: _sh(0x2B808FFF, 24, -8),
    popoverSurfaceTop: const Color(0xFF181C28),
    popoverSurfaceBottom: const Color(0xFF11141E),
    popoverBlurredSurfaceTop: const Color(0xD1181C28),
    popoverBlurredSurfaceBottom: const Color(0xDB11141E),
    bubbleSurfaceTop: const Color(0xEB1C212E),
    bubbleSurfaceBottom: const Color(0xF0161A25),
    bubbleRimTop: const Color(0x26FFFFFF),
    bubbleRimBottom: const Color(0x0EFFFFFF),
    glassButtonTop: _w14,
    glassButtonBottom: const Color(0x0CFFFFFF),
    glassButtonHoverTop: const Color(0x1CFFFFFF),
    glassButtonHoverBottom: const Color(0x11FFFFFF),
    iconButtonHoverTop: _w14,
    iconButtonHoverBottom: const Color(0x0BFFFFFF),
    activeTabTop: const Color(0x16FFFFFF),
    activeTabBottom: const Color(0x0EFFFFFF),
    tabHoverTop: const Color(0x0CFFFFFF),
    tabHoverBottom: const Color(0x06FFFFFF),
    tabHoverRimTop: const Color(0x18FFFFFF),
    tabHoverRimBottom: const Color(0x0DFFFFFF),
    rowHoverTop: const Color(0x0CE0E6FF),
    rowHoverBottom: const Color(0x06C8D2FF),
    hoverFillStart: const Color(0x16808FFF),
    hoverFillEnd: const Color(0x09D8E0FF),
    hoverRimTop: const Color(0x24A7B2FF),
    hoverRimBottom: const Color(0x0F808FFF),
    selectedArcColors: const [
      Color(0xF5F4F7FF),
      Color(0xC7B0BCFF),
      Color(0x5C808FFF),
      Color(0x12808FFF),
      Color(0x00808FFF),
    ],
    selectedRadialGlow: const Color(0x36808FFF),
    selectedFillStart: const Color(0x1F808FFF),
    selectedFillEnd: const Color(0x08FFFFFF),
    selectedOutlineTop: const Color(0x2BA7B2FF),
    selectedOutlineBottom: const Color(0x12808FFF),
    menuSelectedFillStart: const Color(0x1C808FFF),
    menuSelectedFillEnd: const Color(0x07FFFFFF),
    menuSelectedRimTop: const Color(0x2DA7B2FF),
    menuSelectedRimBottom: const Color(0x12808FFF),
    sendButtonTop: const Color(0xFF6E7AE2),
    sendButtonBottom: const Color(0xFF5E6AD2),
    sendButtonInnerHighlight: const Color(0x38FFFFFF),
    sendButtonShadows: List.unmodifiable([
      _sh(0x38000000, 1.5, 0, 1),
      _sh(0x33808FFF, 4.0, -1, 1.5),
    ]),
    stopButtonFill: const Color(0x26F2727D),
    stopButtonBorder: const Color(0x61F2727D),
    stopButtonForeground: const Color(0xFFF2727D),
    runningBeamColors: const [
      Color(0x00808FFF),
      Color(0x1C808FFF),
      Color(0x59808FFF),
      Color(0xB3A7B2FF),
      Color(0xD9E8EDFF),
      Color(0x8FA7B2FF),
      Color(0x24808FFF),
      Color(0x00808FFF),
    ],
    sparkCoreColor: const Color(0xFFFFFFFF),
    sparkMidColor: const Color(0xFFB5BFFF),
    pixelLoaderColor: const Color(0xFF9AA6FF),
    shimmerPeakColor: const Color(0xFFF4F6FA),
    inlineCodeFillColor: const Color(0x17808FFF),
    inlineCodeBorderColor: const Color(0x29808FFF),
    statusWarnGlowColor: const Color(0x6BF2C063),
    ambientColors: const [
      Color(0x14808FFF),
      Color(0x2E5E6AD2),
      Color(0x215698E8),
      Color(0x1A705CD2),
    ],
    // Light translucent top scrim over the full-bleed backdrop: anchors the
    // title bar with subtle darkening (#3D06070A across 64px) while letting the
    // ambient glow naturally bleed through, easing to transparent with zero seam.
    backdropTopScrimHeight: 64.0,
    backdropTopScrimColors: const [
      Color(0x3D06070A),
      Color(0x3906070A),
      Color(0x3206070A),
      Color(0x2706070A),
      Color(0x1906070A),
      Color(0x0B06070A),
      Color(0x0206070A),
      Color(0x0006070A),
    ],
    elev1Shadows: List.unmodifiable([
      _sh(0x6B000000, 1, 0, 1),
    ]),
    elev2Shadows: List.unmodifiable([
      _sh(0x61000000, 2, 0, 1),
      _sh(0x6B00020A, 10, -2, 4),
    ]),
    islandShadows: List.unmodifiable([
      _sh(0x73000000, 2, 0, 1),
      _sh(0x7800020A, 14, -3, 6),
    ]),
    menuShadows: List.unmodifiable([
      _sh(0x6E000000, 4, 0, 1),
      _sh(0x7A00020A, 16, -3, 8),
    ]),
    elev3Shadows: List.unmodifiable([
      _sh(0x78000000, 6, 0, 2),
      _sh(0x8C00020A, 24, -4, 12),
    ]),
    composerIdleShadows: List.unmodifiable([
      _sh(0x6B000000, 2, 0, 1),
      _sh(0x7500020A, 12, -2, 5),
    ]),
    composerFocusedShadows: List.unmodifiable([
      _sh(0x3D808FFF, 24, -6),
      _sh(0x73000000, 4, 0, 2),
      _sh(0x8000020A, 16, -3, 8),
    ]),
    composerRunningShadows: List.unmodifiable([
      _sh(0x2B808FFF, 24, -8),
      _sh(0x6B000000, 2, 0, 1),
      _sh(0x7500020A, 12, -2, 5),
    ]),
  );

  /// Shaula (Pleiades Watchtower) optical surface style: warm obsidian glass,
  /// amber-orange primary glow, emerald eye accents, Hell's Snipe running beam,
  /// subtle hairline corner filigrees, and official standing artwork backdrop.
  static final obsidianShaula = ThemeSurfaceStyle._(
    themeId: ThemeSettingDefaults.colorThemeObsidianShaula,
    accent: const Color(0xFFFF8A3D),
    listFocusOutlineColor: const Color(0x78FFB680),
    compactPillHoverRimTop: const Color(0x0FFFB680),
    compactPillHoverRimBottom: const Color(0x05FF8A3D),
    compactPillSpecularPeakColor: const Color(0xFFFFE2C2),
    rimColors: const [
      Color(0x24FFF4E8),
      Color(0x11FFF4E8),
      Color(0x07FFF4E8),
    ],
    topHighlightColor: const Color(0x3CFFDFC2),
    topHighlightFlankColor: const Color(0x2BFF8A3D),
    innerTopHighlightColor: const Color(0x34FFDFC2),
    specularPeakColor: const Color(0xFFFFF6EB),
    surfaceGlowColor: const Color(0xFFFFB680),
    cardSurfaceColors: const [
      Color(0xFF15110E),
      Color(0xFF100D0B),
      Color(0xFF0C0908),
    ],
    cardFrostedColors: const [
      Color(0xBD16110E),
      Color(0xC4100D0B),
      Color(0xCF0C0908),
    ],
    frostedCardTop: const Color(0xC416110E),
    frostedCardBody: const Color(0xCF100D0B),
    cardFrostedHorizontalColors: const [
      Color(0xD416110E),
      Color(0xB0100D0B),
      Color(0x470C0908),
      Color(0x5C0C0908),
    ],
    cardFrostedHorizontalStops: const [0.0, 0.48, 0.80, 1.0],
    cardTopAuraColor: const Color(0x22FF8A3D),
    cardHeaderDividerColor: const Color(0x11FFF4E8),
    backdropArtworkAsset: 'assets/themes/shaula_standing.webp',
    backdropArtworkOpacity: 0.78,
    celestialFiligreeColor: const Color(0x57FFC48A),
    celestialFiligreeAccentColor: const Color(0xCCFFD8B3),
    tabTopGlowCore: const Color(0x80FFE2C2),
    tabTopGlowFlank: const Color(0x45FF8A3D),
    tabActiveRimTop: const Color(0x30FFF4E8),
    tabActiveRimBottom: const Color(0x22FFF4E8),
    composerSurfaceTop: const Color(0xFF1E1713),
    composerSurfaceBottom: const Color(0xFF15100E),
    composerFrostedTop: const Color(0xE81E1612),
    composerFrostedBottom: const Color(0xF0120D0B),
    composerRimTop: const Color(0x2BFFF4E8),
    composerRimBottom: const Color(0x10FFF4E8),
    composerFocusedInnerHighlight: const Color(0x1AFFF4E8),
    focusedRingTopColor: const Color(0x66FFB680),
    focusedRingBottomColor: const Color(0x2EFF8A3D),
    focusedGlowShadow: _sh(0x42FF8A3D, 24, -6),
    runningBeamHaloShadow: _sh(0x33FF8A3D, 24, -8),
    popoverSurfaceTop: const Color(0xFF1B1512),
    popoverSurfaceBottom: const Color(0xFF120E0C),
    popoverBlurredSurfaceTop: const Color(0xD41B1512),
    popoverBlurredSurfaceBottom: const Color(0xDE120E0C),
    bubbleSurfaceTop: const Color(0xE8221914),
    bubbleSurfaceBottom: const Color(0xF018120F),
    bubbleRimTop: const Color(0x26FFF4E8),
    bubbleRimBottom: const Color(0x0EFFF4E8),
    glassButtonTop: _warm14,
    glassButtonBottom: const Color(0x0CFFF4E8),
    glassButtonHoverTop: const Color(0x1EFFF4E8),
    glassButtonHoverBottom: const Color(0x12FFF4E8),
    iconButtonHoverTop: _warm14,
    iconButtonHoverBottom: const Color(0x0BFFF4E8),
    activeTabTop: const Color(0x18FFF4E8),
    activeTabBottom: const Color(0x0EFFF4E8),
    tabHoverTop: const Color(0x0CFFF4E8),
    tabHoverBottom: const Color(0x06FFF4E8),
    tabHoverRimTop: const Color(0x18FFF4E8),
    tabHoverRimBottom: const Color(0x0DFFF4E8),
    rowHoverTop: _warm12,
    rowHoverBottom: const Color(0x09FFF4E8),
    hoverFillStart: const Color(0x16FF8A3D),
    hoverFillEnd: const Color(0x09FFF4E8),
    hoverRimTop: const Color(0x26FFB680),
    hoverRimBottom: const Color(0x10FF8A3D),
    selectedArcColors: const [
      Color(0xFAFFF8EE),
      Color(0xD6FFB680),
      Color(0x66FF8A3D),
      Color(0x16FF8A3D),
      Color(0x00FF8A3D),
    ],
    selectedRadialGlow: const Color(0x38FF8A3D),
    selectedFillStart: const Color(0x26FF8A3D),
    selectedFillEnd: const Color(0x0AFFF4E8),
    selectedOutlineTop: const Color(0x38FFB680),
    selectedOutlineBottom: const Color(0x16FF8A3D),
    menuSelectedFillStart: const Color(0x20FF8A3D),
    menuSelectedFillEnd: const Color(0x08FFF4E8),
    menuSelectedRimTop: const Color(0x32FFB680),
    menuSelectedRimBottom: const Color(0x14FF8A3D),
    sendButtonTop: const Color(0xFFF57F38),
    sendButtonBottom: const Color(0xFFD65B1C),
    sendButtonInnerHighlight: const Color(0x42FFFFFF),
    sendButtonShadows: List.unmodifiable([
      _sh(0x3D000000, 1.5, 0, 1),
      _sh(0x47FF8A3D, 4.0, -1, 1.5),
    ]),
    stopButtonFill: const Color(0x26F25C69),
    stopButtonBorder: const Color(0x66F25C69),
    stopButtonForeground: const Color(0xFFF25C69),
    runningBeamColors: const [
      Color(0x00FF8A3D),
      Color(0x24FF8A3D),
      Color(0x6BFF8A3D),
      Color(0xCCFFB680),
      Color(0xFAFFF9F0),
      Color(0xA6FFB680),
      Color(0x2BFF8A3D),
      Color(0x00FF8A3D),
    ],
    sparkCoreColor: const Color(0xFFFFFBF5),
    sparkMidColor: const Color(0xFFFFC294),
    pixelLoaderColor: const Color(0xFFFF9A52),
    shimmerPeakColor: const Color(0xFFFFF8EE),
    inlineCodeFillColor: const Color(0x1AFF8A3D),
    inlineCodeBorderColor: const Color(0x33FF8A3D),
    statusWarnGlowColor: const Color(0x6BF5CA7A),
    ambientColors: const [
      Color(0x18FF8A3D),
      Color(0x2AC95A1E),
      Color(0x1A3B6E8C),
      Color(0x163FB87F),
    ],
    backdropTopScrimHeight: 120.0,
    backdropTopScrimColors: const [
      Color(0xFF070505),
      Color(0xF1070505),
      Color(0xDA070505),
      Color(0xA7070505),
      Color(0x6C070505),
      Color(0x2E070505),
      Color(0x09070505),
      Color(0x00070505),
    ],
    elev1Shadows: List.unmodifiable([
      _sh(0x6B000000, 1, 0, 1),
    ]),
    elev2Shadows: List.unmodifiable([
      _sh(0x61000000, 2, 0, 1),
      _sh(0x6B080402, 10, -2, 4),
    ]),
    islandShadows: List.unmodifiable([
      _sh(0x73000000, 2, 0, 1),
      _sh(0x78080402, 14, -3, 6),
    ]),
    menuShadows: List.unmodifiable([
      _sh(0x6E000000, 4, 0, 1),
      _sh(0x7A080402, 16, -3, 8),
    ]),
    elev3Shadows: List.unmodifiable([
      _sh(0x78000000, 6, 0, 2),
      _sh(0x8C090503, 24, -4, 12),
    ]),
    composerIdleShadows: List.unmodifiable([
      _sh(0x6B000000, 2, 0, 1),
      _sh(0x75080402, 12, -2, 5),
    ]),
    composerFocusedShadows: List.unmodifiable([
      _sh(0x42FF8A3D, 24, -6),
      _sh(0x73000000, 4, 0, 2),
      _sh(0x80080402, 16, -3, 8),
    ]),
    composerRunningShadows: List.unmodifiable([
      _sh(0x33FF8A3D, 24, -8),
      _sh(0x6B000000, 2, 0, 1),
      _sh(0x75080402, 12, -2, 5),
    ]),
  );

  /// Made in Abyss world optical surface style: deep-sea obsidian glass,
  /// relic gold primary glow, forcefield emerald accents, Incinerator golden
  /// running beam, relic geometric corner filigrees, and epic Abyss scenery.
  static final obsidianAbyss = ThemeSurfaceStyle._(
    themeId: ThemeSettingDefaults.colorThemeObsidianAbyss,
    accent: const Color(0xFFE8B858),
    listFocusOutlineColor: const Color(0x78F2C96E),
    compactPillHoverRimTop: const Color(0x0FF2C96E),
    compactPillHoverRimBottom: const Color(0x05E8B858),
    compactPillSpecularPeakColor: const Color(0xFFFFE6B0),
    rimColors: const [
      Color(0x24FFF5E0),
      Color(0x11FFF5E0),
      Color(0x07FFF5E0),
    ],
    topHighlightColor: const Color(0x3CFFE6B0),
    topHighlightFlankColor: const Color(0x2B52B2FF),
    innerTopHighlightColor: const Color(0x34FFE6B0),
    specularPeakColor: const Color(0xFFFFF8E8),
    surfaceGlowColor: const Color(0xFFF2C96E),
    cardSurfaceColors: const [
      Color(0xFF101721),
      Color(0xFF0B1017),
      Color(0xFF080C12),
    ],
    cardFrostedColors: const [
      Color(0xBD0F1620),
      Color(0xC40B1017),
      Color(0xCF080C12),
    ],
    frostedCardTop: const Color(0xC40F1620),
    frostedCardBody: const Color(0xCF0B1017),
    cardFrostedHorizontalColors: const [
      Color(0xCC0A0F16),
      Color(0xA60A0F16),
      Color(0x36080D14),
      Color(0x4A080D14),
    ],
    cardFrostedHorizontalStops: const [0.0, 0.48, 0.80, 1.0],
    cardTopAuraColor: const Color(0x2252B2FF),
    cardHeaderDividerColor: const Color(0x14E8B858),
    backdropArtworkAsset: 'assets/themes/abyss_goblet.jpg',
    backdropArtworkOpacity: 0.86,
    celestialFiligreeColor: const Color(0x5CE8B858),
    celestialFiligreeAccentColor: const Color(0xD6FFE29E),
    tabTopGlowCore: const Color(0x88FFE6B0),
    tabTopGlowFlank: const Color(0x45E8B858),
    tabActiveRimTop: const Color(0x30FFF5E0),
    tabActiveRimBottom: const Color(0x22FFF5E0),
    composerSurfaceTop: const Color(0xFF141D29),
    composerSurfaceBottom: const Color(0xFF0D131C),
    composerFrostedTop: const Color(0xE8121A26),
    composerFrostedBottom: const Color(0xF00A0F16),
    composerRimTop: const Color(0x2BFFE6B0),
    composerRimBottom: const Color(0x10FFF5E0),
    composerFocusedInnerHighlight: const Color(0x1AFFF5E0),
    focusedRingTopColor: const Color(0x66F2C96E),
    focusedRingBottomColor: const Color(0x33E8B858),
    focusedGlowShadow: _sh(0x3DE8B858, 24, -6),
    runningBeamHaloShadow: _sh(0x36E8B858, 24, -8),
    popoverSurfaceTop: const Color(0xFF0F1722),
    popoverSurfaceBottom: const Color(0xFF090E15),
    popoverBlurredSurfaceTop: const Color(0xD40F1722),
    popoverBlurredSurfaceBottom: const Color(0xDE090E15),
    bubbleSurfaceTop: const Color(0xE816202D),
    bubbleSurfaceBottom: const Color(0xF00E151F),
    bubbleRimTop: const Color(0x26FFE6B0),
    bubbleRimBottom: const Color(0x0EFFF5E0),
    glassButtonTop: _warm14,
    glassButtonBottom: const Color(0x0CFFF5E0),
    glassButtonHoverTop: const Color(0x1EFFF5E0),
    glassButtonHoverBottom: const Color(0x12FFF5E0),
    iconButtonHoverTop: _warm14,
    iconButtonHoverBottom: const Color(0x0BFFF5E0),
    activeTabTop: const Color(0x18FFF5E0),
    activeTabBottom: const Color(0x0EFFF5E0),
    tabHoverTop: const Color(0x0CFFF5E0),
    tabHoverBottom: const Color(0x06FFF5E0),
    tabHoverRimTop: const Color(0x18FFF5E0),
    tabHoverRimBottom: const Color(0x0DFFF5E0),
    rowHoverTop: _warm12,
    rowHoverBottom: const Color(0x09FFF5E0),
    hoverFillStart: const Color(0x16E8B858),
    hoverFillEnd: const Color(0x09FFF5E0),
    hoverRimTop: const Color(0x26F2C96E),
    hoverRimBottom: const Color(0x10E8B858),
    selectedArcColors: const [
      Color(0xFAFFF9EA),
      Color(0xD6F2C96E),
      Color(0x66E8B858),
      Color(0x1A43D9AD),
      Color(0x00E8B858),
    ],
    selectedRadialGlow: const Color(0x36E8B858),
    selectedFillStart: const Color(0x26E8B858),
    selectedFillEnd: const Color(0x0A43D9AD),
    selectedOutlineTop: const Color(0x3DF2C96E),
    selectedOutlineBottom: const Color(0x18E8B858),
    menuSelectedFillStart: const Color(0x20E8B858),
    menuSelectedFillEnd: const Color(0x0843D9AD),
    menuSelectedRimTop: const Color(0x32F2C96E),
    menuSelectedRimBottom: const Color(0x14E8B858),
    sendButtonTop: const Color(0xFFF2C96E),
    sendButtonBottom: const Color(0xFFC68B24),
    sendButtonInnerHighlight: const Color(0x47FFFFFF),
    sendButtonShadows: List.unmodifiable([
      _sh(0x3D000000, 1.5, 0, 1),
      _sh(0x42E8B858, 4.0, -1, 1.5),
    ]),
    stopButtonFill: const Color(0x26F25C69),
    stopButtonBorder: const Color(0x66F25C69),
    stopButtonForeground: const Color(0xFFF25C69),
    runningBeamColors: const [
      Color(0x00E8B858),
      Color(0x26E8B858),
      Color(0x6BE8B858),
      Color(0xCCF2C96E),
      Color(0xFAFFF9EA),
      Color(0x9943D9AD),
      Color(0x2852B2FF),
      Color(0x00E8B858),
    ],
    sparkCoreColor: const Color(0xFFFFFBF0),
    sparkMidColor: const Color(0xFFF2C96E),
    pixelLoaderColor: const Color(0xFF43D9AD),
    shimmerPeakColor: const Color(0xFFFFF8E8),
    inlineCodeFillColor: const Color(0x1AE8B858),
    inlineCodeBorderColor: const Color(0x33E8B858),
    statusWarnGlowColor: const Color(0x6BF6D38B),
    ambientColors: const [
      Color(0x2252B2FF),
      Color(0x1CE8B858),
      Color(0x1A43D9AD),
      Color(0x16244A6E),
    ],
    backdropTopScrimHeight: 120.0,
    backdropTopScrimColors: const [
      Color(0xFF06090D),
      Color(0xF106090D),
      Color(0xDA06090D),
      Color(0xA706090D),
      Color(0x6C06090D),
      Color(0x2E06090D),
      Color(0x0906090D),
      Color(0x0006090D),
    ],
    elev1Shadows: List.unmodifiable([
      _sh(0x6B000000, 1, 0, 1),
    ]),
    elev2Shadows: List.unmodifiable([
      _sh(0x61000000, 2, 0, 1),
      _sh(0x6B03060B, 10, -2, 4),
    ]),
    islandShadows: List.unmodifiable([
      _sh(0x73000000, 2, 0, 1),
      _sh(0x7803060B, 14, -3, 6),
    ]),
    menuShadows: List.unmodifiable([
      _sh(0x6E000000, 4, 0, 1),
      _sh(0x7A03060B, 16, -3, 8),
    ]),
    elev3Shadows: List.unmodifiable([
      _sh(0x78000000, 6, 0, 2),
      _sh(0x8C04070D, 24, -4, 12),
    ]),
    composerIdleShadows: List.unmodifiable([
      _sh(0x6B000000, 2, 0, 1),
      _sh(0x7503060B, 12, -2, 5),
    ]),
    composerFocusedShadows: List.unmodifiable([
      _sh(0x3DE8B858, 24, -6),
      _sh(0x73000000, 4, 0, 2),
      _sh(0x8003060B, 16, -3, 8),
    ]),
    composerRunningShadows: List.unmodifiable([
      _sh(0x36E8B858, 24, -8),
      _sh(0x6B000000, 2, 0, 1),
      _sh(0x7503060B, 12, -2, 5),
    ]),
  );

  static const shimmerSweepDuration = Duration(milliseconds: 2400);
  // Constant stop positions so Skia reuses a single cached 5-stop gradient LUT
  // across frames instead of uploading a new texture every tick; the sweep
  // position moves purely via begin/end Alignment (uniform matrix).
  static const _shimmerStops = [
    0.0,
    0.31 / 0.91,
    0.42 / 0.91,
    0.55 / 0.91,
    1.0,
  ];

  LinearGradient shimmerGradient(
    Duration elapsed, {
    required Color base,
    required bool still,
  }) {
    if (still) return LinearGradient(colors: [base, base]);
    final p = shimmerSweepDuration.inMicroseconds;
    final k = -0.35 + ((elapsed.inMicroseconds % p) / p) * 1.90;
    return LinearGradient(
      begin: Alignment(-1.0 + 2.0 * (k - 0.55), 0.0),
      end: Alignment(-1.0 + 2.0 * (k + 0.36), 0.0),
      colors: [base, accent, accent, shimmerPeakColor, base],
      stops: _shimmerStops,
    );
  }

  static bool _cacheValid = false, _hookRegistered = false;
  static ThemeSurfaceStyle? _cachedStyle;

  /// Active surface style for the current theme, invalidated on theme switch.
  static ThemeSurfaceStyle? get current {
    if (_cacheValid) return _cachedStyle;
    if (!_hookRegistered) {
      _hookRegistered = true;
      WorkbenchThemeService.registerActiveThemeHook(() => _cacheValid = false);
    }
    _cacheValid = true;
    return _cachedStyle = forThemeId(
      WorkbenchThemeService.instance.colorTheme.settingsId,
    );
  }

  static ThemeSurfaceStyle? forThemeId(String themeId) {
    if (themeId == obsidianIndigo.themeId) return obsidianIndigo;
    if (themeId == obsidianShaula.themeId) return obsidianShaula;
    if (themeId == obsidianAbyss.themeId) return obsidianAbyss;
    return null;
  }
}
