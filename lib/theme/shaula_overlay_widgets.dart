import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ide/ide_hover.dart';
import '../workspace/thread_status_mark.dart';
import '../workspace/window_controls.dart';
import '../workspace/workspace.dart';
import 'ambient_particle_clock.dart';
import 'shaula_theme_controller.dart';
import 'theme_surface_style.dart';
import 'workbench_theme.dart';

// ---------------------------------------------------------------------------
// Starlight & Ember Particle Layer (✦ 星尘流星)
// ---------------------------------------------------------------------------

class _EmberSeed {
  const _EmberSeed(this.x, this.y, this.r, this.speed, this.phase, this.kind);
  final double x, y, r, speed, phase;
  final int kind; // 0 = amber ember, 1 = emerald mote, 2 = starlight ivory
}

/// Lightweight ambient particle field for Obsidian Shaula: drifting warm amber
/// embers, emerald mana motes, starlight specks, and occasional diagonal
/// Hell's Snipe shooting streaks across the upper night sky.
class ShaulaStarlightParticles extends StatefulWidget {
  const ShaulaStarlightParticles({super.key});

  @override
  State<ShaulaStarlightParticles> createState() =>
      _ShaulaStarlightParticlesState();
}

class _ShaulaStarlightParticlesState extends State<ShaulaStarlightParticles> {
  late final AmbientParticleClock _clock;

  static final List<_EmberSeed> _seeds = List.unmodifiable(() {
    final rng = math.Random(1733); // λ Scorpii RA 17h 33m
    return List.generate(40, (i) {
      final kind = i % 6 == 0 ? 1 : (i % 9 == 0 ? 2 : 0);
      return _EmberSeed(
        rng.nextDouble(),
        rng.nextDouble(),
        0.9 + rng.nextDouble() * 1.9,
        0.012 + rng.nextDouble() * 0.024,
        rng.nextDouble() * math.pi * 2,
        kind,
      );
    });
  }());

  @override
  void initState() {
    super.initState();
    _clock = AmbientParticleClock();
    ShaulaThemeController.instance.addListener(_onControllerChanged);
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _sync();
  }

  void _sync() {
    final active =
        TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context) &&
        ThemeSurfaceStyle.current == ThemeSurfaceStyle.obsidianShaula &&
        ShaulaThemeController.instance.particlesEnabled;
    _clock.setActive(active);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void dispose() {
    ShaulaThemeController.instance.removeListener(_onControllerChanged);
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ShaulaThemeController.instance,
      builder: (context, _) {
        if (!ShaulaThemeController.instance.particlesEnabled ||
            MediaQuery.disableAnimationsOf(context)) {
          return const SizedBox.shrink();
        }
        return RepaintBoundary(
          child: CustomPaint(
            painter: _ShaulaParticlesPainter(_clock.elapsed, _seeds),
            size: Size.infinite,
          ),
        );
      },
    );
  }
}

class _ShaulaParticlesPainter extends CustomPainter {
  _ShaulaParticlesPainter(this.elapsed, this.seeds) : super(repaint: elapsed);
  final ValueNotifier<double> elapsed;
  final List<_EmberSeed> seeds;

  final _dotPaint = Paint()..style = PaintingStyle.fill;
  final _haloPaint = Paint()..style = PaintingStyle.fill;
  final _streakPaint = Paint()
    ..strokeWidth = 1.4
    ..strokeCap = StrokeCap.round;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final t = elapsed.value;
    final w = size.width;
    final h = size.height;

