import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ide/ide_hover.dart';
import '../workspace/thread_status_mark.dart';
import '../workspace/window_controls.dart';
import '../workspace/workspace.dart';
import 'abyss_theme_controller.dart';
import 'ambient_particle_clock.dart';
import 'theme_surface_style.dart';
import 'workbench_theme.dart';

// ---------------------------------------------------------------------------
// Ascending Abyss Forcefield Spore Layer (✦ 上升力场粒子)
// ---------------------------------------------------------------------------

class _SporeSeed {
  const _SporeSeed(this.x, this.y, this.r, this.speed, this.phase, this.kind);
  final double x, y, r, speed, phase;
  final int kind; // 0 = forcefield emerald, 1 = relic gold, 2 = skylight azure
}

/// Lightweight ambient particle field for Obsidian Abyss: softly pulsing
/// emerald forcefield spores, relic gold motes, and skylight azure specks
/// drifting upward with the Abyss updraft.
class AbyssForcefieldParticles extends StatefulWidget {
  const AbyssForcefieldParticles({super.key});

  @override
  State<AbyssForcefieldParticles> createState() =>
      _AbyssForcefieldParticlesState();
}

class _AbyssForcefieldParticlesState extends State<AbyssForcefieldParticles> {
  late final AmbientParticleClock _clock;

  static final List<_SporeSeed> _seeds = List.unmodifiable(() {
    final rng = math.Random(13000); // Layer 6 depth ~13,000m
    return List.generate(42, (i) {
      final kind = i % 3;
      return _SporeSeed(
        rng.nextDouble(),
        rng.nextDouble(),
        0.95 + rng.nextDouble() * 1.9,
        0.011 + rng.nextDouble() * 0.021,
        rng.nextDouble() * math.pi * 2,
        kind,
      );
    });
  }());

  @override
  void initState() {
    super.initState();
    _clock = AmbientParticleClock();
    AbyssThemeController.instance.addListener(_onControllerChanged);
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _sync();
  }

  void _sync() {
    final active =
        TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context) &&
        ThemeSurfaceStyle.current == ThemeSurfaceStyle.obsidianAbyss &&
        AbyssThemeController.instance.particlesEnabled;
    _clock.setActive(active);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void dispose() {
    AbyssThemeController.instance.removeListener(_onControllerChanged);
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: AbyssThemeController.instance,
      builder: (context, _) {
        if (!AbyssThemeController.instance.particlesEnabled ||
            MediaQuery.disableAnimationsOf(context)) {
          return const SizedBox.shrink();
        }
        return RepaintBoundary(
          child: CustomPaint(
            painter: _AbyssSporesPainter(_clock.elapsed, _seeds),
            size: Size.infinite,
          ),
        );
      },
    );
  }
}

class _AbyssSporesPainter extends CustomPainter {
  _AbyssSporesPainter(this.elapsed, this.seeds) : super(repaint: elapsed);
  final ValueNotifier<double> elapsed;
  final List<_SporeSeed> seeds;

  final _dotPaint = Paint()..style = PaintingStyle.fill;
  final _haloPaint = Paint()..style = PaintingStyle.fill;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final t = elapsed.value;
    final w = size.width;
    final h = size.height;

    for (final s in seeds) {
      final yNorm = (s.y - t * s.speed) % 1.0;
      final y = (yNorm < 0 ? yNorm + 1.0 : yNorm) * h;
      final drift = math.sin(t * 0.85 + s.phase) * 15.0;
      final x = (s.x * w + drift) % w;
      final pulse = 0.30 + 0.56 * (0.5 + 0.5 * math.sin(t * 1.9 + s.phase));

      final base = switch (s.kind) {
        0 => const Color(0xFF43D9AD), // forcefield emerald
        1 => const Color(0xFFE8B858), // relic gold
        _ => const Color(0xFF52B2FF), // skylight azure
      };
      final alpha = (pulse * 0.68).clamp(0.0, 1.0);
      final pos = Offset(x < 0 ? x + w : x, y);

      // Concentric analytic glow avoids per-particle MaskFilter.blur overhead.
      _haloPaint.color = base.withValues(alpha: alpha * 0.11);
      canvas.drawCircle(pos, s.r * 2.8, _haloPaint);
      _haloPaint.color = base.withValues(alpha: alpha * 0.24);
      canvas.drawCircle(pos, s.r * 1.8, _haloPaint);
      _dotPaint.color = base.withValues(alpha: alpha);
      canvas.drawCircle(pos, s.r, _dotPaint);
    }
  }

  @override
  bool shouldRepaint(_AbyssSporesPainter old) => false;
}

