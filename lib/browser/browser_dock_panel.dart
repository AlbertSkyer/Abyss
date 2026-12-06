import 'dart:async';

import 'package:abyss_webview/abyss_webview.dart' show AbyssWebViewTab;
import 'package:flutter/material.dart';

import '../ide/ide_button.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_input.dart';
import '../ide/ide_spinning.dart';
import '../l10n/l10n.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../workspace/editor_launcher.dart' show openExternal;
import 'embedded_browser.dart';

/// Microsoft's WebView2 Runtime, for the message shown when it is missing.
const _webView2DownloadUrl =
    'https://developer.microsoft.com/microsoft-edge/webview2/';

/// Hosts the native WebView2 viewport and draws its tabs and address bar.
class BrowserDockPanel extends StatefulWidget {
  const BrowserDockPanel({super.key, required this.service});

  final EmbeddedBrowserService service;

  @override
  State<BrowserDockPanel> createState() => _BrowserDockPanelState();
}

class _BrowserDockPanelState extends State<BrowserDockPanel> {
  final TextEditingController _address = TextEditingController();
  final FocusNode _addressFocus = FocusNode(debugLabel: 'BrowserDockAddress');

  /// The tab whose native child window the plugin has been told to show.
  int? _shownTabId;

  /// The tab the address field last showed; a switch replaces its text even
  /// while it has focus, a navigation in the same tab does not.
  int? _addressTabId;