    for (final s in seeds) {
      final yNorm = (s.y - t * s.speed) % 1.0;
      final y = (yNorm < 0 ? yNorm + 1.0 : yNorm) * h;
      final drift = math.sin(t * 0.9 + s.phase) * 14.0;
      final x = (s.x * w + drift) % w;
      final pulse = 0.35 + 0.55 * (0.5 + 0.5 * math.sin(t * 2.1 + s.phase));

      final base = switch (s.kind) {
        1 => const Color(0xFF6CE0A2), // emerald mana mote
        2 => const Color(0xFFFFF8EE), // Pleiades starlight speck
        _ => const Color(0xFFFF9647), // amber ember
      };
      final alpha = (pulse * (s.kind == 2 ? 0.75 : 0.65)).clamp(0.0, 1.0);
      final pos = Offset(x < 0 ? x + w : x, y);

      // Concentric analytic glow avoids per-particle MaskFilter.blur overhead.
      _haloPaint.color = base.withValues(alpha: alpha * 0.11);
      canvas.drawCircle(pos, s.r * 2.6, _haloPaint);
      _haloPaint.color = base.withValues(alpha: alpha * 0.24);
      canvas.drawCircle(pos, s.r * 1.7, _haloPaint);
      _dotPaint.color = base.withValues(alpha: alpha);
      canvas.drawCircle(pos, s.r, _dotPaint);
    }

    // Periodic Hell's Snipe diagonal white-gold shooting streak (~every 8.5s).
    const cycle = 8.5;
    final phase = t % cycle;
    if (phase < 0.72) {
      final p = phase / 0.72;
      final life = math.sin(p * math.pi);
      final startX = w * 0.86;
      final startY = h * 0.09;
      final endX = startX - w * 0.38 * p;
      final endY = startY + h * 0.14 * p;
      final tailX = endX + 115.0;
      final tailY = endY - 34.0;
      final shader = ui.Gradient.linear(
        Offset(endX, endY),
        Offset(tailX, tailY),
        [
          Color.fromRGBO(255, 250, 240, 0.85 * life),
          Color.fromRGBO(255, 160, 88, 0.42 * life),
          const Color(0x00FF8A3D),
        ],
        const [0.0, 0.35, 1.0],
      );
      _streakPaint.shader = shader;
      try {
        canvas.drawLine(Offset(endX, endY), Offset(tailX, tailY), _streakPaint);
      } finally {
        _streakPaint.shader = null;
        shader.dispose();
      }
    }
  }

  @override
  bool shouldRepaint(_ShaulaParticlesPainter old) => false;
}

// ---------------------------------------------------------------------------
// Header Trigger & Floating Astrolabe Skin Control Dock (✦ 星盘皮肤控制坞)
// ---------------------------------------------------------------------------

/// Compact title-bar pill button visible only under [ThemeSurfaceStyle.obsidianShaula].
/// Opens the floating glassmorphic Astrolabe Skin Control Dock.
class ShaulaSkinDockButton extends StatefulWidget {
  const ShaulaSkinDockButton({super.key});

  @override
  State<ShaulaSkinDockButton> createState() => _ShaulaSkinDockButtonState();
}

class _ShaulaSkinDockButtonState extends State<ShaulaSkinDockButton> {
  bool _hovered = false;

  void _openDock() {
    showShaulaSkinDock(context);
  }