// ---------------------------------------------------------------------------
// Header Trigger & Floating Star Compass Control Dock (🧭 星罗盘皮肤控制坞)
// ---------------------------------------------------------------------------

/// Compact title-bar pill button visible only under [ThemeSurfaceStyle.obsidianAbyss].
/// Opens the floating glassmorphic Star Compass Skin Control Dock.
class AbyssCompassDockButton extends StatefulWidget {
  const AbyssCompassDockButton({super.key});

  @override
  State<AbyssCompassDockButton> createState() => _AbyssCompassDockButtonState();
}

class _AbyssCompassDockButtonState extends State<AbyssCompassDockButton> {
  bool _hovered = false;

  void _openDock() {
    showAbyssCompassDock(context);
  }

  @override
  Widget build(BuildContext context) {
    if (ThemeSurfaceStyle.current != ThemeSurfaceStyle.obsidianAbyss) {
      return const SizedBox.shrink();
    }
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: IdeHover(
        message: '星罗盘皮肤控制坞（深渊视觉 / 上升力场粒子 / 深度仪）',
        excludeFromSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _openDock,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            height: 22,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(7),
              color: _hovered
                  ? const Color(0x36E8B858)
                  : const Color(0x1FE8B858),
              border: Border.all(
                color: _hovered
                    ? const Color(0x88FFE29E)
                    : const Color(0x55E8B858),
              ),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '🧭',
                  style: TextStyle(fontSize: 11, height: 1.0),
                ),
                SizedBox(width: 4),
                Text(
                  '星罗盘皮肤',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFFFFF8E8),
                    height: 1.0,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows the floating glassmorphic Star Compass Skin Control Dock anchored at
/// the top-right of the window.
Future<void> showAbyssCompassDock(BuildContext context) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭星罗盘皮肤控制坞',
    barrierColor: const Color(0x26000000),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (dialogContext, _, _) => const _AbyssCompassDockDialog(),
    transitionBuilder: (_, anim, _, child) {
      final curved = CurvedAnimation(parent: anim, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: curved,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0, -0.04),
            end: Offset.zero,
          ).animate(curved),
          child: child,
        ),
      );
    },
  );
}

class _AbyssCompassDockDialog extends StatelessWidget {
  const _AbyssCompassDockDialog();

