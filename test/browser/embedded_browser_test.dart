import 'dart:async';
import 'dart:io';

import 'package:abyss_webview/abyss_webview.dart';
import 'package:baocode/browser/browser_bridge.dart';
import 'package:baocode/browser/browser_tools.dart';
import 'package:baocode/browser/embedded_browser.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late BrowserBridge bridge;
  late _FakeAbyssWebViewPlatform platform;
  late AbyssWebViewController controller;
  late EmbeddedBrowserService service;
  late EmbeddedBrowserConnection connection;
  late Directory work;

  setUp(() async {
    bridge = BrowserBridge.instance;
    bridge
      ..enabled = true
      ..preferred = null;
    platform = _FakeAbyssWebViewPlatform();
    controller = AbyssWebViewController(platform: platform);
    work = Directory.systemTemp.createTempSync('abyss-webview-');
    addTearDown(() => work.deleteSync(recursive: true));
    service = EmbeddedBrowserService(
      controller: controller,
      bridge: bridge,
      supported: true,
      userDataDir: work.path,
    );
    expect(await service.start(), isTrue);
    connection = bridge.browsers.whereType<EmbeddedBrowserConnection>().single;
  });

  tearDown(() async {
    service.dispose();
    controller.dispose();
    bridge
      ..preferred = null
      ..enabled = true;
    await pumpEventQueue();
  });

  group('web-safe addresses', () {
    test('plain hosts become https, and the web schemes are kept', () {
      expect(
        EmbeddedBrowserService.webSafeUrl('example.com'),
        'https://example.com',
      );
      expect(
        EmbeddedBrowserService.webSafeUrl('http://example.com/a'),
        'http://example.com/a',
      );
      expect(
        EmbeddedBrowserService.webSafeUrl('https://example.com/a?b=1'),
        'https://example.com/a?b=1',
      );
      expect(
        EmbeddedBrowserService.webSafeUrl('//example.com'),
        'https://example.com',
      );
      expect(EmbeddedBrowserService.webSafeUrl('about:blank'), 'about:blank');
      expect(EmbeddedBrowserService.webSafeUrl(''), 'about:blank');
    });

    test('file, javascript and browser-internal addresses are refused', () {
      for (final url in [
        'file:///C:/Windows/win.ini',
        'javascript:alert(1)',
        'chrome://settings',
        'devtools://devtools/bundled/inspector.html',
      ]) {
        expect(
          () => EmbeddedBrowserService.webSafeUrl(url),
          throwsA(isA<BrowserError>()),
          reason: url,
        );
      }
    });
  });

  group('typed commands', () {
    test('tabs.list is empty until an agent opens a tab', () async {
      expect(await connection.request('tabs.list'), isEmpty);
    });

    test(
      'tabs.create opens a tab, makes it active, and asks for the panel',
      () async {
        final reveals = <void>[];
        final subscription = service.revealRequests.listen(reveals.add);
        addTearDown(subscription.cancel);

        final tab = await connection.request('tabs.create', {
          'url': 'example.com',
        }) as Map<String, Object?>;

        final id = tab['tabId'] as int;
        expect(tab['id'], id);
        expect(tab['url'], 'https://example.com');
        expect(tab['active'], isTrue);
        expect(service.tabs.single.id, id);
        expect(service.activeTab?.id, id);
        expect(await connection.request('tabs.list'), [
          containsPair('tabId', id),
        ]);
        await pumpEventQueue();
        expect(reveals, hasLength(1));
      },
    );

    test('tabs.close closes the tab the tools name', () async {
      final tab = await connection.request('tabs.create', {}) as Map;
      final id = tab['tabId'] as int;

      expect(await connection.request('tabs.close', {'tabId': id}), 'Closed.');
      expect(service.tabs, isEmpty);
      expect(service.activeTab, isNull);
    });

    test('cdp is forwarded, with the timeout, and Page.navigate is kept on the web', () async {
      final id =
          (await connection.request('tabs.create', {}) as Map)['tabId'] as int;
      platform.cdpResults['Page.getLayoutMetrics'] = {
        'cssVisualViewport': {'clientWidth': 800},
      };

      final result = await connection.cdp(id, 'Page.getLayoutMetrics');
      expect(result['cssVisualViewport'], {'clientWidth': 800});
      expect(platform.calls.last.method, 'Page.getLayoutMetrics');

      await connection.cdp(id, 'Page.navigate', {'url': 'example.test/next'});
      expect(platform.calls.last.params['url'], 'https://example.test/next');

      await expectLater(
        connection.cdp(id, 'Page.navigate', {'url': 'file:///secret'}),
        throwsA(isA<BrowserError>()),
      );
    });

    test(
      'debugging, interception, emulation and scripting are refused',
      () async {
        final id =
            (await connection.request('tabs.create', {}) as Map)['tabId']
                as int;

        for (final method in [
          'Debugger.enable',
          'Fetch.enable',
          'Network.setCookie',
          'Network.setCacheDisabled',
          'Runtime.callFunctionOn',
          'Runtime.addBinding',
          'Page.addScriptToEvaluateOnNewDocument',
          'Page.setInterceptFileChooserDialog',
          'DOM.setFileInputFiles',
          'Emulation.setDeviceMetricsOverride',
          'Target.setAutoAttach',
          'Storage.clearDataForOrigin',
          'Tracing.start',
          'Overlay.enable',
        ]) {
          await expectLater(
            connection.cdp(id, method),
            throwsA(isA<BrowserError>()),
            reason: method,
          );
        }
      },
    );

    test('the ordinary page tools\' methods are passed on', () async {
      final id =
          (await connection.request('tabs.create', {}) as Map)['tabId'] as int;

      for (final method in [
        'Page.navigate',
        'Page.reload',
        'Page.getLayoutMetrics',
        'Page.captureScreenshot',
        'Runtime.evaluate',
        'Input.dispatchMouseEvent',
        'Input.dispatchKeyEvent',
        'Input.insertText',
      ]) {
        await connection.cdp(id, method);
        expect(platform.calls.last.method, method, reason: method);
      }
    });

    test('cdp sessions, call, subscribe and configure are refused', () async {
      final id =
          (await connection.request('tabs.create', {}) as Map)['tabId'] as int;

      await expectLater(
        connection.cdp(
          id,
          'Runtime.evaluate',
          const {},
          const Duration(seconds: 1),
          'session-1',
        ),
        throwsA(isA<BrowserError>()),
      );
      await expectLater(
        connection.call('tabs.query'),
        throwsA(isA<BrowserError>()),
      );
      await expectLater(
        connection.subscribe(const ['tabs.onActivated']),
        throwsA(isA<BrowserError>()),
      );
      await expectLater(
        connection.configure(const {}),
        throwsA(isA<BrowserError>()),
      );
    });
  });

  group('events', () {
    test(
      'page events are forwarded as CDP events of this connection',
      () async {
        final id =
            (await connection.request('tabs.create', {}) as Map)['tabId']
                as int;
        final events = <BrowserEvent>[];
        final subscription = bridge.events.listen(events.add);
        addTearDown(subscription.cancel);

        await platform.emit(
          MethodCall('onCdpEvent', {
            'tabId': id,
            'method': 'Page.loadEventFired',
            'paramsJson': '{"timestamp":12.5}',
          }),
        );
        await pumpEventQueue();

        final event = events.singleWhere(
          (event) => event.event == 'cdp' && event.tabId == id,
        );
        expect(identical(event.connection, connection), isTrue);
        expect(event.message['method'], 'Page.loadEventFired');
        expect((event.message['params'] as Map)['timestamp'], 12.5);
      },
    );

    test(
      'a page asking for a new window opens a tab and reveals the panel',
      () async {
        await connection.request('tabs.create', {});
        final reveals = <void>[];
        final subscription = service.revealRequests.listen(reveals.add);
        addTearDown(subscription.cancel);

        await platform.emit(
          MethodCall('onNewWindowRequested', {
            'sourceTabId': 1,
            'url': 'https://example.com/opened',
          }),
        );
        await _until(() => service.tabs.length == 2);

        expect(service.tabs.last.url, 'https://example.com/opened');
        expect(service.activeTab?.id, service.tabs.last.id);
        await pumpEventQueue();
        expect(reveals, isNotEmpty);
      },
    );
  });

  group('the panel service', () {
    test(
      'nested overlays restore only the currently mounted viewport',
      () async {
        final id =
            (await connection.request('tabs.create', {}) as Map)['tabId']
                as int;
        final owner = Object();
        service.showNativeViewport(
          id,
          800,
          600,
          1.5,
          owner: owner,
          viewId: 7,
          x: 90,
          y: 42,
        );
        expect(platform.viewports.last, (id, 7, 90, 42, 800, 600, 1.5, true));
        final menu = service.suspendNativeOverlay();
        final dialog = service.suspendNativeOverlay();
        expect(platform.viewports.map((v) => v.$8), [true, false]);
        menu();
        menu();
        expect(platform.viewports.last.$8, false);
        service.showNativeViewport(
          id,
          800,
          600,
          1.5,
          owner: owner,
          viewId: 8,
          x: 20,
          y: 30,
        );
        dialog();
        expect(platform.viewports.last, (id, 8, 20, 30, 800, 600, 1.5, true));
        final drag = service.suspendNativeOverlay();
        service.hideViewport(id, owner: owner);
        drag();
        expect(platform.viewports.last.$8, false);
      },
    );

    test(
      'an agent acting in a tab is shown while its CDP request runs',
      () async {
        final id =
            (await connection.request('tabs.create', {}) as Map)['tabId']
                as int;
        final answering = Completer<Object?>();
        platform.answer = answering.future;

        final request = connection.cdp(id, 'Runtime.evaluate', {
          'expression': '1',
        });
        await pumpEventQueue();
        expect(service.isAgentActing(id), isTrue);

        answering.complete({
          'result': {'value': 1},
        });
        await request;
        await pumpEventQueue();
        expect(service.isAgentActing(id), isFalse);
        platform.answer = null;
      },
    );
  });

  group('agent tools', () {
    test('with the built-in browser alone, only the ordinary page tools '
        'are offered', () {
      BrowserTools.register(embeddedOnly: true);
      addTearDown(BrowserTools.unregister);

      for (final name in [
        'browser_tabs',
        'browser_open',
        'browser_navigate',
        'browser_close',
        'browser_snapshot',
        'browser_screenshot',
        'browser_click',
        'browser_type',
        'browser_press',
        'browser_scroll',
      ]) {
        expect(
          ClaudeSdkTools.called('mcp__baocode__$name'),
          isNotNull,
          reason: name,
        );
      }
      for (final name in [
        'browser_evaluate',
        'browser_debugger',
        'browser_inspect',
        'browser_intercept',
        'browser_network',
        'browser_emulate',
        'browser_storage',
        'browser_history',
      ]) {
        expect(
          ClaudeSdkTools.called('mcp__baocode__$name'),
          isNull,
          reason: name,
        );
      }
    });

    test('the built-in connection refuses what is not an ordinary page '
        'method', () {
      expect(
        EmbeddedBrowserConnection.allowedTools,
        isNot(contains('browser_evaluate')),
      );
      expect(
        EmbeddedBrowserConnection.allowedCdpMethods,
        isNot(contains('Debugger.enable')),
      );
    });
  });

  group('settings', () {
    test(
      'turned off, the tools cannot reach the tabs, which stay usable by hand',
      () async {
        final id =
            (await connection.request('tabs.create', {}) as Map)['tabId']
                as int;

        bridge.enabled = false;
        expect(bridge.active, isNull);
        await expectLater(
          connection.request('tabs.list'),
          throwsA(isA<BrowserError>()),
        );
        await expectLater(
          connection.cdp(id, 'Runtime.evaluate', {'expression': '1'}),
          throwsA(isA<BrowserError>()),
        );
        // The built-in browser itself is still there for the user.
        expect(service.available, isTrue);
        expect(service.tabs.single.id, id);

        bridge.enabled = true;
        expect(identical(bridge.active, connection), isTrue);
        expect(await connection.request('tabs.list'), hasLength(1));
      },
    );

    test('the bridge knows the built-in browser as its default', () {
      expect(bridge.browsers, contains(connection));
      expect(identical(bridge.active, connection), isTrue);

      bridge.preferred = EmbeddedBrowserConnection.executableName;
      expect(identical(bridge.chosen, connection), isTrue);

      bridge.preferred = r'C:\nowhere\chrome.exe';
      expect(bridge.chosen, isNull);
      expect(identical(bridge.active, connection), isTrue);
    });
  });

  group('runtime', () {
    test(
      'a missing runtime is said, and no connection is registered',
      () async {
        final otherPlatform = _FakeAbyssWebViewPlatform()
          ..initialization = const AbyssWebViewInitialization(
            supported: false,
            error: 'WebView2 runtime not found',
          );
        final otherController = AbyssWebViewController(platform: otherPlatform);
        final other = EmbeddedBrowserService(
          controller: otherController,
          bridge: bridge,
          supported: true,
          userDataDir: work.path,
        );
        addTearDown(() {
          other.dispose();
          otherController.dispose();
        });

        final registered = bridge.browsers
            .whereType<EmbeddedBrowserConnection>()
            .length;
        expect(await other.start(), isFalse);
        expect(other.available, isFalse);
        expect(other.runtimeMissing, isTrue);
        expect(
          bridge.browsers.whereType<EmbeddedBrowserConnection>(),
          hasLength(registered),
        );
        await expectLater(other.createTab(), throwsA(isA<StateError>()));
      },
    );
  });
}

