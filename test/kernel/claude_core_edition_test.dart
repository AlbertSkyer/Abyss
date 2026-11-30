import 'package:baocode/ide/ide_menu.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/claude_code/claude_path_setting.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/settings/pages/general_page.dart';
import 'package:baocode/settings/pages/settings_dropdown.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('${AppEdition.name} local core policy', () {
    late bool cliInstalled;

    setUp(() {
      cliInstalled = false;
      ClaudeCore.cliInstalled = () => cliInstalled;
    });

    tearDown(() => ClaudeCore.cliInstalled = () => false);

    test('Abyss defaults to CLI when unset and allows explicit built-in opt-in', () {
      expect(
        ClaudeCore.settingKey,
        AppEdition.isAbyss ? 'abyss.claudeCode.core' : 'claudeCode.core',
      );
      expect(
        ClaudeCore.fallback,
        AppEdition.isAbyss ? ClaudeCore.cli : ClaudeCore.builtin,
      );
      expect(
        ClaudeCore.parse(null),
        AppEdition.isAbyss ? ClaudeCore.cli : ClaudeCore.builtin,
      );
      expect(
        ClaudeCore.parse('nonsense'),
        AppEdition.isAbyss ? ClaudeCore.cli : ClaudeCore.builtin,
      );
      expect(ClaudeCore.parse('cli'), ClaudeCore.cli);
      expect(ClaudeCore.parse('builtin'), ClaudeCore.builtin);

      cliInstalled = true;
      expect(ClaudeCore.fallback, ClaudeCore.cli);
      expect(ClaudeCore.parse(null), ClaudeCore.cli);
      expect(ClaudeCore.parse('nonsense'), ClaudeCore.cli);
      expect(ClaudeCore.parse('builtin'), ClaudeCore.builtin);
    });

    testWidgets(
      'settings offer both CLI and Built-in without migrating legacy ignored key',
      (tester) async {
        // A legacy `claudeCode.core: builtin` key that Abyss previously ignored
        // must NOT silently switch Abyss onto built-in.
        final settings = _MemoryUserSettings({
          'claudeCode.core': ClaudeCore.builtin.name,
        });
        addTearDown(settings.dispose);
        tester.view.physicalSize = const Size(1200, 3000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: GeneralSettingsPage(
                settings: settings,
                claudeStatus: () async => const LocalClaudeMissing(),
              ),
            ),
          ),
        );
        await tester.pump();

        final dropdowns = tester
            .widgetList<SettingsDropdown>(find.byType(SettingsDropdown))
            .toList();
        final core = dropdowns.singleWhere(
          (dropdown) => dropdown.entries().any(
            (entry) => entry is IdeMenuAction && entry.label == 'Claude Code CLI',
          ),
        );
        final entries = core.entries().whereType<IdeMenuAction>().toList();
        expect(core.current, AppEdition.isAbyss ? 'Claude Code CLI' : 'Built-in');
        expect(
          entries.map((entry) => entry.label),
          ['Claude Code CLI', 'Built-in'],
        );
        expect(
          entries.singleWhere((entry) => entry.isChecked).label,
          core.current,
        );

        expect(find.textContaining('Built-in: comes with Abyss'), findsOneWidget);
        expect(find.textContaining('None found yet'), findsOneWidget);

        // Explicitly choosing Built-in writes the edition's own setting key.
        entries
            .singleWhere((entry) => entry.label == 'Built-in')
            .onSelected
            ?.call();
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });
        await tester.pump();
        expect(settings[ClaudeCore.settingKey], 'builtin');
      },
    );
  });
}

class _MemoryUserSettings extends UserSettings {
  _MemoryUserSettings(this.values) : super('memory-settings.json');

  @override
  Map<String, Object?> values;

  @override
  Object? operator [](String key) => values[key];

  @override
  Future<void> update(String key, Object? value) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
    notifyListeners();
  }
}
