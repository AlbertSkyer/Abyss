import 'dart:async';

import 'package:abyss_webview/abyss_webview.dart';
import 'package:baocode/browser/browser_dock_panel.dart';
import 'package:baocode/browser/embedded_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The panel's view of the service, with every native side effect written
/// down instead of done.
class _FakeBrowserService extends ChangeNotifier
    implements EmbeddedBrowserService {
  _FakeBrowserService({
    this.available = true,
    this.initializing = false,
    this.runtimeMissing = false,
    List<AbyssWebViewTab> tabs = const [],
    int? activeId,
  }) : _tabs = [...tabs] {
    _activeId = activeId ?? (tabs.isEmpty ? null : tabs.first.id);
  }

  @override
  bool available;
  @override
  bool initializing;
  @override
  bool runtimeMissing;

  // The rest of the service the panel does not read: the tests drive tabs
  // and input through the members above.
  @override
  String? get initializationError => null;

  @override
  EmbeddedBrowserConnection? get connection => null;

  @override
  Stream<EmbeddedCdpEvent> get events => const Stream.empty();

  @override
  Stream<void> get revealRequests => const Stream.empty();

  @override
  Future<bool> start() async => available;

  @override
  Future<Object?> callCdp(
    int id,
    String method,
    Map<String, Object?> params,
    Duration timeout,
  ) async => null;

  @override
  void beginAgentAction(int id) {}

  @override
  void endAgentAction(int id) {}

  @override
  void reveal() {}

  List<AbyssWebViewTab> _tabs;
  int? _activeId;
  int _nextId = 10;

  final createdUrls = <String>[];
  final selectedIds = <int>[];
  final closedIds = <int>[];
  final navigations = <(int, String)>[];
  final backIds = <int>[];
  final forwardIds = <int>[];
  final reloadIds = <int>[];
  final stopIds = <int>[];
  final shown = <(int, int, int, double, int, int, int)>[];
  final hiddenIds = <int>[];
  final focus = <(int, bool)>[];
  final pointerEvents = <(int, Map<String, Object?>)>[];
  final keyEvents = <(int, Map<String, Object?>)>[];
  final acting = <int>{};

  /// Makes a tab slowly, for a panel disposed before it arrives.
  Future<AbyssWebViewTab> Function(String url)? onCreateTab;

  @override
  List<AbyssWebViewTab> get tabs => List.unmodifiable(_tabs);

  @override
  AbyssWebViewTab? get activeTab {
    for (final tab in _tabs) {
      if (tab.id == _activeId) return tab;
    }
    return null;
  }

  @override
  bool isAgentActing(int id) => acting.contains(id);

  @override
  void selectTab(int id) {
    _activeId = id;
    selectedIds.add(id);
    notifyListeners();
  }

  @override
  Future<AbyssWebViewTab> createTab({String url = 'about:blank'}) async {
    createdUrls.add(url);
    if (onCreateTab case final create?) return create(url);
    final id = _nextId++;
    final tab = AbyssWebViewTab(id: id, textureId: 100 + id, url: url);
    _tabs.add(tab);
    _activeId = tab.id;
    notifyListeners();
    return tab;
  }

  @override
  Future<void> closeTab(int id) async {
    closedIds.add(id);
    _tabs.removeWhere((tab) => tab.id == id);
    if (_activeId == id) _activeId = _tabs.isEmpty ? null : _tabs.last.id;
    notifyListeners();
  }

  @override
  Future<void> navigate(int id, String url) async {
    navigations.add((id, url));
    _replace(id, url: url, loading: true);
    notifyListeners();
  }

  @override
  Future<void> goBack(int id) async => backIds.add(id);

  @override
  Future<void> goForward(int id) async => forwardIds.add(id);

  @override
  Future<void> reload(int id) async => reloadIds.add(id);

  @override
  Future<void> stop(int id) async => stopIds.add(id);

  @override
  void showNativeViewport(
    int id,
    int width,
    int height,
    double scale, {
    required Object owner,
    required int viewId,
    required int x,
    required int y,
  }) => shown.add((id, width, height, scale, viewId, x, y));

  @override
  void hideViewport(int id, {required Object owner}) => hiddenIds.add(id);

  @override
  VoidCallback suspendNativeOverlay() => () {};

  void showTabs(List<AbyssWebViewTab> tabs) {
    _tabs = [...tabs];
    if (!_tabs.any((tab) => tab.id == _activeId)) {
      _activeId = _tabs.isEmpty ? null : _tabs.first.id;
    }
    notifyListeners();
  }

  void _replace(
    int id, {
    String? url,
    String? title,
    bool? loading,
    bool? canGoBack,
    bool? canGoForward,
  }) {
    final index = _tabs.indexWhere((tab) => tab.id == id);
    if (index < 0) return;
    _tabs[index] = _tabs[index].copyWith(
      url: url,
      title: title,
      loading: loading,
      canGoBack: canGoBack,
      canGoForward: canGoForward,
    );
  }
}

