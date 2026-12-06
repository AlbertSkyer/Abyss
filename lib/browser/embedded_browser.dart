import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:abyss_webview/abyss_webview.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/app_edition.dart';
import '../platform/data_dir.dart';
import 'browser_bridge.dart';

/// A CDP event a tab of the embedded browser told, its `paramsJson` decoded.
@immutable
class EmbeddedCdpEvent {
  const EmbeddedCdpEvent(
    this.tabId,
    this.method,
    this.params, {
    this.sessionId,
  });

  final int tabId;
  final String method;
  final Map<String, Object?> params;
  final String? sessionId;
}

/// The built-in WebView2 browser: its tabs and native viewport. The Workbench hosts it
/// (the 'browser' Dock panel); agents reach the same tabs through
/// [EmbeddedBrowserConnection] on [BrowserBridge].
///
/// Only Abyss on Windows has it ([supported]). Its profile is the app's own
/// ([DataDirectory.current]/webview), never Edge's or another product's,
/// and it opens no debugging port: the native side talks to WebView2 in
/// process.
class EmbeddedBrowserService extends ChangeNotifier {
  EmbeddedBrowserService({
    AbyssWebViewController? controller,
    BrowserBridge? bridge,
    bool? supported,
    String? userDataDir,
  }) : _controller = controller ?? AbyssWebViewController(),
       _bridge = bridge ?? BrowserBridge.instance,
       _supported = supported ?? EmbeddedBrowserService.supported,
       // A public `userDataDir` name, not the field's private one.
       // ignore: prefer_initializing_formals
       _userDataDir = userDataDir,
       _ownsController = controller == null {
    _controller.addListener(_tabsChanged);
    _cdpSubscription = _controller.cdpEvents.listen(_forwardCdp);
  }

  static final instance = EmbeddedBrowserService();

  /// Whether this build may have the built-in browser: Abyss alone, on
  /// Windows. Other builds and platforms leave it out.
  static bool get supported =>
      !kIsWeb && Platform.isWindows && AppEdition.isAbyss;