Future<void> _until(bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!done() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// A platform that answers from memory and lets a test say what the native
/// side would: tab state, CDP events and new-window requests.
class _FakeAbyssWebViewPlatform extends AbyssWebViewPlatform {
  Future<Object?> Function(MethodCall call)? _handler;

  final List<({String method, Map<String, Object?> params})> calls = [];
  final viewports = <(int, int, int, int, int, int, double, bool)>[];

  AbyssWebViewInitialization initialization = const AbyssWebViewInitialization(
    supported: true,
    runtimeVersion: '120.0.0.0',
  );

  /// A CDP answer to wait on (for the acting indicator); null answers at once.
  Future<Object?>? answer;

  final Map<String, Object?> cdpResults = {};

  @override
  void setMethodCallHandler(
    Future<Object?> Function(MethodCall call)? handler,
  ) {
    _handler = handler;
  }

  @override
  Future<AbyssWebViewInitialization> initialize({
    required String userDataDir,
  }) async {
    calls.add((method: 'initialize', params: {'userDataDir': userDataDir}));
    return initialization;
  }

  @override
  Future<AbyssWebViewTab> createTab({
    String url = 'about:blank',
    int width = 1280,
    int height = 800,
    double scale = 1,
  }) async {
    final id = _nextId++;
    return AbyssWebViewTab(
      id: id,
      textureId: id * 10,
      url: url,
      title: 'Tab $id',
    );
  }

  int _nextId = 1;

  @override
  Future<void> closeTab(int tabId) async {}

  @override
  Future<void> setViewportBounds(
    int tabId, {
    required int viewId,
    required int x,
    required int y,
    required int width,
    required int height,
    required double scale,
    required bool visible,
  }) async =>
      viewports.add((tabId, viewId, x, y, width, height, scale, visible));

  @override
  Future<void> navigate(int tabId, String url) async {
    calls.add((method: 'navigate', params: {'tabId': tabId, 'url': url}));
  }

  @override
  Future<void> goBack(int tabId) async {}
  @override
  Future<void> goForward(int tabId) async {}
  @override
  Future<void> reload(int tabId) async {}
  @override
  Future<void> stop(int tabId) async {}

  @override
  Future<Object?> callCdp(
    int tabId,
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    calls.add((method: method, params: params));
    if (answer case final pending?) return pending;
    return cdpResults[method] ?? const <String, Object?>{};
  }

  @override
  Future<void> subscribeCdpEvent(int tabId, String eventName) async {}
  @override
  Future<void> unsubscribeCdpEvent(int tabId, String eventName) async {}

  Future<void> emit(MethodCall call) async {
    final handler = _handler;
    if (handler == null) throw StateError('No native handler is set.');
    await handler(call);
  }
}
