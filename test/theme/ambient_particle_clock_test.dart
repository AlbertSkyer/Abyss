import 'package:baocode/theme/abyss_overlay_widgets.dart';
import 'package:baocode/theme/abyss_theme_controller.dart';
import 'package:baocode/theme/ambient_particle_clock.dart';
import 'package:baocode/theme/shaula_overlay_widgets.dart';
import 'package:baocode/theme/shaula_theme_controller.dart';
import 'package:baocode/theme/workbench_theme.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('AmbientParticleClock pauses on inactive/hidden and resumes smoothly', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    final clock = AmbientParticleClock(highRefreshOverride: false);
    addTearDown(clock.dispose);

    clock.setActive(true);
    expect(clock.isRunning, isTrue);

    // Advance 3 frames at 60fps (~16ms each).
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    final beforePause = clock.elapsed.value;
    expect(beforePause, greaterThan(0));

    // Unfocused (inactive) must cancel the callback and stop scheduling further frames.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(clock.isRunning, isFalse);
    await tester.pump();
    expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);
    expect(clock.elapsed.value, equals(beforePause));

    await tester.pump(const Duration(seconds: 5));
    expect(clock.elapsed.value, equals(beforePause));
    expect(clock.isRunning, isFalse);

    // Hidden and paused remain stopped.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(clock.isRunning, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(clock.isRunning, isFalse);

    // Resuming restarts smoothly without jumping across the 5s pause.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(clock.isRunning, isTrue);
    await tester.pump(const Duration(milliseconds: 16));
    expect(clock.elapsed.value, equals(beforePause));
    await tester.pump(const Duration(milliseconds: 16));
    expect(clock.elapsed.value, greaterThan(beforePause));
    expect(clock.elapsed.value - beforePause, lessThan(0.1));

    clock.dispose();
  });

  testWidgets('AmbientParticleClock paces high-refresh displays to ~60fps', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    final clock = AmbientParticleClock(highRefreshOverride: true);
    addTearDown(clock.dispose);

    var notifications = 0;
    clock.elapsed.addListener(() => notifications++);

    clock.setActive(true);
    // Simulate 180Hz-like 5.5ms frame pumps for ~110ms (20 pumps).
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(microseconds: 5556));
    }

    // At 180Hz unthrottled this would fire ~19 times; at 60fps pacing it
    // stays around 5-7 updates (~60Hz).
    expect(notifications, greaterThanOrEqualTo(4));
    expect(notifications, lessThanOrEqualTo(8));

    // Going inactive cancels the pacing timer cleanly.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(clock.isRunning, isFalse);
    final frozen = notifications;
    await tester.pump(const Duration(milliseconds: 200));
    expect(notifications, equals(frozen));

    clock.dispose();
  });

  testWidgets('AbyssForcefieldParticles stops scheduling frames when unfocused or TickerMode disabled', (
    tester,
  ) async {
    final previous = WorkbenchThemeService.instance;
    final themes = WorkbenchThemeService()
      ..restore(setting: ThemeSettingDefaults.colorThemeObsidianAbyss);
    WorkbenchThemeService.instance = themes;
    AbyssThemeController.instance.resetForTest();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      AbyssThemeController.instance.resetForTest();
      WorkbenchThemeService.instance = previous;
      themes.dispose();
    });
    await themes.initialize();

    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox(
          width: 400,
          height: 300,
          child: AbyssForcefieldParticles(),
        ),
      ),
    );
    expect(SchedulerBinding.instance.hasScheduledFrame, isTrue);

    // Losing focus stops frame scheduling.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);

    // Regaining focus resumes scheduling.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(SchedulerBinding.instance.hasScheduledFrame, isTrue);

    // Disabling TickerMode also stops scheduling.
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: TickerMode(
          enabled: false,
          child: SizedBox(
            width: 400,
            height: 300,
            child: AbyssForcefieldParticles(),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);
  });

  testWidgets('ShaulaStarlightParticles stops scheduling frames when unfocused', (
    tester,
  ) async {
    final previous = WorkbenchThemeService.instance;
    final themes = WorkbenchThemeService()
      ..restore(setting: ThemeSettingDefaults.colorThemeObsidianShaula);
    WorkbenchThemeService.instance = themes;
    ShaulaThemeController.instance.resetForTest();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      ShaulaThemeController.instance.resetForTest();
      WorkbenchThemeService.instance = previous;
      themes.dispose();
    });
    await themes.initialize();

    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox(
          width: 400,
          height: 300,
          child: ShaulaStarlightParticles(),
        ),
      ),
    );
    expect(SchedulerBinding.instance.hasScheduledFrame, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(SchedulerBinding.instance.hasScheduledFrame, isFalse);
  });
}
