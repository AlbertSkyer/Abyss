import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/abyss_acp_preview_settings.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/models/upstream.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/settings/pages/models_page.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/theme/codicons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

/// The standalone preview's official runtime: a pinned local install and the
/// catalog the signed-in account has. It never touches a real process.
class _FakePreviewRuntime implements acp.AgyRuntime {
  _FakePreviewRuntime({this.catalog = const []});

  final List<acp.AgyModel> catalog;

  @override
  Future<String?> version() async => '1.5.20';

  @override
  Future<String> latestVersion() async => '1.5.20';

  @override
  Future<void> install({void Function(double progress)? onProgress}) async =>
      onProgress?.call(1);

  @override
  Future<acp.AcpTransport> start(String cwd) =>
      throw const acp.AgyUnavailable('The preview is not started by settings');

  @override
  void warm() {}

  @override
  Future<List<acp.AgyModel>> models({bool refresh = false}) async => catalog;

  @override
  List<acp.AgyModel>? get cachedModels => null;

  @override
  String? get signedInAccount => null;

  @override
  acp.AgyQuota? get cachedQuota => null;

  @override
  Future<acp.AgyQuota> quota({bool refresh = false}) async =>
      throw const acp.AgyUnavailable('Unsupported in fixture');

  @override
  Future<void> signIn({Future<void>? cancel}) async {}

  @override
  Future<void> signOut() async {}

  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  Future<void> stopAll() async {}
}

