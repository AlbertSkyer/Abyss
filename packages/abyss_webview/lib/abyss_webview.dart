import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A browser tab owned by the embedded Abyss browser.
@immutable
class AbyssWebViewTab {
  const AbyssWebViewTab({
    required this.id,
    this.textureId = -1,
    required this.url,
    this.title = '',
    this.loading = false,
    this.canGoBack = false,
    this.canGoForward = false,
  });

  final int id;

  /// Kept for compatibility with the earlier texture rendering; -1 now that
  /// the page is a native child of the Flutter window's view.
  final int textureId;
  final String url;
  final String title;
  final bool loading;
  final bool canGoBack;
  final bool canGoForward;

  AbyssWebViewTab copyWith({
    String? url,
    String? title,
    bool? loading,
    bool? canGoBack,
    bool? canGoForward,
  }) => AbyssWebViewTab(
    id: id,
    textureId: textureId,
    url: url ?? this.url,
    title: title ?? this.title,
    loading: loading ?? this.loading,
    canGoBack: canGoBack ?? this.canGoBack,
    canGoForward: canGoForward ?? this.canGoForward,
  );
}

/// Result of probing the native WebView2 runtime.
@immutable
class AbyssWebViewInitialization {
  const AbyssWebViewInitialization({
    required this.supported,
    this.runtimeVersion,
    this.error,
  });

  final bool supported;
  final String? runtimeVersion;
  final String? error;
}