  /// The schemes a page may be opened with here: the web's, and the blank
  /// page. Anything else (file, javascript, devtools, chrome…) is refused:
  /// agents steer this browser, and it must not reach the machine.
  @visibleForTesting
  static String webSafeUrl(String url) {
    var candidate = url.trim();
    if (candidate.isEmpty) return 'about:blank';
    if (candidate.toLowerCase() == 'about:blank') return 'about:blank';
    if (candidate.startsWith('//')) {
      candidate = 'https:$candidate';
    } else if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(candidate)) {
      // No scheme: the web's is https. `localhost:3000` and the like are
      // hosts, not schemes.
      candidate = 'https://$candidate';
    }
    final uri = Uri.tryParse(candidate);
    if (uri == null) {
      throw const BrowserError('That is not a web address.');
    }
    switch (uri.scheme.toLowerCase()) {
      case 'http' || 'https':
        return candidate;
      case 'about':
        // WebView2 understands about:blank; other about: pages are not web.
        if (uri.path.toLowerCase() == 'blank') return 'about:blank';
    }
    throw const BrowserError(
      'The built-in browser opens web pages only '
      '(http, https or about:blank).',
    );
  }

  final AbyssWebViewController _controller;
  final BrowserBridge _bridge;
  final bool _supported;
  final bool _ownsController;
  final String? _userDataDir;

  late final StreamSubscription<Map<String, Object?>> _cdpSubscription;
  final StreamController<EmbeddedCdpEvent> _events =
      StreamController<EmbeddedCdpEvent>.broadcast();
  final StreamController<void> _reveals = StreamController<void>.broadcast();
  final Map<int, int> _acting = {};

  Future<bool>? _starting;
  bool _initializing = false;
  bool _initialized = false;
  AbyssWebViewInitialization? _initialization;
  int? _activeId;
  EmbeddedBrowserConnection? _connection;
  StreamSubscription<({int sourceTabId, String url})>? _newWindows;
  (int width, int height, double scale)? _viewport;

  /// Whether WebView2 answered and its tabs can be made.
  bool get available => _supported && _initialized && !runtimeMissing;

  /// Whether the runtime is being asked for now.
  bool get initializing => _initializing;

  /// Whether there is no usable WebView2 runtime (not installed, or the
  /// platform said no): the panel shows where to get it.
  bool get runtimeMissing =>
      _initialized && !(_initialization?.supported ?? false);

  /// The runtime's error, when it could not be used.
  String? get initializationError => _initialization?.error;

  /// The connection agents reach these tabs through, once available.
  EmbeddedBrowserConnection? get connection => _connection;

  /// What the tabs' pages tell (the page events the native side passes on),
  /// as [EmbeddedBrowserConnection] forwards them to [BrowserBridge.events].
  Stream<EmbeddedCdpEvent> get events => _events.stream;

  /// The tabs, in the order they were opened.
  List<AbyssWebViewTab> get tabs => _controller.tabs;

  /// The tab the panel shows, and the agents' `active` tab.
  AbyssWebViewTab? get activeTab {
    final tabs = this.tabs;
    if (tabs.isEmpty) return null;
    for (final tab in tabs) {
      if (tab.id == _activeId) return tab;
    }
    return tabs.last;
  }

  /// Emits when a tab was opened for the user to see: an agent opened one,
  /// or a page asked for a new window. The Workbench shows the 'browser'
  /// Dock panel then.
  Stream<void> get revealRequests => _reveals.stream;

  /// Whether an agent acts in [id] now (its toolbar dot).
  bool isAgentActing(int id) => (_acting[id] ?? 0) > 0;

  /// Starts the app's built-in browser once, if this build has it: the
  /// Workbench does at launch, so the agents' tools are there without the
  /// extension.
  static Future<void> autoStart() async {
    if (!supported) return;
    await instance.start();
  }

  /// Starts the runtime, once, returning whether the built-in browser is
  /// available: an agent's first tab, the panel, or [autoStart] may ask.
  Future<bool> start() => _starting ??= _start();

  Future<bool> _start() async {
    if (!_supported) return false;
    _initializing = true;
    notifyListeners();
    AbyssWebViewInitialization initialization;
    try {
      final folder =
          _userDataDir ?? p.join(DataDirectory.current.path, 'webview');
      await Directory(folder).create(recursive: true);
      initialization = await _controller.initialize(folder);
    } on Object catch (error) {
      initialization = AbyssWebViewInitialization(
        supported: false,
        error: '$error',
      );
    }
    _initialization = initialization;
    _initialized = true;
    _initializing = false;
    if (initialization.supported) {
      final connection = _connection ??= EmbeddedBrowserConnection(
        _bridge,
        this,
      );
      _bridge.registerEmbedded(connection);
      _newWindows ??= _controller.newWindowRequests.listen(_newWindow);
    }
    notifyListeners();
    return available;
  }

  /// Opens a tab, makes it the active one, and has its page events told.
  Future<AbyssWebViewTab> createTab({String url = 'about:blank'}) async {
    if (!available) await start();
    if (!available) {
      throw StateError(
        runtimeMissing
            ? 'The WebView2 runtime is not installed: the built-in browser '
                  'cannot open pages.'
            : 'The built-in browser is not available on this computer.',
      );
    }
    final safe = webSafeUrl(url);
    final viewport = _viewport;
    final tab = await _controller.createTab(
      url: safe,
      width: viewport?.$1 ?? 1280,
      height: viewport?.$2 ?? 800,
      scale: viewport?.$3 ?? 1,
    );
    _activeId = tab.id;
    await _subscribeToPageEvents(tab.id);
    notifyListeners();
    return tab;
  }

  Future<void> closeTab(int id) async {
    await _controller.closeTab(id);
    _acting.remove(id);
    if (_activeId == id) _activeId = tabs.isEmpty ? null : tabs.last.id;
    notifyListeners();
  }

  /// Makes [id] the active tab.
  void selectTab(int id) {
    if (!tabs.any((tab) => tab.id == id)) return;
    if (_activeId != id) {
      _activeId = id;
      notifyListeners();
    }
  }

  /// Goes to a web page in [id].
  Future<void> navigate(int id, String url) =>
      _controller.navigate(id, webSafeUrl(url));

  Future<void> goBack(int id) => _controller.goBack(id);
  Future<void> goForward(int id) => _controller.goForward(id);
  Future<void> reload(int id) => _controller.reload(id);
  Future<void> stop(int id) => _controller.stop(id);

  ({
    Object owner,
    int id,
    int viewId,
    int x,
    int y,
    int width,
    int height,
    double scale,
  })?
  _nativeViewport;
  int _overlayLocks = 0;
  bool _disposed = false;

  /// Positions the native child in physical pixels within its Flutter view.
  void showNativeViewport(
    int id,
    int width,
    int height,
    double scale, {
    required Object owner,
    required int viewId,
    required int x,
    required int y,
  }) {
    if (_disposed ||
        activeTab?.id != id ||
        width <= 0 ||
        height <= 0 ||
        !scale.isFinite ||
        scale <= 0) {
      return;
    }
    final next = (
      owner: owner,
      id: id,
      viewId: viewId,
      x: x,
      y: y,
      width: width,
      height: height,
      scale: scale,
    );
    final old = _nativeViewport;
    if (old == next) return;
    if (old != null && old.id != id) hideViewport(old.id, owner: old.owner);
    _viewport = ((width / scale).round(), (height / scale).round(), scale);
    _nativeViewport = next;
    if (_overlayLocks == 0) _applyViewport(visible: true);
  }

  void hideViewport(int id, {required Object owner}) {
    final viewport = _nativeViewport;
    if (viewport == null ||
        viewport.id != id ||
        !identical(owner, viewport.owner)) {
      return;
    }
    _applyViewport(visible: false);
    _nativeViewport = null;
  }

  void _applyViewport({required bool visible}) {
    final v = _nativeViewport;
    if (v == null || (visible && activeTab?.id != v.id)) return;
    unawaited(
      _quiet(
        _controller.platform.setViewportBounds(
          v.id,
          viewId: v.viewId,
          x: v.x,
          y: v.y,
          width: v.width,
          height: v.height,
          scale: v.scale,
          visible: visible,
        ),
      ),
    );
  }

  static VoidCallback suspendOverlayIfSupported() =>
      supported ? instance.suspendNativeOverlay() : () {};

  /// Keep the native child hidden until the last overlapping UI releases it.
  VoidCallback suspendNativeOverlay() {
    if (_disposed) return () {};
    if (_overlayLocks++ == 0) _applyViewport(visible: false);
    var released = false;
    return () {
      if (released || _disposed) return;
      released = true;
      if (--_overlayLocks == 0) _applyViewport(visible: true);
    };
  }

  /// Asks a tab's page [method] of the DevTools protocol. Only
  /// [EmbeddedBrowserConnection.allowedCdpMethods] are passed on (the
  /// ordinary page tools'), and a navigation is kept to [webSafeUrl]: no
  /// debugging, interception or evaluation reaches the built-in browser
  /// through here either.
  Future<Object?> callCdp(
    int id,
    String method,
    Map<String, Object?> params,
    Duration timeout,
  ) {
    if (!EmbeddedBrowserConnection.allowedCdpMethods.contains(method)) {
      throw BrowserError(
        'The built-in browser does not pass on $method: only the ordinary '
        'page tools work there.',
      );
    }
    final safe = method == 'Page.navigate' && params['url'] != null
        ? {...params, 'url': webSafeUrl('${params['url']}')}
        : params;
    return _controller.callCdp(id, method, safe).timeout(timeout);
  }

  /// Says an agent began acting in [id]: its dot shows.
  void beginAgentAction(int id) {
    _acting[id] = (_acting[id] ?? 0) + 1;
    notifyListeners();
  }

  /// Says an agent's action in [id] ended.
  void endAgentAction(int id) {
    final count = (_acting[id] ?? 0) - 1;
    if (count <= 0) {
      _acting.remove(id);
    } else {
      _acting[id] = count;
    }
    notifyListeners();
  }

  /// Asks the Workbench to show the 'browser' panel (an agent opened a tab).
  void reveal() => _reveals.add(null);

  Future<void> _subscribeToPageEvents(int id) async {
    // What the tools wait on (a page loaded, a dialog) and what the panel's
    // title needs: the page's own events, forwarded as they come.
    for (final method in const [
      'Page.loadEventFired',
      'Page.frameNavigated',
      'Page.domContentEventFired',
      'Page.javascriptDialogOpening',
      'Page.javascriptDialogClosed',
    ]) {
      try {
        await _controller.platform.subscribeCdpEvent(id, method);
      } on Object {
        // A runtime from before the subscription: the rest still work.
      }
    }
  }

  Future<void> _newWindow(({int sourceTabId, String url}) request) async {
    try {
      await createTab(url: request.url);
      reveal();
    } on Object catch (error) {
      debugPrint('embedded browser: new window refused: $error');
    }
  }

  void _tabsChanged() {
    final tabs = _controller.tabs;
    if (_activeId == null && tabs.isNotEmpty) {
      _activeId = tabs.last.id;
    } else if (_activeId != null && !tabs.any((tab) => tab.id == _activeId)) {
      _activeId = tabs.isEmpty ? null : tabs.last.id;
    }
    notifyListeners();
  }

  void _forwardCdp(Map<String, Object?> message) {
    final tabId = (message['tabId'] as num?)?.toInt();
    final method = message['method'] as String?;
    if (tabId == null || method == null) return;
    var params = const <String, Object?>{};
    final raw = message['paramsJson'];
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) params = decoded.cast<String, Object?>();
      } on FormatException {
        return;
      }
    } else if (message['params'] case final Map map) {
      params = map.cast<String, Object?>();
    }
    _events.add(
      EmbeddedCdpEvent(
        tabId,
        method,
        params,
        sessionId: message['sessionId'] as String?,
      ),
    );
  }

  static Future<void> _quiet(Future<void> future) async {
    try {
      await future;
    } on Object {
      // A tab that closed meanwhile, or a runtime that is gone: the panel
      // says so from the tabs' state.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    final viewport = _nativeViewport;
    if (viewport != null) hideViewport(viewport.id, owner: viewport.owner);
    _controller.removeListener(_tabsChanged);
    unawaited(_cdpSubscription.cancel());
    final newWindows = _newWindows;
    if (newWindows != null) unawaited(newWindows.cancel());
    unawaited(_events.close());
    unawaited(_reveals.close());
    final connection = _connection;
    if (connection != null) {
      _bridge.unregisterEmbedded(connection);
      connection.dispose();
    }
    if (_ownsController) _controller.dispose();
    super.dispose();
  }
}

