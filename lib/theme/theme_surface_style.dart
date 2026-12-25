import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'workbench_theme.dart';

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
        peakAlpha: selected ? 0.28 : 0.24,
        midAlpha: selected ? 0.14 : 0.11,
        restRimAlpha: 0.0,
        surfaceGlowAlpha: 0.045,
      ),
      SpecularScale.compact => SpecularMetrics(
        radius: (l * 0.56).clamp(84.0, 148.0),
        strokeWidth: 1.0,
        peakAlpha: selected ? 0.52 : 0.38,
        midAlpha: selected ? 0.28 : 0.22,
        restRimAlpha: selected ? 0.0 : 0.09,
        surfaceGlowAlpha: selected ? 0.088 : 0.075,
      ),
      SpecularScale.surface => SpecularMetrics(
        radius: (s * 0.48).clamp(165.0, 215.0),
        strokeWidth: 1.0,
        peakAlpha: 0.40,
        midAlpha: 0.24,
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
  const ThemeSurfaceStyle._({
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
    required this.cardTopAuraColor,
    required this.cardHeaderDividerColor,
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
    required this.rowHoverTop,
    required this.rowHoverBottom,
    required this.selectedArcColors,
    required this.selectedRadialGlow,
    required this.selectedFillStart,
    required this.selectedFillEnd,
    required this.selectedOutlineTop,
    required this.selectedOutlineBottom,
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
    required this.backdropTopScrimColors,
    required this.elev1Shadows,
    required this.elev2Shadows,
    required this.elev3Shadows,
    this.cardFrostedHorizontalColors,
    this.cardFrostedHorizontalStops,
    this.backdropArtworkAsset,
    this.backdropArtworkOpacity = 0.0,
    this.celestialFiligreeColor,
    this.celestialFiligreeAccentColor,
  });

  static const _w12 = Color(0x12FFFFFF);
  static const _w14 = Color(0x14FFFFFF);
  static const _warm12 = Color(0x12FFF4E8);
  static const _warm14 = Color(0x14FFF4E8);

  final Color accent;
  final String themeId;

  // Rim, specular, and card surfaces.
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
  final Color rowHoverTop;
  final Color rowHoverBottom;
  final List<Color> selectedArcColors;
  final Color selectedRadialGlow;
  final Color selectedFillStart;
  final Color selectedFillEnd;
  final Color selectedOutlineTop;
  final Color selectedOutlineBottom;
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
  // Top obsidian scrim over the full-bleed backdrop: anchors the header in
  // deep `titleBar.activeBackground` so the conversation island card pops
  // below it, then cosine-eases to transparent with zero seam.
  double get backdropTopScrimHeight => 120.0;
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

  // Elevation shadows.
  final List<BoxShadow> elev1Shadows;
  final List<BoxShadow> elev2Shadows;
  final List<BoxShadow> elev3Shadows;

  static final obsidianIndigo = ThemeSurfaceStyle._(
    themeId: ThemeSettingDefaults.colorThemeObsidianIndigo,
    accent: const Color(0xFF808FFF),
    rimColors: const [
      Color(0x18FFFFFF),
      Color(0x0BFFFFFF),
      Color(0x05FFFFFF),
    ],
    topHighlightColor: const Color(0x26E1E6FF),
    topHighlightFlankColor: const Color(0x1C808FFF),
    innerTopHighlightColor: _w12,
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
    cardTopAuraColor: const Color(0x1E808FFF),
    cardHeaderDividerColor: const Color(0x0DFFFFFF),
    tabTopGlowCore: const Color(0x6BD7DEFF),
    tabTopGlowFlank: const Color(0x36808FFF),
    tabActiveRimTop: const Color(0x1FFFFFFF),
    tabActiveRimBottom: _w12,
    composerSurfaceTop: const Color(0xFF1B1F2A),
    composerSurfaceBottom: const Color(0xFF151822),
    composerFrostedTop: const Color(0xB8191F2E),
    composerFrostedBottom: const Color(0xC7121521),
    composerRimTop: const Color(0x1EFFFFFF),
    composerRimBottom: const Color(0x0AFFFFFF),
    composerFocusedInnerHighlight: const Color(0x17FFFFFF),
    focusedRingTopColor: const Color(0x59A7B2FF),
    focusedRingBottomColor: const Color(0x26808FFF),
    focusedGlowShadow: _sh(0x3D808FFF, 24, -6),
    runningBeamHaloShadow: _sh(0x2B808FFF, 24, -8),
    popoverSurfaceTop: const Color(0xD9181C28),
    popoverSurfaceBottom: const Color(0xE611141E),
    bubbleSurfaceTop: const Color(0xEB1C212E),
    bubbleSurfaceBottom: const Color(0xF0161A25),
    bubbleRimTop: const Color(0x1AFFFFFF),
    bubbleRimBottom: const Color(0x09FFFFFF),
    glassButtonTop: _w14,
    glassButtonBottom: const Color(0x0CFFFFFF),
    glassButtonHoverTop: const Color(0x1CFFFFFF),
    glassButtonHoverBottom: const Color(0x11FFFFFF),
    iconButtonHoverTop: _w14,
    iconButtonHoverBottom: const Color(0x0BFFFFFF),
    activeTabTop: const Color(0x16FFFFFF),
    activeTabBottom: const Color(0x0EFFFFFF),
    rowHoverTop: _w12,
    rowHoverBottom: const Color(0x09FFFFFF),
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
    sendButtonTop: const Color(0xFF6E7AE2),
    sendButtonBottom: const Color(0xFF5E6AD2),
    sendButtonInnerHighlight: const Color(0x38FFFFFF),
    sendButtonShadows: List.unmodifiable([
      _sh(0x3D000000, 2, 0, 1),
      _sh(0x6B808FFF, 10, -2, 3),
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
    backdropTopScrimColors: const [
      Color(0xFF06070A),
      Color(0xF106070A),
      Color(0xDA06070A),
      Color(0xA706070A),
      Color(0x6C06070A),
      Color(0x2E06070A),
      Color(0x0906070A),
      Color(0x0006070A),
    ],
    elev1Shadows: List.unmodifiable([
      _sh(0x80000000, 1, 0, 1),
      _sh(0x7A000000, 9, -2, 3),
    ]),
    elev2Shadows: List.unmodifiable([
      _sh(0x94000000, 2, 0, 1),
      _sh(0x99000000, 20, -4, 8),
      _sh(0xB300020A, 38, -10, 18),
    ]),
    elev3Shadows: List.unmodifiable([
      _sh(0x6B000000, 0, 1),
      _sh(0x8F000000, 4, 0, 2),
      _sh(0x94000000, 26, -6, 10),
      _sh(0xC201030C, 52, -12, 24),
    ]),
  );

  /// Shaula (Pleiades Watchtower) optical surface style: warm obsidian glass,
  /// amber-orange primary glow, emerald eye accents, Hell's Snipe running beam,
  /// subtle hairline corner filigrees, and official standing artwork backdrop.
  static final obsidianShaula = ThemeSurfaceStyle._(
    themeId: ThemeSettingDefaults.colorThemeObsidianShaula,
    accent: const Color(0xFFFF8A3D),
    rimColors: const [
      Color(0x1EFFF4E8),
      Color(0x0DFFF4E8),
      Color(0x06FFF4E8),
    ],
    topHighlightColor: const Color(0x2EFFDFC2),
    topHighlightFlankColor: const Color(0x22FF8A3D),
    innerTopHighlightColor: _warm12,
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
    tabActiveRimTop: const Color(0x24FFF4E8),
    tabActiveRimBottom: _warm12,
    composerSurfaceTop: const Color(0xFF1E1713),
    composerSurfaceBottom: const Color(0xFF15100E),
    composerFrostedTop: const Color(0xCC1E1612),
    composerFrostedBottom: const Color(0xDB120D0B),
    composerRimTop: const Color(0x22FFF4E8),
    composerRimBottom: const Color(0x0CFFF4E8),
    composerFocusedInnerHighlight: const Color(0x1AFFF4E8),
    focusedRingTopColor: const Color(0x66FFB680),
    focusedRingBottomColor: const Color(0x2EFF8A3D),
    focusedGlowShadow: _sh(0x42FF8A3D, 24, -6),
    runningBeamHaloShadow: _sh(0x33FF8A3D, 24, -8),
    popoverSurfaceTop: const Color(0xE01B1512),
    popoverSurfaceBottom: const Color(0xEB120E0C),
    bubbleSurfaceTop: const Color(0xD9221914),
    bubbleSurfaceBottom: const Color(0xE618120F),
    bubbleRimTop: const Color(0x1EFFF4E8),
    bubbleRimBottom: const Color(0x0BFFF4E8),
    glassButtonTop: _warm14,
    glassButtonBottom: const Color(0x0CFFF4E8),
    glassButtonHoverTop: const Color(0x1EFFF4E8),
    glassButtonHoverBottom: const Color(0x12FFF4E8),
    iconButtonHoverTop: _warm14,
    iconButtonHoverBottom: const Color(0x0BFFF4E8),
    activeTabTop: const Color(0x18FFF4E8),
    activeTabBottom: const Color(0x0EFFF4E8),
    rowHoverTop: _warm12,
    rowHoverBottom: const Color(0x09FFF4E8),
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
    sendButtonTop: const Color(0xFFF57F38),
    sendButtonBottom: const Color(0xFFD65B1C),
    sendButtonInnerHighlight: const Color(0x42FFFFFF),
    sendButtonShadows: List.unmodifiable([
      _sh(0x42000000, 2, 0, 1),
      _sh(0x73FF8A3D, 12, -2, 3),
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
      _sh(0x85000000, 1, 0, 1),
      _sh(0x7A000000, 9, -2, 3),
    ]),
    elev2Shadows: List.unmodifiable([
      _sh(0x94000000, 2, 0, 1),
      _sh(0x99000000, 20, -4, 8),
      _sh(0xB8080402, 38, -10, 18),
    ]),
    elev3Shadows: List.unmodifiable([
      _sh(0x6B000000, 0, 1),
      _sh(0x8F000000, 4, 0, 2),
      _sh(0x94000000, 26, -6, 10),
      _sh(0xC2090503, 52, -12, 24),
    ]),
  );

  /// Made in Abyss world optical surface style: deep-sea obsidian glass,
  /// relic gold primary glow, forcefield emerald accents, Incinerator golden
  /// running beam, relic geometric corner filigrees, and epic Abyss scenery.
  static final obsidianAbyss = ThemeSurfaceStyle._(
    themeId: ThemeSettingDefaults.colorThemeObsidianAbyss,
    accent: const Color(0xFFE8B858),
    rimColors: const [
      Color(0x1EFFF5E0),
      Color(0x0DFFF5E0),
      Color(0x06FFF5E0),
    ],
    topHighlightColor: const Color(0x30FFE6B0),
    topHighlightFlankColor: const Color(0x2252B2FF),
    innerTopHighlightColor: _warm12,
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
    tabActiveRimTop: const Color(0x26FFF5E0),
    tabActiveRimBottom: _warm12,
    composerSurfaceTop: const Color(0xFF141D29),
    composerSurfaceBottom: const Color(0xFF0D131C),
    composerFrostedTop: const Color(0xCC121A26),
    composerFrostedBottom: const Color(0xDB0A0F16),
    composerRimTop: const Color(0x26FFE6B0),
    composerRimBottom: const Color(0x0DFFF5E0),
    composerFocusedInnerHighlight: const Color(0x1AFFF5E0),
    focusedRingTopColor: const Color(0x66F2C96E),
    focusedRingBottomColor: const Color(0x33E8B858),
    focusedGlowShadow: _sh(0x3DE8B858, 24, -6),
    runningBeamHaloShadow: _sh(0x36E8B858, 24, -8),
    popoverSurfaceTop: const Color(0xE60F1722),
    popoverSurfaceBottom: const Color(0xF0090E15),
    bubbleSurfaceTop: const Color(0xDE16202D),
    bubbleSurfaceBottom: const Color(0xE80E151F),
    bubbleRimTop: const Color(0x22FFE6B0),
    bubbleRimBottom: const Color(0x0BFFF5E0),
    glassButtonTop: _warm14,
    glassButtonBottom: const Color(0x0CFFF5E0),
    glassButtonHoverTop: const Color(0x1EFFF5E0),
    glassButtonHoverBottom: const Color(0x12FFF5E0),
    iconButtonHoverTop: _warm14,
    iconButtonHoverBottom: const Color(0x0BFFF5E0),
    activeTabTop: const Color(0x18FFF5E0),
    activeTabBottom: const Color(0x0EFFF5E0),
    rowHoverTop: _warm12,
    rowHoverBottom: const Color(0x09FFF5E0),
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
    sendButtonTop: const Color(0xFFF2C96E),
    sendButtonBottom: const Color(0xFFC68B24),
    sendButtonInnerHighlight: const Color(0x47FFFFFF),
    sendButtonShadows: List.unmodifiable([
      _sh(0x42000000, 2, 0, 1),
      _sh(0x66E8B858, 12, -2, 3),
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
      _sh(0x85000000, 1, 0, 1),
      _sh(0x7A000000, 9, -2, 3),
    ]),
    elev2Shadows: List.unmodifiable([
      _sh(0x94000000, 2, 0, 1),
      _sh(0x99000000, 20, -4, 8),
      _sh(0xB803060B, 38, -10, 18),
    ]),
    elev3Shadows: List.unmodifiable([
      _sh(0x6B000000, 0, 1),
      _sh(0x8F000000, 4, 0, 2),
      _sh(0x94000000, 26, -6, 10),
      _sh(0xC204070D, 52, -12, 24),
    ]),
  );

  static const shimmerSweepDuration = Duration(milliseconds: 2400);

  LinearGradient shimmerGradient(
    Duration elapsed, {
    required Color base,
    required bool still,
  }) {
    if (still) return LinearGradient(colors: [base, base]);
    final p = shimmerSweepDuration.inMicroseconds;
    final k = -0.35 + ((elapsed.inMicroseconds % p) / p) * 1.90;
    return LinearGradient(
      colors: [base, accent, accent, shimmerPeakColor, base],
      stops: [k - 0.55, k - 0.24, k - 0.13, k, k + 0.36],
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