void main() {
  late Directory data;
  late SettingsFiles files;
  late ModelProviders providers;

  setUp(() async {
    data = await Directory.systemTemp.createTemp('abyss-preview-settings');
    files = SettingsFiles(DataDirectory(data.path));
    SettingsFiles.instance = files;
    providers = ModelProviders.memory(secrets: MemorySecretStore());
    await providers.save(
      const ModelProvider(
        id: 'agy',
        name: 'Antigravity',
        protocol: ProviderProtocol.agy,
      ),
    );
  });

  tearDown(() async {
    files.dispose();
    await data.delete(recursive: true);
  });

  Future<List<RemoteModel>> list(ModelProvider provider, String? key) async =>
      const [];

  /// Lets the real file write behind an opt-in ([enabled]) or opt-out finish.
  /// The write's I/O runs only in real async ([runAsync]); each of its
  /// continuations is a microtask of the test's clock, so a pump follows every
  /// window until the setting reads [enabled].
  Future<void> saveSettled(WidgetTester tester, {required bool enabled}) async {
    for (var i = 0; i < 100; i++) {
      if (AbyssAcpPreviewSettings.enabled == enabled) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> pumpPage(
    WidgetTester tester, {
    acp.AgyRuntime? runtime,
    Locale? locale,
    bool openProvider = true,
  }) async {
    tester.view.physicalSize = const Size(1000, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        locale: locale,
        home: Scaffold(
          body: ModelsSettingsPage(
            providers: providers,
            listModels: list,
            previewRuntime: runtime,
          ),
        ),
      ),
    );
    await tester.pump();
    if (openProvider) {
      await tester.tap(find.text('Antigravity'));
      await tester.pump();
    }
  }

  testWidgets(
    'the standalone preview is opted into only after the boundary is read, '
    'then saved',
    (tester) async {
      await pumpPage(tester, runtime: _FakePreviewRuntime());
      expect(find.text('ACP standalone preview'), findsOneWidget);
      expect(find.text('Not enabled'), findsOneWidget);
      expect(find.text('Enable Preview'), findsOneWidget);
      // Not offered until the user opts in.
      expect(find.text('Google Account'), findsNothing);

      await tester.tap(find.text('Enable Preview'));
      await tester.pumpAndSettle();
      expect(find.text('Enable the ACP standalone preview?'), findsOneWidget);
      expect(
        find.textContaining('The prompt is not a security boundary'),
        findsOneWidget,
      );
      // Said both on the page and in the dialog that repeats it.
      expect(
        find.textContaining('may run without Abyss approval'),
        findsWidgets,
      );
      expect(
        find.textContaining('Abyss persistent subagent teams'),
        findsWidgets,
      );
      expect(
        find.textContaining('not an operating-system sandbox'),
        findsOneWidget,
      );
      expect(find.textContaining('Supports text and images'), findsWidgets);
      expect(AbyssAcpPreviewSettings.enabled, isFalse);

      await tester.tap(find.text('Enable'));
      await tester.pump();
      await saveSettled(tester, enabled: true);
      expect(AbyssAcpPreviewSettings.enabled, isTrue);
      expect(find.text('Enabled'), findsOneWidget);
      expect(files.settings[AbyssAcpPreviewSettings.key], isTrue);
      // The preview's own official runtime and account, now offered.
      expect(find.text('Official runtime'), findsOneWidget);
      expect(find.text('Google Account'), findsOneWidget);

      // Turned off again: the setting is removed, not kept false.
      await tester.tap(find.text('Turn Off'));
      await tester.pump();
      await saveSettled(tester, enabled: false);
      expect(AbyssAcpPreviewSettings.enabled, isFalse);
      expect(files.settings[AbyssAcpPreviewSettings.key], isNull);
      expect(find.text('Google Account'), findsNothing);
    },
    skip: !AppEdition.isAbyss || !AbyssAcpPreviewSettings.supported,
  );

  testWidgets('an enabled preview lists the official catalog and offers '
      'model test, fetch, and edit actions', (tester) async {
    await tester.runAsync(() => AbyssAcpPreviewSettings.setEnabled(true));
    final runtime = _FakePreviewRuntime(
      catalog: const [
        acp.AgyModel('gemini-3-pro', 'Gemini 3 Pro'),
        acp.AgyModel(
          'gemini-3.5-flash',
          'Gemini 3.5 Flash',
          efforts: ['low', 'high'],
        ),
      ],
    );
    await pumpPage(tester, runtime: runtime);
    await tester.pumpAndSettle();

    final provider = providers.provider('agy')!;
    expect(provider.models, hasLength(2));
    for (final model in provider.models) {
      expect(model.images, isTrue);
      expect(model.kind, ModelKind.chat);
    }
    expect(provider.models.first.efforts, isNull);
    expect(provider.models.last.efforts, ['low', 'high']);

    expect(find.textContaining('You can send text and images'), findsWidgets);
    expect(find.text('Does not take images'), findsNothing);

    // Model testing, fetching, and catalog editing now reach the Abyss ACP
    // runtime just like BaoCode.
    expect(find.text('Test All'), findsOneWidget);
    expect(find.text('Fetch from Upstream…'), findsOneWidget);
    expect(find.text('Add Model…'), findsOneWidget);
    await tester.tap(find.byIcon(Codicons.ellipsis).first);
    await tester.pump();
    expect(find.text('Test'), findsOneWidget);
    expect(find.text('Edit…'), findsOneWidget);
    expect(find.text('Duplicate…'), findsOneWidget);
  }, skip: !AppEdition.isAbyss || !AbyssAcpPreviewSettings.supported);

  testWidgets(
    'an enabled preview is still enabled when the page is opened again',
    (tester) async {
      await tester.runAsync(() => AbyssAcpPreviewSettings.setEnabled(true));
      await pumpPage(tester, runtime: _FakePreviewRuntime());
      await tester.pumpAndSettle();
      expect(find.text('Enabled'), findsOneWidget);
      expect(find.text('Official runtime'), findsOneWidget);
      expect(find.text('Google Account'), findsOneWidget);
    },
    skip: !AppEdition.isAbyss || !AbyssAcpPreviewSettings.supported,
  );

  testWidgets(
    'the boundary is stated in Chinese too: no sandbox, approval or teams',
    (tester) async {
      await pumpPage(
        tester,
        locale: const Locale('zh'),
        runtime: _FakePreviewRuntime(),
      );
      expect(find.text('ACP 独立预览'), findsWidgets);
      expect(find.text('未启用'), findsOneWidget);
      await tester.tap(find.text('启用独立预览'));
      await tester.pumpAndSettle();
      // Said both on the page and in the dialog that repeats it.
      expect(find.textContaining('提示词不是安全边界'), findsWidgets);
      expect(find.textContaining('不经过 Abyss 审批'), findsWidgets);
      expect(find.textContaining('Abyss 常驻子代理团队'), findsWidgets);
      expect(find.textContaining('不是操作系统沙箱'), findsWidgets);
      expect(find.textContaining('支持文字和图片'), findsWidgets);
      expect(find.text('启用'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
    },
    skip: !AppEdition.isAbyss || !AbyssAcpPreviewSettings.supported,
  );
}