/// The embedded browser as [BrowserBridge] sees it: the agents' typed
/// commands (`tabs.list`, `tabs.create`, `tabs.close`, `cdp`) mapped to
/// [EmbeddedBrowserService], and its page events forwarded as CDP events.
///
/// It declares no `cdp.session` and no `call`: the built-in browser has no
/// debugging port and no extension, and those commands are refused rather
/// than passed through. Of the DevTools protocol, only what the Phase 1
/// ordinary page tools need is passed on ([allowedCdpMethods]); debugging,
/// network interception, emulation and the like stay the extension's.
class EmbeddedBrowserConnection extends BrowserConnection {
  EmbeddedBrowserConnection(super._bridge, this.service) {
    browser = displayNameValue;
    executable = executableName;
    protocol = BrowserBridge.protocol;
    capabilities = const {};
    _cdpSubscription = service._events.stream.listen(_forward);
  }

  /// The executable-like identity Settings → Browser keeps for it.
  static const executableName = 'abyss-embedded-browser';

  /// Its name in Settings → Browser and the tools' answers.
  static const displayNameValue = 'Abyss 内置浏览器';

  /// The agent-facing tools the built-in browser serves: the ordinary page
  /// tools of Phase 1 (tabs, open, navigate, snapshot, screenshot and the
  /// input actions), not the extension's debugging, inspection,
  /// interception or evaluation tools.
  static const allowedTools = {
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
  };