  @override
  Widget build(BuildContext context) {
    if (ThemeSurfaceStyle.current != ThemeSurfaceStyle.obsidianShaula) {
      return const SizedBox.shrink();
    }
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: IdeHover(
        message: '星盘皮肤控制坞（立绘 / 星尘流星 / 状态挂件）',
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
                  ? const Color(0x36FF8A3D)
                  : const Color(0x1FFF8A3D),
              border: Border.all(
                color: _hovered
                    ? const Color(0x88FFB680)
                    : const Color(0x55FF8A3D),
              ),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '✦',
                  style: TextStyle(
                    fontSize: 11,
                    color: Color(0xFFFFD8B3),
                    height: 1.0,
                  ),
                ),
                SizedBox(width: 4),
                Text(
                  '星盘皮肤',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFFFBF6F0),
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

/// Shows the floating glassmorphic Astrolabe Skin Control Dock anchored at the
/// top-right of the window.
Future<void> showShaulaSkinDock(BuildContext context) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭星盘皮肤控制坞',
    barrierColor: const Color(0x26000000),
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (dialogContext, _, _) => const _ShaulaSkinDockDialog(),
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

class _ShaulaSkinDockDialog extends StatelessWidget {
  const _ShaulaSkinDockDialog();

  Future<void> _pickCustomImage(BuildContext context) async {
    final paths = await WindowControls.pickOpenFiles(multiple: false);
    if (paths.isEmpty) return;
    final path = paths.first;
    final lower = path.toLowerCase();
    const exts = ['.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp'];
    if (!exts.any(lower.endsWith)) return;
    ShaulaThemeController.instance.setCustomArtworkPath(path);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = ShaulaThemeController.instance;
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
                builder: (context, _) {
                  return ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: BackdropFilter(
                      filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                      child: Container(
                        width: 318,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          gradient: const LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Color(0xEB1A1411), Color(0xF2100C0A)],
                          ),
                          border: Border.all(color: const Color(0x2EFFF4E8)),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0xB8000000),
                              blurRadius: 36,
                              offset: Offset(0, 14),
                            ),
                            BoxShadow(
                              color: Color(0x3BFF8A3D),
                              blurRadius: 24,
                              spreadRadius: -8,
                            ),
                          ],
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // Header
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Row(
                                  children: [
                                    Text(
                                      '✦',
                                      style: TextStyle(
                                        color: Color(0xFFFFB680),
                                        fontSize: 13,
                                      ),
                                    ),
                                    SizedBox(width: 6),
                                    Text(
                                      '星盘皮肤控制坞',
                                      style: TextStyle(
                                        color: Color(0xFFFBF6F0),
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                                Text(
                                  'λ SCORPII',
                                  style: TextStyle(
                                    color: const Color(
                                      0xFFFFB680,
                                    ).withValues(alpha: 0.78),
                                    fontSize: 10,
                                    letterSpacing: 1.0,
                                    fontFamily: 'Consolas',
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Container(height: 1, color: const Color(0x14FFF4E8)),
                            const SizedBox(height: 12),

                            // Sliders
                            _DockSliderRow(
                              label: '立绘显图',
                              value: ctrl.artworkOpacity,
                              valueText:
                                  '${(ctrl.artworkOpacity * 100).round()}%',
                              onChanged: ctrl.setArtworkOpacity,
                            ),
                            const SizedBox(height: 6),
                            _DockSliderRow(
                              label: '右翼透光',
                              value: ctrl.glassClarity,
                              valueText:
                                  '${(ctrl.glassClarity * 100).round()}%',
                              onChanged: ctrl.setGlassClarity,
                            ),
                            const SizedBox(height: 12),

                            // Artwork mode & effects chips
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                _DockChip(
                                  label: '✦ 官方透明立绘',
                                  active:
                                      ctrl.artworkMode ==
                                      ShaulaArtworkMode.standing,
                                  onTap: () => ctrl.setArtworkMode(
                                    ShaulaArtworkMode.standing,
                                  ),
                                ),
                                _DockChip(
                                  label: '🌅 官方第四季视觉',
                                  active:
                                      ctrl.artworkMode == ShaulaArtworkMode.kv4,
                                  onTap: () => ctrl.setArtworkMode(
                                    ShaulaArtworkMode.kv4,
                                  ),
                                ),
                                _DockChip(
                                  label: '🖼 换本地图',
                                  active:
                                      ctrl.artworkMode ==
                                      ShaulaArtworkMode.custom,
                                  onTap: () => unawaited(
                                    _pickCustomImage(context),
                                  ),
                                ),
                                _DockChip(
                                  label: '✦ 星尘流星',
                                  active: ctrl.particlesEnabled,
                                  onTap: () => ctrl.setParticlesEnabled(
                                    !ctrl.particlesEnabled,
                                  ),
                                ),
                                _DockChip(
                                  label: '⚡ 地狱狙击流光',
                                  active: ctrl.runningBeamEnabled,
                                  onTap: () => ctrl.setRunningBeamEnabled(
                                    !ctrl.runningBeamEnabled,
                                  ),
                                ),
                                _DockChip(
                                  label: '◈ 状态挂件',
                                  active: ctrl.companionEnabled,
                                  onTap: () => ctrl.setCompanionEnabled(
                                    !ctrl.companionEnabled,
                                  ),
                                ),
                              ],
                            ),

                            const SizedBox(height: 12),
                            Container(height: 1, color: const Color(0x14FFF4E8)),
                            const SizedBox(height: 10),

                            // Quick theme switcher footer
                            Row(
                              children: [
                                const Text(
                                  '快速切主题',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFFA89C92),
                                  ),
                                ),
                                const Spacer(),
                                _MiniThemeLink(
                                  label: '曜石靛光',
                                  dotColor: const Color(0xFF808FFF),
                                  onTap: () {
                                    Navigator.of(context).pop();
                                    unawaited(
                                      WorkbenchThemeService.instance
                                          .setColorTheme(
                                            ThemeSettingDefaults
                                                .colorThemeObsidianIndigo,
                                          ),
                                    );
                                  },
                                ),
                                const SizedBox(width: 6),
                                _MiniThemeLink(
                                  label: 'Bao Dark',
                                  dotColor: const Color(0xFF737B8E),
                                  onTap: () {
                                    Navigator.of(context).pop();
                                    unawaited(
                                      WorkbenchThemeService.instance
                                          .setColorTheme(
                                            ThemeSettingDefaults.colorThemeDark,
                                          ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DockSliderRow extends StatelessWidget {
  const _DockSliderRow({
    required this.label,
    required this.value,
    required this.valueText,
    required this.onChanged,
  });
  final String label;
  final double value;
  final String valueText;
  final ValueChanged<double> onChanged;

  void _updateFromLocal(double dx, double width) {
    if (width <= 0) return;
    onChanged((dx / width).clamp(0.0, 1.0));
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 58,
          child: Text(
            label,
            style: const TextStyle(fontSize: 11.5, color: Color(0xFFEAE2DA)),
          ),
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              final frac = value.clamp(0.0, 1.0);
              return MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => _updateFromLocal(d.localPosition.dx, w),
                  onHorizontalDragUpdate: (d) =>
                      _updateFromLocal(d.localPosition.dx, w),
                  child: SizedBox(
                    height: 22,
                    child: Stack(
                      alignment: Alignment.centerLeft,
                      children: [
                        Container(
                          height: 3.5,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(2),
                            color: const Color(0x22FFF4E8),
                          ),
                        ),
                        FractionallySizedBox(
                          widthFactor: frac,
                          child: Container(
                            height: 3.5,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(2),
                              gradient: const LinearGradient(
                                colors: [
                                  Color(0xFFD65B1C),
                                  Color(0xFFFF8A3D),
                                  Color(0xFFFFD1A3),
                                ],
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          left: (w - 12) * frac,
                          child: Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0xFFFFB680),
                              border: Border.all(
                                color: const Color(0xFFFFF8EE),
                                width: 1.2,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x88FF8A3D),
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
          ),
        ),
        SizedBox(
          width: 38,
          child: Text(
            valueText,
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 10.5,
              color: Color(0xFFFFB680),
              fontFamily: 'Consolas',
            ),
          ),
        ),
      ],
    );
  }
}

class _DockChip extends StatelessWidget {
  const _DockChip({
    required this.label,
    required this.active,
    required this.onTap,
  });
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: active
                ? const Color(0x2EFF8A3D)
                : const Color(0x0DFFF4E8),
            border: Border.all(
              color: active
                  ? const Color(0x78FFB680)
                  : const Color(0x1CFFF4E8),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              color: active
                  ? const Color(0xFFFFE2C4)
                  : const Color(0xFFA89C92),
              fontWeight: active ? FontWeight.w500 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniThemeLink extends StatelessWidget {
  const _MiniThemeLink({
    required this.label,
    required this.dotColor,
    required this.onTap,
  });
  final String label;
  final Color dotColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            color: const Color(0x0EFFF4E8),
            border: Border.all(color: const Color(0x1AFFF4E8)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: dotColor,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: const TextStyle(
                  fontSize: 10.5,
                  color: Color(0xFFEAE2DA),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Bottom-Right Watchtower Sentinel Companion Widget (◈ 状态挂件)
// ---------------------------------------------------------------------------

/// Bottom-right interactive Shaula companion badge linked to the active
/// conversation's real [ThreadStatus].
class ShaulaCompanionOverlay extends StatelessWidget {
  const ShaulaCompanionOverlay({super.key, required this.workspace});

  final Workspace workspace;

  @override
  Widget build(BuildContext context) {
    if (ThemeSurfaceStyle.current != ThemeSurfaceStyle.obsidianShaula) {
      return const SizedBox.shrink();
    }
    final ctrl = ShaulaThemeController.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([ctrl, workspace]),
      builder: (context, _) {
        if (!ctrl.companionEnabled) return const SizedBox.shrink();
        final thread = workspace.current;
        if (thread == null) {
          return _ShaulaSentinelCard(
            status: ThreadStatus.idle,
            speechExpanded: ctrl.companionSpeechExpanded,
            onToggleSpeech: ctrl.toggleCompanionSpeech,
            onOpenDock: () => showShaulaSkinDock(context),
          );
        }
        return ThreadStatusBuilder(
          thread,
          (context, indicator) => _ShaulaSentinelCard(
            status: indicator.status,
            speechExpanded: ctrl.companionSpeechExpanded,
            onToggleSpeech: ctrl.toggleCompanionSpeech,
            onOpenDock: () => showShaulaSkinDock(context),
          ),
        );
      },
    );
  }
}

class _ShaulaSentinelCard extends StatefulWidget {
  const _ShaulaSentinelCard({
    required this.status,
    required this.speechExpanded,
    required this.onToggleSpeech,
    required this.onOpenDock,
  });
  final ThreadStatus status;
  final bool speechExpanded;
  final VoidCallback onToggleSpeech;
  final VoidCallback onOpenDock;

  @override
  State<_ShaulaSentinelCard> createState() => _ShaulaSentinelCardState();
}

class _ShaulaSentinelCardState extends State<_ShaulaSentinelCard>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 3),
  );
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    _foreground = AmbientParticleClock.isForegroundLifecycle(
      binding.lifecycleState,
    );
    binding.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final fg = AmbientParticleClock.isForegroundLifecycle(state);
    if (fg == _foreground) return;
    _foreground = fg;
    if (mounted) _syncSpin();
  }

  void _syncSpin() {
    final shouldSpin =
        _foreground &&
        TickerMode.valuesOf(context).enabled &&
        widget.status == ThreadStatus.running &&
        !MediaQuery.disableAnimationsOf(context);
    if (shouldSpin) {
      if (!_spin.isAnimating) _spin.repeat();
    } else if (_spin.isAnimating) {
      _spin.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSpin();
  }

  @override
  void didUpdateWidget(_ShaulaSentinelCard old) {
    super.didUpdateWidget(old);
    if (old.status != widget.status) _syncSpin();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _spin.dispose();
    super.dispose();
  }

  ({
    String badge,
    String tag,
    String quote,
    Color accent,
    List<Color> ringColors,
  })
  _metaFor(ThreadStatus status) => switch (status) {
    ThreadStatus.running => (
      badge: '狙击思考',
      tag: "λ SCORPII · HELL'S SNIPE",
      quote: '「正在替师傅锁定每一行代码，一毫米都不会偏喔！」',
      accent: const Color(0xFFFF8A3D),
      ringColors: const [
        Color(0xFFFFF8EE),
        Color(0xFFFF8A3D),
        Color(0xFF6CE0A2),
        Color(0xFFFFF8EE),
      ],
    ),
    ThreadStatus.needsInput => (
      badge: '守塔警戒',
      tag: 'WATCHTOWER · CONFIRM',
      quote: '「师傅～这边需要你确认一下才能继续狙击喔！」',
      accent: const Color(0xFFF5CA7A),
      ringColors: const [
        Color(0xFFFFF4DC),
        Color(0xFFF5CA7A),
        Color(0xFFF25C69),
        Color(0xFFFFF4DC),
      ],
    ),
    ThreadStatus.unread => (
      badge: '狙击命中',
      tag: 'PLEIADES · MISSION CLEAR',
      quote: '「搞定啦师傅！快夸我快夸我！」',
      accent: const Color(0xFF6CE0A2),
      ringColors: const [
        Color(0xFFE8FFF2),
        Color(0xFF6CE0A2),
        Color(0xFF35A870),
        Color(0xFFE8FFF2),
      ],
    ),
    ThreadStatus.idle => (
      badge: '守塔待命',
      tag: 'STAR KEEPER · STANDBY',
      quote: '「四百年我都等过来了，师傅随时叫我都没问题～」',
      accent: const Color(0xFFFFB680),
      ringColors: const [
        Color(0xFFFFE5CC),
        Color(0xFFFF8A3D),
        Color(0xFF9E5629),
        Color(0xFFFFE5CC),
      ],
    ),
  };

  @override
  Widget build(BuildContext context) {
    final m = _metaFor(widget.status);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (widget.speechExpanded)
          Padding(
            padding: const EdgeInsets.only(bottom: 7),
            child: ClipRRect(
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(12),
                topRight: Radius.circular(12),
                bottomLeft: Radius.circular(12),
                bottomRight: Radius.circular(3),
              ),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 238),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xCC130E0C),
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(12),
                      topRight: Radius.circular(12),
                      bottomLeft: Radius.circular(12),
                      bottomRight: Radius.circular(3),
                    ),
                    border: Border.all(
                      color: m.accent.withValues(alpha: 0.45),
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x88000000),
                        blurRadius: 20,
                        offset: Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        m.tag,
                        style: TextStyle(
                          fontSize: 9.5,
                          letterSpacing: 0.8,
                          color: m.accent,
                          fontFamily: 'Consolas',
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        m.quote,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Color(0xFFFBF6F0),
                          height: 1.45,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: widget.onToggleSpeech,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(6, 5, 10, 5),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    color: const Color(0xD4120D0B),
                    border: Border.all(color: const Color(0x28FFF4E8)),
                    boxShadow: [
                      const BoxShadow(
                        color: Color(0x99000000),
                        blurRadius: 20,
                        offset: Offset(0, 6),
                      ),
                      BoxShadow(
                        color: m.accent.withValues(alpha: 0.28),
                        blurRadius: 16,
                        spreadRadius: -4,
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AnimatedBuilder(
                        animation: _spin,
                        builder: (context, child) {
                          return CustomPaint(
                            painter: _OrbitalRingPainter(
                              angle: _spin.value * math.pi * 2,
                              colors: m.ringColors,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(2.2),
                              child: child,
                            ),
                          );
                        },
                        child: ClipOval(
                          child: Container(
                            width: 34,
                            height: 34,
                            decoration: const BoxDecoration(
                              gradient: RadialGradient(
                                colors: [Color(0xFF281C16), Color(0xFF0E0A08)],
                              ),
                            ),
                            child: Transform.scale(
                              scale: 2.75,
                              alignment: const Alignment(-0.06, -0.82),
                              child: Image.asset(
                                ShaulaThemeController.standingAsset,
                                fit: BoxFit.cover,
                                alignment: const Alignment(-0.06, -0.82),
                                filterQuality: FilterQuality.medium,
                                errorBuilder: (_, _, _) => const Center(
                                  child: Text(
                                    '✦',
                                    style: TextStyle(
                                      color: Color(0xFFFFB680),
                                      fontSize: 14,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 9),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text(
                                '夏乌拉',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFFBF6F0),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(999),
                                  color: m.accent.withValues(alpha: 0.18),
                                  border: Border.all(
                                    color: m.accent.withValues(alpha: 0.55),
                                  ),
                                ),
                                child: Text(
                                  m.badge,
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    color: m.accent,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 1),
                          Text(
                            widget.speechExpanded ? '点击收起台词' : '点击展开台词',
                            style: const TextStyle(
                              fontSize: 9.5,
                              color: Color(0xFFA89C92),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(width: 6),
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onOpenDock,
                        child: const IdeHover(
                          message: '打开星盘皮肤控制坞',
                          excludeFromSemantics: true,
                          child: Padding(
                            padding: EdgeInsets.all(4),
                            child: Text(
                              '✦',
                              style: TextStyle(
                                fontSize: 12,
                                color: Color(0xFFFFB680),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _OrbitalRingPainter extends CustomPainter {
  const _OrbitalRingPainter({required this.angle, required this.colors});
  final double angle;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..shader = SweepGradient(
        colors: colors,
        transform: GradientRotation(angle),
      ).createShader(rect);
    canvas.drawOval(rect.deflate(1.0), paint);
  }

  @override
  bool shouldRepaint(_OrbitalRingPainter old) =>
      old.angle != angle || old.colors != colors;
}