  final _viewportKey = GlobalKey();
  bool _dockVisible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dockVisible = TickerMode.valuesOf(context).enabled;
    if ((_dockVisible, _shownTabId) case (false, final id?)) {
      widget.service.hideViewport(id, owner: this);
    }
  }

  @override
  void initState() {
    super.initState();
    final active = widget.service.activeTab;
    _shownTabId = active?.id;
    _addressTabId = active?.id;
    _address.text = active?.url ?? '';
    widget.service.addListener(_serviceChanged);
    _addressFocus.addListener(_addressFocusChanged);
    WidgetsBinding.instance.addPostFrameCallback(_syncViewport);
  }

  @override
  void didUpdateWidget(covariant BrowserDockPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.service, widget.service)) {
      if (_shownTabId case final id?) {
        oldWidget.service.hideViewport(id, owner: this);
      }
      oldWidget.service.removeListener(_serviceChanged);
      widget.service.addListener(_serviceChanged);
      final active = widget.service.activeTab;
      _shownTabId = active?.id;
      _addressTabId = active?.id;
      _setAddress(active?.url ?? '');
    }
  }

  @override
  void dispose() {
    widget.service.removeListener(_serviceChanged);
    _addressFocus.removeListener(_addressFocusChanged);
    final shown = _shownTabId;
    if (shown != null && widget.service.tabs.any((tab) => tab.id == shown)) {
      // Synchronous, and the panel is gone: nothing to await.
      widget.service.hideViewport(shown, owner: this);
    }
    _address.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  void _serviceChanged() {
    final service = widget.service;
    final active = service.activeTab;
    final old = _shownTabId;
    final next = active?.id;
    if (old != null &&
        old != next &&
        service.tabs.any((tab) => tab.id == old)) {
      service.hideViewport(old, owner: this);
    }
    _shownTabId = next;

    final switched = next != _addressTabId;
    _addressTabId = next;
    if (next == null) {
      if (!_addressFocus.hasFocus) _setAddress('');
    } else if (switched || !_addressFocus.hasFocus) {
      _setAddress(active!.url);
    }
  }

  void _addressFocusChanged() {
    if (_addressFocus.hasFocus) return;
    _setAddress(widget.service.activeTab?.url ?? '');
  }

  void _setAddress(String url) {
    if (_address.text == url) return;
    _address.value = TextEditingValue(
      text: url,
      selection: TextSelection.collapsed(offset: url.length),
    );
  }

  void _selectTab(int id) {
    widget.service.selectTab(id);
    final active = widget.service.activeTab;
    if (active != null) _setAddress(active.url);
  }

  Future<void> _newTab() async {
    final service = widget.service;
    try {
      final tab = await service.createTab();
      // The panel may have gone while the native side was making the tab.
      if (!mounted || !identical(service, widget.service)) return;
      service.selectTab(tab.id);
      final active = service.activeTab;
      if (active != null) _setAddress(active.url);
    } catch (_) {
      // The service reports a failed runtime itself; leave the panel as it was.
    }
  }

  Future<void> _navigateFromAddress() async {
    final tab = widget.service.activeTab;
    if (tab == null) return;
    final input = _address.text.trim();
    if (input.isEmpty) return;
    final url = _withScheme(input);
    _setAddress(url);
    try {
      await widget.service.navigate(tab.id, url);
    } on Object {
      // The service takes web pages only and says so itself; the address
      // keeps what was typed for a correction.
      _setAddress(tab.url);
    }
  }

  /// What the address field's text goes to: as typed when it names a web
  /// page, else HTTPS as the design asks (a bare host, or `example.com/a`).
  static String _withScheme(String input) {
    if (input.toLowerCase() == 'about:blank') return input;
    if (RegExp(r'^https?://', caseSensitive: false).hasMatch(input)) {
      return input;
    }
    return 'https://$input';
  }

  String _tabTitle(AppLocalizations l10n, AbyssWebViewTab tab) {
    final title = tab.title.trim();
    if (title.isNotEmpty) return title;
    final url = tab.url.trim();
    if (url.isEmpty || url == 'about:blank') return l10n.browserDockNewTab;
    final uri = Uri.tryParse(url);
    if (uri != null && uri.host.isNotEmpty) return uri.host;
    return url;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.service,
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final l10n = context.l10n;
    final service = widget.service;
    final Widget body;
    if (service.initializing) {
      body = _notice(
        key: const ValueKey('browser-initializing'),
        icon: Codicons.loading,
        spinning: true,
        title: l10n.browserDockInitializing,
      );
    } else if (service.runtimeMissing) {
      body = _notice(
        key: const ValueKey('browser-runtime-missing'),
        icon: Codicons.warning,
        title: l10n.browserDockRuntimeMissing,
        detail: l10n.browserDockRuntimeMissingDetail,
        action: IdeButton(
          key: const ValueKey('browser-download-runtime'),
          label: l10n.browserDockDownload,
          icon: Codicons.cloudDownload,
          onPressed: () => unawaited(openExternal(_webView2DownloadUrl)),
        ),
      );
    } else if (!service.available) {
      // Supported, and neither starting nor failed: the service has not been
      // asked to start yet (the Workbench does at boot).
      body = EmbeddedBrowserService.supported
          ? _notice(
              key: const ValueKey('browser-initializing'),
              icon: Codicons.loading,
              spinning: true,
              title: l10n.browserDockInitializing,
            )
          : _notice(
              key: const ValueKey('browser-unsupported'),
              icon: Codicons.browser,
              title: l10n.browserDockUnsupported,
            );
    } else {
      final active = service.activeTab;
      body = Column(
        children: [
          _buildTabStrip(l10n, service.tabs),
          if (active != null) _buildToolbar(l10n, active),
          Expanded(
            child: active == null ? _buildEmpty(l10n) : _buildViewport(),
          ),
        ],
      );
    }
    return ColoredBox(
      key: const ValueKey('browser-dock'),
      color: AppColors.background,
      child: body,
    );
  }

  Widget _notice({
    Key? key,
    required IconData icon,
    required String title,
    String? detail,
    Widget? action,
    bool spinning = false,
  }) => Center(
    key: key,
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (spinning)
              IdeSpinning(Icon(icon, size: 30, color: AppColors.textMuted))
            else
              Icon(icon, size: 30, color: AppColors.textMuted),
            const SizedBox(height: 12),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: AppColors.text,
              ),
            ),
            if (detail != null) ...[
              const SizedBox(height: 6),
              Text(
                detail,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: AppColors.textMuted,
                ),
              ),
            ],
            if (action != null) ...[const SizedBox(height: 14), action],
          ],
        ),
      ),
    ),
  );

  Widget _buildTabStrip(AppLocalizations l10n, List<AbyssWebViewTab> tabs) =>
      Container(
        height: 34,
        decoration: BoxDecoration(
          color: AppColors.surface,
          border: Border(bottom: BorderSide(color: AppColors.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [for (final tab in tabs) _buildTab(l10n, tab)],
                ),
              ),
            ),
            IdeActionButton(
              key: const ValueKey('browser-new-tab'),
              icon: Codicons.add,
              tooltip: l10n.browserDockNewTab,
              onPressed: () => unawaited(_newTab()),
            ),
            const SizedBox(width: 4),
          ],
        ),
      );

  Widget _buildTab(AppLocalizations l10n, AbyssWebViewTab tab) {
    final service = widget.service;
    final active = service.activeTab?.id == tab.id;
    return Padding(
      padding: const EdgeInsets.only(left: 4, top: 4),
      child: GestureDetector(
        key: ValueKey('browser-tab-${tab.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => _selectTab(tab.id),
        child: Container(
          height: 29,
          constraints: const BoxConstraints(minWidth: 110, maxWidth: 200),
          padding: const EdgeInsets.only(left: 10, right: 2),
          decoration: BoxDecoration(
            color: active ? AppColors.code : Colors.transparent,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(6)),
            border: Border(
              bottom: BorderSide(
                color: active ? AppColors.accent : Colors.transparent,
                width: 1.5,
              ),
            ),
          ),
          child: Row(
            children: [
              if (service.isAgentActing(tab.id))
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Tooltip(
                    message: l10n.browserDockAgentActive,
                    child: Container(
                      key: ValueKey('browser-tab-agent-${tab.id}'),
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: AppColors.accent,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ),
              if (tab.loading)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: SizedBox(
                    key: ValueKey('browser-tab-loading-${tab.id}'),
                    width: 12,
                    height: 12,
                    child: IdeSpinning(
                      Icon(
                        Codicons.loading,
                        size: 12,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                ),
              Expanded(
                child: Text(
                  _tabTitle(l10n, tab),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: active ? AppColors.text : AppColors.textMuted,
                  ),
                ),
              ),
              IdeActionButton(
                key: ValueKey('browser-tab-close-${tab.id}'),
                icon: Codicons.close,
                size: 20,
                iconSize: 12,
                tooltip: l10n.tabClose,
                onPressed: () => unawaited(service.closeTab(tab.id)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildToolbar(AppLocalizations l10n, AbyssWebViewTab tab) {
    final service = widget.service;
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.border)),
      ),
      child: Row(
        children: [
          IdeActionButton(
            key: const ValueKey('browser-back'),
            icon: Codicons.arrowLeft,
            tooltip: l10n.browserDockBack,
            onPressed: tab.canGoBack
                ? () => unawaited(service.goBack(tab.id))
                : null,
          ),
          IdeActionButton(
            key: const ValueKey('browser-forward'),
            icon: Codicons.arrowRight,
            tooltip: l10n.browserDockForward,
            onPressed: tab.canGoForward
                ? () => unawaited(service.goForward(tab.id))
                : null,
          ),
          IdeActionButton(
            key: ValueKey(tab.loading ? 'browser-stop' : 'browser-reload'),
            icon: tab.loading ? Codicons.stopCircle : Codicons.refresh,
            tooltip: tab.loading
                ? l10n.browserDockStop
                : l10n.browserDockReload,
            onPressed: () => unawaited(
              tab.loading ? service.stop(tab.id) : service.reload(tab.id),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: IdeInputBox(
              key: const ValueKey('browser-address'),
              controller: _address,
              focusNode: _addressFocus,
              placeholder: l10n.browserDockAddressHint,
              fontSize: 12,
              lineHeight: 16,
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
              semanticsLabel: l10n.browserDockAddressHint,
              onSubmitted: (_) => unawaited(_navigateFromAddress()),
            ),
          ),
          const SizedBox(width: 4),
          IdeActionButton(
            key: const ValueKey('browser-open-external'),
            icon: Codicons.linkExternal,
            tooltip: l10n.browserDockOpenExternal,
            onPressed: tab.url.isEmpty || tab.url == 'about:blank'
                ? null
                : () => unawaited(openExternal(tab.url)),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(AppLocalizations l10n) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Codicons.browser, size: 34, color: AppColors.textFaint),
          const SizedBox(height: 10),
          Text(
            l10n.browserDockEmpty,
            style: TextStyle(fontSize: 14, color: AppColors.text),
          ),
          const SizedBox(height: 4),
          Text(
            l10n.browserDockEmptyDetail,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: AppColors.textMuted),
          ),
          const SizedBox(height: 14),
          IdeButton(
            key: const ValueKey('browser-empty-new-tab'),
            label: l10n.browserDockNewTab,
            icon: Codicons.add,
            onPressed: () => unawaited(_newTab()),
          ),
        ],
      ),
    ),
  );

  Widget _buildViewport() => SizedBox.expand(
    key: _viewportKey,
    child: const SizedBox(key: ValueKey('browser-viewport')),
  );

  // An ancestor can change our position without rebuilding this widget.
  // Observe completed frames; this does not request additional frames.
  void _syncViewport(Duration _) {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback(_syncViewport);
    final id = _shownTabId;
    if (id == null || !_dockVisible) return;
    final viewportContext = _viewportKey.currentContext;
    final box = viewportContext?.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        box.size.isEmpty) {
      widget.service.hideViewport(id, owner: this);
      return;
    }
    final view = View.of(viewportContext!);
    final scale = view.devicePixelRatio;
    final origin = box.localToGlobal(Offset.zero) * scale;
    final end = box.localToGlobal(box.size.bottomRight(Offset.zero)) * scale;
    if (!origin.isFinite || !end.isFinite) return;
    final x = origin.dx.round();
    final y = origin.dy.round();
    widget.service.showNativeViewport(
      id,
      end.dx.round() - x,
      end.dy.round() - y,
      scale,
      owner: this,
      viewId: view.viewId,
      x: x,
      y: y,
    );
  }
}