Finder get _address => find.byKey(const ValueKey('browser-address'));

String _addressText(WidgetTester tester) => tester
    .widget<EditableText>(
      find.descendant(of: _address, matching: find.byType(EditableText)),
    )
    .controller
    .text;

Future<void> _pumpPanel(
  WidgetTester tester,
  _FakeBrowserService service, {
  double devicePixelRatio = 1,
}) async {
  tester.view.physicalSize = const Size(900, 600);
  tester.view.devicePixelRatio = devicePixelRatio;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: BrowserDockPanel(service: service)),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('the empty state opens a first tab and registers its viewport', (
    tester,
  ) async {
    final service = _FakeBrowserService();
    await _pumpPanel(tester, service, devicePixelRatio: 2);

    expect(find.byKey(const ValueKey('browser-dock')), findsOneWidget);
    expect(find.text('No page open'), findsOneWidget);
    expect(
      find.text("Open a tab to browse in Abyss's built-in browser."),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('browser-empty-new-tab')), findsOneWidget);
    expect(find.byKey(const ValueKey('browser-viewport')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('browser-empty-new-tab')));
    await tester.pump();
    await tester.pump();

    expect(service.createdUrls, ['about:blank']);
    expect(find.byKey(const ValueKey('browser-viewport')), findsOneWidget);
    final (id, width, height, scale, viewId, x, y) = service.shown.last;
    final rect = tester.getRect(find.byKey(const ValueKey('browser-viewport')));
    expect(id, service.activeTab!.id);
    expect(viewId, tester.view.viewId);
    expect(scale, 2);
    expect(
      (x, y, width, height),
      (rect.left * 2, rect.top * 2, rect.width * 2, rect.height * 2),
    );

    await tester.pumpWidget(const SizedBox());
    expect(service.hiddenIds, contains(id));
  });

  testWidgets('tabs switch, and the address follows the active tab', (
    tester,
  ) async {
    final service = _FakeBrowserService(
      tabs: const [
        AbyssWebViewTab(
          id: 1,
          textureId: 101,
          url: 'https://one.example/',
          title: 'One',
        ),
        AbyssWebViewTab(
          id: 2,
          textureId: 102,
          url: 'https://two.example/',
          title: 'Two',
        ),
      ],
    );
    await _pumpPanel(tester, service);

    expect(find.text('One'), findsOneWidget);
    expect(find.text('Two'), findsOneWidget);
    expect(_addressText(tester), 'https://one.example/');

    await tester.tap(find.byKey(const ValueKey('browser-tab-2')));
    await tester.pump();

    expect(service.selectedIds, [2]);
    expect(_addressText(tester), 'https://two.example/');
    expect(find.byKey(const ValueKey('browser-viewport')), findsOneWidget);
  });

  testWidgets('closing a tab closes it in the service', (tester) async {
    final service = _FakeBrowserService(
      tabs: const [
        AbyssWebViewTab(id: 1, textureId: 101, url: 'https://one.example/'),
        AbyssWebViewTab(id: 2, textureId: 102, url: 'https://two.example/'),
      ],
      activeId: 2,
    );
    await _pumpPanel(tester, service);

    await tester.tap(find.byKey(const ValueKey('browser-tab-close-2')));
    await tester.pump();

    expect(service.closedIds, [2]);
    expect(service.activeTab?.id, 1);
    expect(_addressText(tester), 'https://one.example/');
  });

  testWidgets('the address adds https:// and keeps a scheme it is given', (
    tester,
  ) async {
    final service = _FakeBrowserService(
      tabs: const [
        AbyssWebViewTab(id: 1, textureId: 101, url: 'https://start.example/'),
      ],
    );
    await _pumpPanel(tester, service);

    await tester.enterText(_address, 'example.com');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(service.navigations, [(1, 'https://example.com')]);

    await tester.enterText(_address, 'http://example.com/a');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(service.navigations.last, (1, 'http://example.com/a'));
  });

  testWidgets('a loading tab reloads to a stop button', (tester) async {
    final service = _FakeBrowserService(
      tabs: const [
        AbyssWebViewTab(
          id: 1,
          textureId: 101,
          url: 'https://one.example/',
          loading: true,
        ),
      ],
    );
    await _pumpPanel(tester, service);

    expect(find.byKey(const ValueKey('browser-stop')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('browser-stop')));
    await tester.pump();
    expect(service.stopIds, [1]);

    service.showTabs(const [
      AbyssWebViewTab(id: 1, textureId: 101, url: 'https://one.example/'),
    ]);
    await tester.pump();

    expect(find.byKey(const ValueKey('browser-reload')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('browser-reload')));
    await tester.pump();
    expect(service.reloadIds, [1]);
  });

  testWidgets('an agent acting in a tab is marked', (tester) async {
    final service = _FakeBrowserService(
      tabs: const [
        AbyssWebViewTab(id: 1, textureId: 101, url: 'https://one.example/'),
      ],
    );
    service.acting.add(1);
    await _pumpPanel(tester, service);

    expect(find.byKey(const ValueKey('browser-tab-agent-1')), findsOneWidget);
  });

  testWidgets('inactive IndexedStack tab hides its native child', (
    tester,
  ) async {
    final service = _FakeBrowserService(
      tabs: const [AbyssWebViewTab(id: 1, url: 'about:blank')],
    );
    final active = ValueNotifier(true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: active,
            builder: (context, shown, _) => IndexedStack(
              index: shown ? 0 : 1,
              children: [
                TickerMode(
                  enabled: shown,
                  child: BrowserDockPanel(service: service),
                ),
                const SizedBox.expand(),
              ],
            ),
          ),
        ),
      ),
    );
    expect(service.shown, isNotEmpty);
    service.shown.clear();
    active.value = false;
    await tester.pump();
    expect(service.hiddenIds, [1]);
    expect(service.shown, isEmpty);
    active.value = true;
    await tester.pump();
    expect(service.shown.last.$1, 1);
  });

  testWidgets('says how to install WebView2 when the runtime is missing', (
    tester,
  ) async {
    final service = _FakeBrowserService(available: false, runtimeMissing: true);
    await _pumpPanel(tester, service);

    expect(
      find.byKey(const ValueKey('browser-runtime-missing')),
      findsOneWidget,
    );
    expect(find.text('WebView2 Runtime is missing'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('browser-download-runtime')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('browser-viewport')), findsNothing);
  });

  testWidgets('shows progress while the browser starts', (tester) async {
    final service = _FakeBrowserService(available: false, initializing: true);
    await _pumpPanel(tester, service);

    expect(find.byKey(const ValueKey('browser-initializing')), findsOneWidget);
    expect(find.text('Starting the browser…'), findsOneWidget);
  });

  testWidgets('says the built-in browser is Windows only elsewhere', (
    tester,
  ) async {
    final service = _FakeBrowserService(available: false);
    await _pumpPanel(tester, service);

    // In an Abyss build on Windows the platform has the browser; there, an
    // unavailable service reads as not started yet.
    if (EmbeddedBrowserService.supported) {
      expect(
        find.byKey(const ValueKey('browser-initializing')),
        findsOneWidget,
      );
    } else {
      expect(find.byKey(const ValueKey('browser-unsupported')), findsOneWidget);
      expect(
        find.text('The built-in browser is only available on Windows.'),
        findsOneWidget,
      );
    }
  });

  testWidgets('a tab created after the panel is gone is not selected', (
    tester,
  ) async {
    final service = _FakeBrowserService();
    final pending = Completer<AbyssWebViewTab>();
    service.onCreateTab = (_) => pending.future;
    await _pumpPanel(tester, service);

    await tester.tap(find.byKey(const ValueKey('browser-empty-new-tab')));
    await tester.pump();
    expect(service.createdUrls, ['about:blank']);

    await tester.pumpWidget(const SizedBox());
    pending.complete(
      const AbyssWebViewTab(
        id: 42,
        textureId: 142,
        url: 'https://late.example/',
      ),
    );
    await tester.pump();

    expect(service.selectedIds, isEmpty);
  });
}
