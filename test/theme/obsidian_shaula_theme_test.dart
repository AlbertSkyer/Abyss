import 'package:baocode/ide/ide_color_theme_picker.dart';
import 'package:baocode/l10n/app_localizations_en.dart';
import 'package:baocode/l10n/app_localizations_zh.dart';
import 'package:baocode/theme/shaula_overlay_widgets.dart';
import 'package:baocode/theme/shaula_theme_controller.dart';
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
    'Obsidian Shaula loads, localizes name, and scopes surface style',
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

      await themes.setColorTheme(ThemeSettingDefaults.colorThemeObsidianShaula);
      expect(themes.colorTheme.settingsId, 'Obsidian Shaula');
      expect(themes.colorTheme.type, ColorScheme.dark);
      expect(themes.colors['sideBar.background'], const Color(0xFF070505));
      expect(themes.colors['editor.background'], const Color(0xFF100D0B));
      expect(themes.colors['button.background'], const Color(0xFFD65B1C));
      expect(themes.colors['progressBar.background'], const Color(0xFFFF8A3D));
      expect(
        themes.colors['gitDecoration.addedResourceForeground'],
        const Color(0xFF6CE0A2),
      );
      expect(ThemeSurfaceStyle.current, same(ThemeSurfaceStyle.obsidianShaula));
      expect(
        ThemeSurfaceStyle.obsidianShaula.backdropArtworkAsset,
        'assets/themes/shaula_standing.webp',
      );
      expect(
        ThemeSurfaceStyle.obsidianShaula.cardFrostedHorizontalColors,
        isNotNull,
      );
      expect(
        ThemeSurfaceStyle.obsidianShaula.celestialFiligreeColor,
        isNotNull,
      );

      final entry = themes.colorThemes.firstWhere(
        (item) => item.id == ThemeSettingDefaults.colorThemeObsidianShaula,
      );
      expect(
        localizedColorThemeLabel(entry, AppLocalizationsZh()),
        '曜石蝎光 · 夏乌拉',
      );
      expect(
        localizedColorThemeLabel(entry, AppLocalizationsEn()),
        'Obsidian Shaula',
      );

      // Switching to Obsidian Indigo cleanly switches presets without leakage.
      await themes.setColorTheme(ThemeSettingDefaults.colorThemeObsidianIndigo);
      expect(ThemeSurfaceStyle.current, same(ThemeSurfaceStyle.obsidianIndigo));
      expect(ThemeSurfaceStyle.obsidianIndigo.backdropArtworkAsset, isNull);
      expect(ThemeSurfaceStyle.obsidianIndigo.celestialFiligreeColor, isNull);

      // Switching away short-circuits optional surface style.
      await themes.setColorTheme(ThemeSettingDefaults.colorThemeDark);
      expect(ThemeSurfaceStyle.current, isNull);
    },
  );

  testWidgets(
    'OpticalAmbientBackdrop switches standing/kv4 art and toggles starlight particles',
    (tester) async {
      final previous = WorkbenchThemeService.instance;
      final themes = WorkbenchThemeService()
        ..restore(setting: ThemeSettingDefaults.colorThemeObsidianShaula);
      WorkbenchThemeService.instance = themes;
      ShaulaThemeController.instance.resetForTest();
      addTearDown(() {
        ShaulaThemeController.instance.resetForTest();
        WorkbenchThemeService.instance = previous;
        themes.dispose();
      });
      await themes.initialize();

      final style = ThemeSurfaceStyle.current!;
      expect(style, same(ThemeSurfaceStyle.obsidianShaula));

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
      expect(find.byType(ShaulaStarlightParticles), findsOneWidget);

      // Switch to official Season 4 key visual (kv4) and disable particles.
      ShaulaThemeController.instance.setArtworkMode(ShaulaArtworkMode.kv4);
      ShaulaThemeController.instance.setParticlesEnabled(false);
      await tester.pump();
      expect(find.byType(Image), findsOneWidget);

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
      expect(find.byType(ShaulaStarlightParticles), findsNothing);
    },
  );

  testWidgets(
    'ShaulaSkinDockButton opens control dock and toggles kv4, particles, and companion',
    (tester) async {
      final previous = WorkbenchThemeService.instance;
      final themes = WorkbenchThemeService()
        ..restore(setting: ThemeSettingDefaults.colorThemeObsidianShaula);
      WorkbenchThemeService.instance = themes;
      final workspace = Workspace();
      ShaulaThemeController.instance.resetForTest();
      addTearDown(() {
        ShaulaThemeController.instance.resetForTest();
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
                  child: ShaulaSkinDockButton(),
                ),
                Align(
                  alignment: Alignment.bottomRight,
                  child: ShaulaCompanionOverlay(workspace: workspace),
                ),
              ],
            ),
          ),
        ),
      );

      // Companion widget visible with standby quote initially.
      expect(find.text('夏乌拉'), findsOneWidget);
      expect(find.text('守塔待命'), findsOneWidget);
      expect(find.textContaining('四百年'), findsOneWidget);

      // Tap companion pill to collapse speech bubble.
      await tester.tap(find.text('夏乌拉'));
      await tester.pump();
      expect(find.textContaining('四百年'), findsNothing);

      // Open Astrolabe Skin Control Dock.
      await tester.tap(find.text('星盘皮肤'));
      await tester.pumpAndSettle();
      expect(find.text('星盘皮肤控制坞'), findsOneWidget);
      expect(find.text('🌅 官方第四季视觉'), findsOneWidget);
      expect(find.text('✦ 星尘流星'), findsOneWidget);
      expect(find.text('◈ 状态挂件'), findsOneWidget);

      // Toggle official Season 4 visual, particles off, companion off.
      await tester.tap(find.text('🌅 官方第四季视觉'));
      await tester.tap(find.text('✦ 星尘流星'));
      await tester.tap(find.text('◈ 状态挂件'));
      await tester.pump();

      final ctrl = ShaulaThemeController.instance;
      expect(ctrl.artworkMode, ShaulaArtworkMode.kv4);
      expect(ctrl.particlesEnabled, isFalse);
      expect(ctrl.companionEnabled, isFalse);

      // Close dock and verify companion widget is hidden.
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.text('夏乌拉'), findsNothing);
    },
  );

  testWidgets(
    'DockHost stays transparent over OpticalAmbientBackdrop and avoids nested Island double-frosted paint',
    (tester) async {
      final previous = WorkbenchThemeService.instance;
      final themes = WorkbenchThemeService()
        ..restore(setting: ThemeSettingDefaults.colorThemeObsidianShaula);
      WorkbenchThemeService.instance = themes;
      ShaulaThemeController.instance.resetForTest();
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
        ShaulaThemeController.instance.resetForTest();
        WorkbenchThemeService.instance = previous;
        themes.dispose();
      });
      await themes.initialize();

      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            color: const Color(0xFF070505),
            child: SizedBox(
              width: 1200,
              height: 760,
              child: OpticalAmbientBackdrop(
              child: DockHost(
                controller: dock,
                panelBuilder: (context, id) => Island(
                  color: const Color(0xFF100D0B),
                  child: const Center(child: Text('chat-body')),
                ),
              ),
            ),
          ),
        ),
      ),
      );

      // DockHost outer surface must be transparent so the Shaula backdrop shows through.
      final outerBox = tester.widget<ColoredBox>(
        find
            .descendant(
              of: find.byType(DockHost),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      expect(outerBox.color, Colors.transparent);

      // Nested Island inside DockHost's IslandTabbedCard must not paint a second
      // OpticalCardSurface on top of the dock card.
      expect(find.byType(OpticalCardSurface), findsOneWidget);
      expect(find.text('chat-body'), findsOneWidget);
    },
  );
}