  /// The DevTools methods those tools use: navigation and page load, the
  /// page helper's `Runtime.evaluate`, the input events, screenshots, and
  /// the domains whose events the records keep (no debugging, Fetch,
  /// emulation, storage, tracing or scripting).
  static const allowedCdpMethods = {
    'Page.enable',
    'Page.navigate',
    'Page.reload',
    'Page.getLayoutMetrics',
    'Page.captureScreenshot',
    'Page.handleJavaScriptDialog',
    'Runtime.enable',
    'Runtime.evaluate',
    'Network.enable',
    'Log.enable',
    'Performance.enable',
    'Input.dispatchMouseEvent',
    'Input.dispatchKeyEvent',
    'Input.insertText',
  };

  final EmbeddedBrowserService service;
  StreamSubscription<EmbeddedCdpEvent>? _cdpSubscription;

  @override
  String get displayName => displayNameValue;

  /// Always of this app's [BrowserBridge.protocol].
  @override
  bool get compatible => true;

  @override
  Future<Object?> request(
    String method, [
    Map<String, Object?> params = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (!bridge.enabled) {
      throw const BrowserError(
        'The browser tools are turned off in Settings → Browser.',
      );
    }
    switch (method) {
      case 'tabs.list':
        return [for (final tab in service.tabs) _tab(tab)];
      case 'tabs.create':
        final tab = await service.createTab(
          url: params['url'] as String? ?? 'about:blank',
        );
        service.reveal();
        return _tab(tab);
      case 'tabs.close':
        final id = params['tabId'];
        if (id is! int) {
          throw const BrowserError('No tab was given to close.');
        }
        await service.closeTab(id);
        return 'Closed.';
      case 'cdp':
        final sessionId = params['sessionId'];
        if (sessionId != null) {
          throw const BrowserError(
            'The built-in browser does not support CDP sessions.',
          );
        }
        final tabId = params['tabId'];
        final cdpMethod = params['method'];
        if (tabId is! int || cdpMethod is! String) {
          throw const BrowserError('The CDP request has no tab or method.');
        }
        if (!allowedCdpMethods.contains(cdpMethod)) {
          throw BrowserError(
            'The built-in browser does not pass on $cdpMethod: only the '
            'ordinary page tools work there.',
          );
        }
        final cdpParams =
            (params['params'] as Map?)?.cast<String, Object?>() ?? const {};
        service.beginAgentAction(tabId);
        try {
          return await service.callCdp(tabId, cdpMethod, cdpParams, timeout);
        } finally {
          service.endAgentAction(tabId);
        }
      case 'call' || 'subscribe' || 'configure':
        throw BrowserError(
          'The built-in browser does not support $method: it has no '
          'extension.',
        );
      default:
        throw BrowserError('The built-in browser does not support $method.');
    }
  }

  Map<String, Object?> _tab(AbyssWebViewTab tab) => {
    'tabId': tab.id,
    'id': tab.id,
    'url': tab.url,
    'title': tab.title,
    'loading': tab.loading,
    'active': service.activeTab?.id == tab.id,
  };

  void _forward(EmbeddedCdpEvent event) {
    bridge.emit(this, 'cdp', {
      'tabId': event.tabId,
      'method': event.method,
      'params': event.params,
      if (event.sessionId != null) 'sessionId': event.sessionId,
    });
  }

  void dispose() {
    unawaited(_cdpSubscription?.cancel());
    _cdpSubscription = null;
  }

  @override
  void close() => dispose();
}