  Future<void> _pickCustomImage(BuildContext context) async {
    final paths = await WindowControls.pickOpenFiles(multiple: false);
    if (paths.isEmpty) return;
    final path = paths.first;
    final lower = path.toLowerCase();
    const exts = ['.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp'];
    if (!exts.any(lower.endsWith)) return;
    AbyssThemeController.instance.setCustomArtworkPath(path);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = AbyssThemeController.instance;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: Focus(
        autofocus: true,
        child: Align(
          alignment: Alignment.topRight,
          child: Padding(
            padding: const EdgeInsets.only(top: 46, right: 16),
            child: Material(
              type: MaterialType.transparency,
              child: ListenableBuilder(
                listenable: ctrl,
                builder: (context, _) => Container(
                  width: 332,
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    gradient: const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xF2101824), Color(0xF7080D14)],
                    ),
                    border: Border.all(color: const Color(0x52E8B858)),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0xB8000000),
                        blurRadius: 34,
                        offset: Offset(0, 14),
                      ),
                      BoxShadow(
                        color: Color(0x22E8B858),
                        blurRadius: 20,
                        spreadRadius: -4,
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Row(
                        children: [
                          Text(
                            '🧭',
                            style: TextStyle(fontSize: 13),
                          ),
                          SizedBox(width: 6),
                          Text(
                            '星罗盘皮肤控制坞',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFFFFF8E8),
                            ),
                          ),
                          Spacer(),
                          Text(
                            'MADE IN ABYSS',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.9,
                              color: Color(0xFFE8B858),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      _AbyssSliderRow(
                        label: '视觉显图',
                        value: ctrl.artworkOpacity,
                        displayText: '${(ctrl.artworkOpacity * 100).round()}%',
                        onChanged: ctrl.setArtworkOpacity,
                      ),
                      const SizedBox(height: 8),
                      _AbyssSliderRow(
                        label: '右翼透光',
                        value: ctrl.glassClarity,
                        displayText: '${(ctrl.glassClarity * 100).round()}%',
                        onChanged: ctrl.setGlassClarity,
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          _AbyssChip(
                            label: '🌲 巨人之杯 · 宏景孤影',
                            active: ctrl.artworkMode == AbyssArtworkMode.goblet,
                            onTap: () =>
                                ctrl.setArtworkMode(AbyssArtworkMode.goblet),
                          ),
                          _AbyssChip(
                            label: '🕳 阿比斯大洞 · 全貌',
                            active: ctrl.artworkMode == AbyssArtworkMode.chasm,
                            onTap: () =>
                                ctrl.setArtworkMode(AbyssArtworkMode.chasm),
                          ),
                          _AbyssChip(
                            label: '🏔 奥斯悬崖 · 跃向深渊',
                            active: ctrl.artworkMode == AbyssArtworkMode.orth,
                            onTap: () =>
                                ctrl.setArtworkMode(AbyssArtworkMode.orth),
                          ),
                          _AbyssChip(
                            label: '🎐 绝壁孤屋 · 遥望巨洞',
                            active: ctrl.artworkMode == AbyssArtworkMode.lyza,
                            onTap: () =>
                                ctrl.setArtworkMode(AbyssArtworkMode.lyza),
                          ),
                          _AbyssChip(
                            label: '🖼 换本地图',
                            active: ctrl.artworkMode == AbyssArtworkMode.custom,
                            onTap: () => unawaited(_pickCustomImage(context)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          _AbyssChip(
                            label: '✦ 上升力场粒子',
                            active: ctrl.particlesEnabled,
                            onTap: () =>
                                ctrl.setParticlesEnabled(!ctrl.particlesEnabled),
                          ),
                          _AbyssChip(
                            label: '⚡ 火葬炮流光',
                            active: ctrl.runningBeamEnabled,
                            onTap: () => ctrl.setRunningBeamEnabled(
                              !ctrl.runningBeamEnabled,
                            ),
                          ),
                          _AbyssChip(
                            label: '◈ 深度仪挂件',
                            active: ctrl.depthMeterEnabled,
                            onTap: () => ctrl.setDepthMeterEnabled(
                              !ctrl.depthMeterEnabled,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      const _AbyssPaletteSwatches(),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AbyssSliderRow extends StatelessWidget {
  const _AbyssSliderRow({
    required this.label,
    required this.value,
    required this.displayText,
    required this.onChanged,
  });

  final String label;
  final double value;
  final String displayText;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 56,
          child: Text(
            label,
            style: const TextStyle(fontSize: 12, color: Color(0xFFB7C2D0)),
          ),
        ),
        Expanded(
          child: _RelicGoldSlider(value: value, onChanged: onChanged),
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: 36,
          child: Text(
            displayText,
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: Color(0xFFFFE29E),
            ),
          ),
        ),
      ],
    );
  }
}

class _RelicGoldSlider extends StatelessWidget {
  const _RelicGoldSlider({required this.value, required this.onChanged});

  final double value;
  final ValueChanged<double> onChanged;

  void _update(double dx, double width) {
    if (width <= 0) return;
    onChanged((dx / width).clamp(0.0, 1.0));
  }

  @override
  Widget build(BuildContext context) {
    final frac = value.clamp(0.0, 1.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        return MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _update(d.localPosition.dx, w),
            onHorizontalDragUpdate: (d) => _update(d.localPosition.dx, w),
            child: SizedBox(
              height: 20,
              child: Stack(
                alignment: Alignment.centerLeft,
                children: [
                  Container(
                    height: 4,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      color: const Color(0x33FFFFFF),
                    ),
                  ),
                  FractionallySizedBox(
                    widthFactor: frac,
                    child: Container(
                      height: 4,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(2),
                        gradient: const LinearGradient(
                          colors: [Color(0xFFC68B24), Color(0xFFF2C96E)],
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: (w * frac - 6).clamp(0.0, math.max(0.0, w - 12)),
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color(0xFFFFE29E),
                        border: Border.all(
                          color: const Color(0xFF0A0F16),
                          width: 1.5,
                        ),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x88E8B858),
                            blurRadius: 6,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _AbyssChip extends StatefulWidget {
  const _AbyssChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  State<_AbyssChip> createState() => _AbyssChipState();
}

class _AbyssChipState extends State<_AbyssChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 130),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: widget.active
                ? const Color(0x30E8B858)
                : _hovered
                ? const Color(0x16FFF5E0)
                : const Color(0x0AFFF5E0),
            border: Border.all(
              color: widget.active
                  ? const Color(0x94E8B858)
                  : _hovered
                  ? const Color(0x38FFF5E0)
                  : const Color(0x1EFFF5E0),
            ),
          ),
          child: Text(
            widget.label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: widget.active ? FontWeight.w600 : FontWeight.w400,
              color: widget.active
                  ? const Color(0xFFFFF8E8)
                  : const Color(0xFFB7C2D0),
            ),
          ),
        ),
      ),
    );
  }
}

class _AbyssPaletteSwatches extends StatelessWidget {
  const _AbyssPaletteSwatches();

  static const _swatches = <Color>[
    Color(0xFF06090D),
    Color(0xFFE8B858),
    Color(0xFF43D9AD),
    Color(0xFF52B2FF),
    Color(0xFFF25C69),
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.only(top: 8),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0x14FFF5E0))),
      ),
      child: Row(
        children: [
          for (var i = 0; i < _swatches.length; i++) ...[
            if (i > 0) const SizedBox(width: 6),
            Expanded(
              child: Container(
                height: 12,
                decoration: BoxDecoration(
                  color: _swatches[i],
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: const Color(0x24FFFFFF)),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Bottom-Right Abyss Depth Meter & Star Compass Widget (◈ 阿比斯深度仪)
// ---------------------------------------------------------------------------

/// World-building depth telemetry widget anchored at the bottom-right corner
/// under [ThemeSurfaceStyle.obsidianAbyss], synchronized with the active
/// conversation's [ThreadStatus].
class AbyssDepthOverlay extends StatelessWidget {
  const AbyssDepthOverlay({super.key, required this.workspace});

  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        WorkbenchThemeService.instance,
        AbyssThemeController.instance,
        workspace,
      ]),
      builder: (context, _) {
        if (ThemeSurfaceStyle.current != ThemeSurfaceStyle.obsidianAbyss ||
            !AbyssThemeController.instance.depthMeterEnabled) {
          return const SizedBox.shrink();
        }
        final thread = workspace.current;
        if (thread == null) {
          return _AbyssDepthCard(
            status: ThreadStatus.idle,
            expanded: AbyssThemeController.instance.depthLogExpanded,
            onToggle: AbyssThemeController.instance.toggleDepthLogExpanded,
          );
        }
        return ThreadStatusBuilder(
          thread,
          (context, indicator) => _AbyssDepthCard(
            status: indicator.status,
            expanded: AbyssThemeController.instance.depthLogExpanded,
            onToggle: AbyssThemeController.instance.toggleDepthLogExpanded,
          ),
        );
      },
    );
  }
}

class _AbyssDepthCard extends StatefulWidget {
  const _AbyssDepthCard({
    required this.status,
    required this.expanded,
    required this.onToggle,
  });

  final ThreadStatus status;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  State<_AbyssDepthCard> createState() => _AbyssDepthCardState();
}

class _AbyssDepthCardState extends State<_AbyssDepthCard> {
  bool _hovered = false;

  ({String tag, String badge, String quote, Color accent}) _telemetry() =>
      switch (widget.status) {
        ThreadStatus.running => (
          tag: 'FORCEFIELD SCAN · LAYER 5',
          badge: '深界五层 · 12,000m',
          quote: '「正在观测深渊力场并解析遗物，持续推演执行路径…」',
          accent: const Color(0xFF52B2FF),
        ),
        ThreadStatus.needsInput => (
          tag: 'CURSE WARNING · LAYER 3',
          badge: '深界三层 · 等待确认',
          quote: '「前方大断层检测到探窟确认点，等待你的下一步指令。」',
          accent: const Color(0xFFF6D38B),
        ),
        ThreadStatus.unread => (
          tag: 'GOLDEN CITY · MISSION CLEAR',
          badge: '深界六层 · 抵达黄金乡',
          quote: '「已成功抵达 13,000m 黄金乡，本次探窟任务完成。」',
          accent: const Color(0xFF43D9AD),
        ),
        ThreadStatus.idle => (
          tag: 'ABYSS TELEMETRY · LAYER 6',
          badge: '深界六层 · 13,000m',
          quote: '「已潜入 13,000m 绝界深渊，力场平稳，等待探窟指令。」',
          accent: const Color(0xFFE8B858),
        ),
      };

  @override
  Widget build(BuildContext context) {
    final info = _telemetry();
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onToggle,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (widget.expanded) ...[
              Container(
                constraints: const BoxConstraints(maxWidth: 260),
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(11),
                  gradient: const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xE60D141E), Color(0xEE080C12)],
                  ),
                  border: Border.all(
                    color: info.accent.withValues(alpha: 0.42),
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x88000000),
                      blurRadius: 18,
                      offset: Offset(0, 6),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info.tag,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.0,
                        color: info.accent,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      info.quote,
                      style: const TextStyle(
                        fontSize: 11.5,
                        height: 1.4,
                        color: Color(0xFFECE7DF),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
            ],
            AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              padding: const EdgeInsets.fromLTRB(7, 5, 11, 5),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(99),
                gradient: const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xEB101824), Color(0xF5080D14)],
                ),
                border: Border.all(
                  color: _hovered
                      ? const Color(0x94FFE29E)
                      : const Color(0x66E8B858),
                ),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x99000000),
                    blurRadius: 20,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: CustomPaint(
                      painter: _StarCompassEmblemPainter(info.accent),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            '阿比斯深度仪',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFFFFF8E8),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(99),
                              color: info.accent.withValues(alpha: 0.18),
                              border: Border.all(
                                color: info.accent.withValues(alpha: 0.45),
                              ),
                            ),
                            child: Text(
                              info.badge,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                color: info.accent,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        widget.expanded ? '点击收起探窟日志' : '点击展开探窟日志',
                        style: const TextStyle(
                          fontSize: 10,
                          color: Color(0xFF98A2B0),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StarCompassEmblemPainter extends CustomPainter {
  const _StarCompassEmblemPainter(this.coreColor);
  final Color coreColor;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2 - 1.0;

    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = RadialGradient(
          colors: [
            coreColor.withValues(alpha: 0.28),
            const Color(0xF006090D),
          ],
        ).createShader(Rect.fromCircle(center: c, radius: r)),
    );
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..color = const Color(0x99E8B858),
    );

    final star = Path()
      ..moveTo(c.dx, c.dy - r * 0.78)
      ..lineTo(c.dx + r * 0.22, c.dy - r * 0.22)
      ..lineTo(c.dx + r * 0.78, c.dy)
      ..lineTo(c.dx + r * 0.22, c.dy + r * 0.22)
      ..lineTo(c.dx, c.dy + r * 0.78)
      ..lineTo(c.dx - r * 0.22, c.dy + r * 0.22)
      ..lineTo(c.dx - r * 0.78, c.dy)
      ..lineTo(c.dx - r * 0.22, c.dy - r * 0.22)
      ..close();
    canvas.drawPath(star, Paint()..color = const Color(0x4AE8B858));
    canvas.drawPath(
      star,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9
        ..color = const Color(0xFFFFE29E),
    );
    canvas.drawCircle(c, 2.2, Paint()..color = coreColor);
  }

  @override
  bool shouldRepaint(_StarCompassEmblemPainter old) =>
      old.coreColor != coreColor;
}