/// Low-level platform bridge. On non-Windows platforms it is a safe stub.
class AbyssWebViewPlatform {
  AbyssWebViewPlatform({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('dev.abyss.webview');

  final MethodChannel _channel;

  bool get supported => !kIsWeb && Platform.isWindows;

  Future<AbyssWebViewInitialization> initialize({
    required String userDataDir,
  }) async {
    if (!supported) return const AbyssWebViewInitialization(supported: false);
    try {
      final value = await _channel.invokeMethod<Object?>('initialize', {
        'userDataDir': userDataDir,
      });
      final map = (value as Map?)?.cast<String, Object?>() ?? const {};
      return AbyssWebViewInitialization(
        supported: map['ok'] == true,
        runtimeVersion: map['runtimeVersion'] as String?,
        error: map['error'] as String?,
      );
    } on PlatformException catch (error) {
      return AbyssWebViewInitialization(supported: false, error: error.message);
    } on MissingPluginException {
      return const AbyssWebViewInitialization(supported: false);
    }
  }

  Future<AbyssWebViewTab> createTab({
    String url = 'about:blank',
    int width = 1280,
    int height = 800,
    double scale = 1,
  }) async {
    final map = (await _channel.invokeMethod<Object?>('createTab', {
      'url': url,
      'width': width,
      'height': height,
      'scale': scale,
    }) as Map).cast<String, Object?>();
    return AbyssWebViewTab(
      id: (map['tabId'] as num).toInt(),
      textureId: (map['textureId'] as num).toInt(),
      url: map['url'] as String? ?? url,
      title: map['title'] as String? ?? '',
    );
  }

  Future<void> closeTab(int tabId) =>
      _channel.invokeMethod('closeTab', {'tabId': tabId});
  Future<void> navigate(int tabId, String url) =>
      _channel.invokeMethod('navigate', {'tabId': tabId, 'url': url});
  Future<void> goBack(int tabId) =>
      _channel.invokeMethod('goBack', {'tabId': tabId});
  Future<void> goForward(int tabId) =>
      _channel.invokeMethod('goForward', {'tabId': tabId});
  Future<void> reload(int tabId) =>
      _channel.invokeMethod('reload', {'tabId': tabId});
  Future<void> stop(int tabId) =>
      _channel.invokeMethod('stop', {'tabId': tabId});
  Future<void> setViewportBounds(
    int tabId, {
    required int viewId,
    required int x,
    required int y,
    required int width,
    required int height,
    required double scale,
    required bool visible,
  }) => _channel.invokeMethod('setViewportBounds', {
    'tabId': tabId,
    'viewId': viewId,
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'scale': scale,
    'visible': visible,
  });

  Future<Object?> callCdp(
    int tabId,
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    final result = await _channel.invokeMethod<Object?>('callCdp', {
      'tabId': tabId,
      'method': method,
      'paramsJson': jsonEncode(params),
    });
    if (result is String && result.isNotEmpty) return jsonDecode(result);
    return result;
  }

  Future<void> subscribeCdpEvent(int tabId, String eventName) =>
      _channel.invokeMethod('subscribeCdpEvent', {
        'tabId': tabId,
        'eventName': eventName,
      });
  Future<void> unsubscribeCdpEvent(int tabId, String eventName) =>
      _channel.invokeMethod('unsubscribeCdpEvent', {
        'tabId': tabId,
        'eventName': eventName,
      });

  void setMethodCallHandler(
    Future<Object?> Function(MethodCall call)? handler,
  ) => _channel.setMethodCallHandler(handler);
}

/// Process-local manager for tabs and native state events.
class AbyssWebViewController extends ChangeNotifier {
  AbyssWebViewController({AbyssWebViewPlatform? platform})
    : platform = platform ?? AbyssWebViewPlatform() {
    this.platform.setMethodCallHandler(_handleNativeCall);
  }

  final AbyssWebViewPlatform platform;
  final Map<int, AbyssWebViewTab> _tabs = {};
  final StreamController<Map<String, Object?>> _cdpEvents =
      StreamController.broadcast();
  final _newWindows =
      StreamController<({int sourceTabId, String url})>.broadcast();
  bool _disposed = false;
  Future<AbyssWebViewInitialization>? _starting;
  bool _initialized = false;
  AbyssWebViewInitialization? _initialization;

  bool get initialized => _initialized;
  AbyssWebViewInitialization? get initialization => _initialization;
  List<AbyssWebViewTab> get tabs => List.unmodifiable(_tabs.values);
  Stream<Map<String, Object?>> get cdpEvents => _cdpEvents.stream;
  Stream<({int sourceTabId, String url})> get newWindowRequests =>
      _newWindows.stream;

  Future<AbyssWebViewInitialization> initialize(String userDataDir) =>
      _starting ??= _initialize(userDataDir);

  Future<AbyssWebViewInitialization> _initialize(String userDataDir) async {
    final result = await platform.initialize(userDataDir: userDataDir);
    _initialization = result;
    _initialized = true;
    if (!_disposed) notifyListeners();
    return result;
  }

  Future<AbyssWebViewTab> createTab({
    String url = 'about:blank',
    int width = 1280,
    int height = 800,
    double scale = 1,
  }) async {
    final tab = await platform.createTab(
      url: url,
      width: width,
      height: height,
      scale: scale,
    );
    if (_disposed) {
      await _closeQuietly(tab.id);
      throw StateError('The WebView controller has been disposed.');
    }
    _tabs[tab.id] = tab;
    notifyListeners();
    return tab;
  }

  Future<void> closeTab(int id) async {
    await platform.closeTab(id);
    if (_tabs.remove(id) != null && !_disposed) notifyListeners();
  }

  Future<void> _closeQuietly(int id) async {
    try {
      await platform.closeTab(id);
    } on PlatformException {
      // The native tab may already have closed.
    } on MissingPluginException {
      // The engine may already have shut down.
    }
  }

  Future<void> navigate(int id, String url) => platform.navigate(id, url);
  Future<void> goBack(int id) => platform.goBack(id);
  Future<void> goForward(int id) => platform.goForward(id);
  Future<void> reload(int id) => platform.reload(id);
  Future<void> stop(int id) => platform.stop(id);
  Future<Object?> callCdp(
    int id,
    String method, [
    Map<String, Object?> params = const {},
  ]) => platform.callCdp(id, method, params);

  Future<Object?> _handleNativeCall(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    final id = (args['tabId'] as num?)?.toInt();
    if (_disposed) return null;
    if (call.method == 'onCdpEvent') {
      _cdpEvents.add(args);
    } else if (call.method == 'onNewWindowRequested' &&
        args['sourceTabId'] is int &&
        args['url'] is String) {
      _newWindows.add((
        sourceTabId: args['sourceTabId']! as int,
        url: args['url']! as String,
      ));
    } else if (call.method == 'onTabStateChanged' && id != null) {
      final old = _tabs[id];
      if (old != null) {
        _tabs[id] = old.copyWith(
          url: args['url'] as String?,
          title: args['title'] as String?,
          loading: args['loading'] as bool?,
          canGoBack: args['canGoBack'] as bool?,
          canGoForward: args['canGoForward'] as bool?,
        );
        notifyListeners();
      }
    }
    return null;
  }

  @override
  void dispose() {
    _disposed = true;
    platform.setMethodCallHandler(null);
    for (final id in _tabs.keys) {
      unawaited(_closeQuietly(id));
    }
    _tabs.clear();
    unawaited(_cdpEvents.close());
    unawaited(_newWindows.close());
    super.dispose();
  }
}
