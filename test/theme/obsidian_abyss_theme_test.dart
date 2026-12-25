import 'package:baocode/ide/ide_color_theme_picker.dart';
import 'package:baocode/l10n/app_localizations_en.dart';
import 'package:baocode/l10n/app_localizations_zh.dart';
import 'package:baocode/theme/abyss_overlay_widgets.dart';
import 'package:baocode/theme/abyss_theme_controller.dart';
import 'package:baocode/theme/theme_optical_widgets.dart';
import 'package:baocode/theme/theme_surface_style.dart';
import 'package:baocode/theme/workbench_theme.dart';
import 'package:baocode/workspace/dock_host.dart';
import 'package:baocode/workspace/dock_layout.dart';
import 'package:baocode/workspace/islands.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' hide ColorScheme;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Obsidian Abyss loads, localizes name, and scopes surface style',
    () async {
      final previous = WorkbenchThemeService.instance;
      final themes = WorkbenchThemeService()..restore(setting: 'Bao Dark');
      WorkbenchThemeService.instance = themes;
      addTearDown(() {
        WorkbenchThemeService.instance = previous;
        themes.dispose();
      });
      await themes.initialize();

      expect(ThemeSurfaceStyle.current, isNull);

      await themes.setColorTheme(ThemeSettingDefaults.colorThemeObsidianAbyss);
      expect(themes.colorTheme.settingsId, 'Obsidian Abyss');
      expect(themes.colorTheme.type, ColorScheme.dark);
      expect(themes.colors['sideBar.background'], const Color(0xFF06090D));
      expect(themes.colors['editor.background'], const Color(0xFF0B1017));
      expect(themes.colors['button.background'], const Color(0xFFC68B24));
      expect(themes.colors['progressBar.background'], const Color(0xFFE8B858));
      expect(
        themes.colors['gitDecoration.addedResourceForeground'],
        const Color(0xFF43D9AD),
      );
      expect(ThemeSurfaceStyle.current, same(ThemeSurfaceStyle.obsidianAbyss));
      expect(
        ThemeSurfaceStyle.obsidianAbyss.backdropArtworkAsset,
        'assets/themes/abyss_goblet.jpg',
      );
      expect(
        ThemeSurfaceStyle.obsidianAbyss.cardFrostedHorizontalColors,
        isNotNull,
      );
      expect(
        ThemeSurfaceStyle.obsidianAbyss.celestialFiligreeColor,
        isNotNull,
      );

      final entry = themes.colorThemes.firstWhere(
        (item) => item.id == ThemeSettingDefaults.colorThemeObsidianAbyss,
      );
      expect(
        localizedColorThemeLabel(entry, AppLocalizationsZh()),
        '阿比斯深界 · 来自深渊',
      );
      expect(
        localizedColorThemeLabel(entry, AppLocalizationsEn()),
        'Obsidian Abyss',
      );

      // Switching away cleanly clears optional surface style.
      await themes.setColorTheme(ThemeSettingDefaults.colorThemeDark);
      expect(ThemeSurfaceStyle.current, isNull);
    },
  );

  testWidgets(
    'OpticalAmbientBackdrop switches all four Made in Abyss scenes and toggles particles',
    (tester) async {
      final previous = WorkbenchThemeService.instance;
      final themes = WorkbenchThemeService()
        ..restore(setting: ThemeSettingDefaults.colorThemeObsidianAbyss);
      WorkbenchThemeService.instance = themes;
      AbyssThemeController.instance.resetForTest();
      addTearDown(() {
        AbyssThemeController.instance.resetForTest();
        WorkbenchThemeService.instance = previous;
        themes.dispose();
      });
      await themes.initialize();

      final style = ThemeSurfaceStyle.current!;
      expect(style, same(ThemeSurfaceStyle.obsidianAbyss));

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 1200,
            height: 760,
            child: OpticalAmbientBackdrop(
              child: OpticalCardSurface(
                style: style,
                frosted: true,
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(Image), findsOneWidget);
      expect(find.byType(AbyssForcefieldParticles), findsOneWidget);

      for (final mode in [
        AbyssArtworkMode.chasm,
        AbyssArtworkMode.orth,
        AbyssArtworkMode.lyza,
        AbyssArtworkMode.goblet,
      ]) {
        AbyssThemeController.instance.setArtworkMode(mode);
        await tester.pump();
        expect(find.byType(Image), findsOneWidget);
      }

      AbyssThemeController.instance.setParticlesEnabled(false);
      await tester.pump();
      expect(find.byType(AbyssForcefieldParticles), findsOneWidget);

      // Settings dialog passes showArtwork: false -> no artwork or particles.
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 1200,
            height: 760,
            child: OpticalAmbientBackdrop(
              showArtwork: false,
              child: OpticalCardSurface(
                style: style,
                frosted: true,
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(Image), findsNothing);
      expect(find.byType(AbyssForcefieldParticles), findsNothing);
    },
  );

  testWidgets(
    'AbyssCompassDockButton opens Star Compass dock and toggles scenes, particles, and depth meter',
    (tester) async {
      final previous = WorkbenchThemeService.instance;
      final themes = WorkbenchThemeService()
        ..restore(setting: ThemeSettingDefaults.colorThemeObsidianAbyss);
      WorkbenchThemeService.instance = themes;
      final workspace = Workspace();
      AbyssThemeController.instance.resetForTest();
      addTearDown(() {
        AbyssThemeController.instance.resetForTest();
        workspace.dispose();
        WorkbenchThemeService.instance = previous;
        themes.dispose();
      });
      await themes.initialize();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                const Align(
                  alignment: Alignment.topRight,
                  child: AbyssCompassDockButton(),
                ),
                Align(
                  alignment: Alignment.bottomRight,
                  child: AbyssDepthOverlay(workspace: workspace),
                ),
              ],
            ),
          ),
        ),
      );

      // Depth meter visible with standby telemetry initially.
      expect(find.text('阿比斯深度仪'), findsOneWidget);
      expect(find.text('深界六层 · 13,000m'), findsOneWidget);
      expect(find.textContaining('绝界深渊'), findsOneWidget);

      // Tap depth meter to collapse telemetry log.
      await tester.tap(find.text('阿比斯深度仪'));
      await tester.pump();
      expect(find.textContaining('绝界深渊'), findsNothing);

      // Open Star Compass Control Dock.
      await tester.tap(find.text('星罗盘皮肤'));
      await tester.pumpAndSettle();
      expect(find.text('星罗盘皮肤控制坞'), findsOneWidget);
      expect(find.text('🕳 阿比斯大洞 · 全貌'), findsOneWidget);
      expect(find.text('🏔 奥斯悬崖 · 跃向深渊'), findsOneWidget);
      expect(find.text('🎐 绝壁孤屋 · 遥望巨洞'), findsOneWidget);

      // Switch scene to chasm, disable particles and depth meter.
      await tester.tap(find.text('🕳 阿比斯大洞 · 全貌'));
      await tester.tap(find.text('✦ 上升力场粒子'));
      await tester.tap(find.text('◈ 深度仪挂件'));
      await tester.pump();

      final ctrl = AbyssThemeController.instance;
      expect(ctrl.artworkMode, AbyssArtworkMode.chasm);
      expect(ctrl.particlesEnabled, isFalse);
      expect(ctrl.depthMeterEnabled, isFalse);

      // Close dock and verify depth meter is hidden.
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.text('阿比斯深度仪'), findsNothing);
    },
  );

  testWidgets(
    'DockHost stays transparent over Obsidian Abyss backdrop without nested Island double-frosted paint',
    (tester) async {
      final previous = WorkbenchThemeService.instance;
      final themes = WorkbenchThemeService()
        ..restore(setting: ThemeSettingDefaults.colorThemeObsidianAbyss);
      WorkbenchThemeService.instance = themes;
      AbyssThemeController.instance.resetForTest();
      final dock = DockController(
        availablePanelIds: const [dockMainPanelId],
        root: DockTabs(
          groupId: 'main',
          orderedPanelIds: const [dockMainPanelId],
          active: dockMainPanelId,
        ),
      );
      addTearDown(() {
        dock.dispose();
        AbyssThemeController.instance.resetForTest();
        WorkbenchThemeService.instance = previous;
        themes.dispose();
      });
      await themes.initialize();

      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            color: const Color(0xFF06090D),
            child: SizedBox(
              width: 1200,
              height: 760,
              child: OpticalAmbientBackdrop(
                child: DockHost(
                  controller: dock,
                  panelBuilder: (context, id) => const Island(
                    color: Color(0xFF0B1017),
                    child: Center(child: Text('abyss-chat-body')),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final outerBox = tester.widget<ColoredBox>(
        find
            .descendant(
              of: find.byType(DockHost),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      expect(outerBox.color, Colors.transparent);
      expect(find.byType(OpticalCardSurface), findsOneWidget);
      expect(find.text('abyss-chat-body'), findsOneWidget);
    },
  );
}
