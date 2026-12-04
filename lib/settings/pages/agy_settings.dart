import 'dart:async';

import 'package:bao_remote/acp.dart' as acp;
import 'package:flutter/material.dart';

import '../../chat/panels/limit_reset_panel.dart' show resetTime;
import '../../chat/widgets/hover_builder.dart';
import '../../ide/ide_button.dart';
import '../../ide/ide_dialog.dart';
import '../../ide/ide_hover.dart';
import '../../kernel/antigravity/abyss_acp_preview_settings.dart';
import '../../kernel/antigravity/abyss_agy_preview_runtime.dart';
import '../../kernel/antigravity/agy_runtime.dart';
import '../../l10n/l10n.dart';
import '../../models/codex/codex_quota_format.dart';
import '../../models/model_provider.dart' show ModelKind;
import '../../models/upstream.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import 'settings_widgets.dart';

/// Installs the CLI a settings group shows, telling [onProgress] how far it
/// got (0 to 1).
typedef AgyInstaller = Future<void> Function({
  void Function(double progress)? onProgress,
});

/// The strings Abyss's standalone ACP preview needs, which the shared
/// generated strings do not have: the copy is deliberately explicit about
/// what the preview is not (a sandbox, an approval, a team).
String _previewText(BuildContext context, String zh, String en) =>
    Localizations.localeOf(context).languageCode == 'zh' ? zh : en;

/// The official preview's signed-in catalog as upstream models, with their
/// thinking levels as efforts. The group merges these when it lists the
/// account; the app may merge the same on startup to prime the provider.
List<RemoteModel> abyssPreviewModels(List<acp.AgyModel> models) => [
  for (final model in models)
    RemoteModel(
      model.id,
      label: model.label,
      efforts: model.efforts.isEmpty ? null : model.efforts,
      images: true,
      kind: ModelKind.chat,
    ),
];

/// An Antigravity CLI upstream's own settings: the CLI installed and kept
/// up to date by the app, the Google account it is signed in with, and its
/// model quota (fetched on demand via `agy --print /usage --output-format json`).
/// Its models are listed once signed in ([onModels]).
///
/// [preview] is Abyss's standalone official preview: its own runtime, its
/// own folder and model catalog. It is never BaoCode's or the terminal's
/// agy.
class AgySettingsGroup extends StatefulWidget {
  const AgySettingsGroup({
    super.key,
    required this.onModels,
    this.runtime,
    this.preview = false,
    this.install,
  });

  /// The models the account has, listed after signing in, installing, or
  /// on opening.
  final void Function(List<RemoteModel> models) onModels;

  /// This machine's when null.
  final acp.AgyRuntime? runtime;

  /// Whether this is Abyss's standalone preview: separate install, separate
  /// sign-in, and catalog models marked text-only.
  final bool preview;

  /// Installs the CLI where the host does it; the runtime's own when null.
  final AgyInstaller? install;

  @override
  State<AgySettingsGroup> createState() => _AgySettingsGroupState();
}

class _AgySettingsGroupState extends State<AgySettingsGroup> {
  /// The preview's is always injected: it must never fall back to the
  /// legacy local runtime.
  acp.AgyRuntime get _runtime =>
      widget.runtime ??
      (widget.preview
          ? throw StateError('The standalone preview needs its own runtime')
          : AgyRuntime.local);

  String? _version;
  String? _latest;
  bool _read = false;
  double? _installing;

  /// Whether signed in, as listing the models said; null when not known.
  bool? _signedIn;
  String? _account;
  int _models = 0;
  bool _busy = false;
  bool _refreshing = false;
  String? _error;

  AgyQuota? _quota;
  bool _refreshingQuota = false;
  String? _quotaError;
  StreamSubscription<AgyQuota?>? _quotaSub;

  /// Completed to give up signing in, while signing in.
  Completer<void>? _cancelSignIn;

  @override
  void initState() {
    super.initState();
    final cached = _runtime.cachedModels;
    if (cached != null && cached.isNotEmpty) {
      _signedIn = true;
      _account = _runtime.signedInAccount;
      _models = cached.length;
    }
    _quota = _runtime.cachedQuota;
    if (widget.runtime == null ||
        identical(widget.runtime, AbyssAgyPreviewRuntime.instance)) {
      _quotaSub = agyLocalQuotaUpdates.listen((quota) {
        if (!mounted) return;
        setState(() {
          _quota = quota;
          if (quota != null) _quotaError = null;
        });
      });
    }
    unawaited(_load());
  }

  List<RemoteModel> _toRemoteModels(List<AgyModel> models) =>
      widget.preview
          ? abyssPreviewModels(models)
          : [
              for (final model in models)
                RemoteModel(
                  model.id,
                  label: model.label,
                  efforts: model.efforts.isEmpty ? null : model.efforts,
                  images: true,
                ),
            ];

  Future<void> _load() async {
    try {
      final version = await _runtime.version();
      if (!mounted) return;
      if (version != null && _runtime is AgyCredentialSync) {
        try {
          await (_runtime as AgyCredentialSync).syncCredentials();
        } on Object {
          // Best-effort sync before reading cached account/models.
        }
        if (!mounted) return;
      }
      final cached = _runtime.cachedModels;
      final hasCache = cached != null && cached.isNotEmpty;
      final cachedQuota = _runtime.cachedQuota;
      setState(() {
        _version = version;
        _read = true;
        if (version != null && hasCache) {
          _signedIn = true;
          _account = _runtime.signedInAccount;
          _models = cached.length;
        } else if (version != null) {
          _account = _runtime.signedInAccount;
        }
        if (version != null && cachedQuota != null) {
          _quota = cachedQuota;
        } else if (version != null) {
          _quota = null;
        }
      });
      unawaited(_checkLatest());
      if (version != null) {
        if (hasCache) {
          widget.onModels(_toRemoteModels(cached));
        } else {
          await _list();
        }
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _read = true;
        _error = '$error';
      });
    }
  }

  Future<void> _checkLatest() async {
    try {
      final latest = await _runtime.latestVersion();
      if (mounted) setState(() => _latest = latest);
    } on AgyUnavailable {
      // Offline: the version installed is all that is said.
    }
  }

  Future<void> _list({bool refresh = false}) async {
    if (mounted) {
      setState(() {
        _refreshing = true;
        if (refresh) _error = null;
      });
    }
    try {
      final models = await _runtime.models(refresh: refresh);
      if (!mounted) return;
      setState(() {
        _signedIn = true;
        _account = _runtime.signedInAccount;
        _models = models.length;
        _quota = _runtime.cachedQuota ?? _quota;
        _error = null;
      });
      widget.onModels(_toRemoteModels(models));
    } on AgyUnavailable catch (error) {
      if (!mounted) return;
      setState(() {
        _signedIn = error.signIn ? false : _signedIn;
        if (error.signIn) {
          _account = null;
          _models = 0;
          _quota = null;
          _quotaError = null;
        }
        _error = error.signIn ? null : '$error';
      });
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _refreshQuota() async {
    if (mounted) {
      setState(() {
        _refreshingQuota = true;
        _quotaError = null;
      });
    }
    try {
      final quota = await _runtime.quota(refresh: true);
      if (!mounted) return;
      setState(() {
        _quota = quota;
        _account = _runtime.signedInAccount ?? _account;
        _quotaError = null;
      });
    } on AgyUnavailable catch (error) {
      if (!mounted) return;
      setState(() {
        if (error.signIn) {
          _signedIn = false;
          _account = null;
          _models = 0;
          _quota = null;
          _quotaError = null;
        } else {
          _quotaError = '$error';
        }
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _quotaError = '$error');
    } finally {
      if (mounted) setState(() => _refreshingQuota = false);
    }
  }

  Future<void> _install() async {
    final install = widget.install ?? _runtime.install;
    setState(() {
      _installing = 0;
      _error = null;
    });
    try {
      await install(
        onProgress: (progress) {
          if (mounted) setState(() => _installing = progress);
        },
      );
      final version = await _runtime.version();
      if (!mounted) return;
      setState(() => _version = version);
      await _list(refresh: true);
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _installing = null);
    }
  }

  Future<void> _sign(bool inside) async {
    final cancel = inside ? Completer<void>() : null;
    setState(() {
      _busy = true;
      _error = null;
      _cancelSignIn = cancel;
    });
    try {
      if (cancel != null) {
        await _runtime.signIn(cancel: cancel.future);
        await _list(refresh: true);
      } else {
        await _runtime.signOut();
        if (mounted) {
          setState(() {
            _signedIn = false;
            _account = null;
            _models = 0;
            _quota = null;
            _quotaError = null;
          });
        }
      }
    } on Object catch (error) {
      // Given up: nothing went wrong.
      if (mounted && !(cancel?.isCompleted ?? false)) {
        setState(() => _error = '$error');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _cancelSignIn = null;
        });
      }
    }
  }

  @override
  void dispose() {
    unawaited(_quotaSub?.cancel());
    if (_cancelSignIn case final cancel? when !cancel.isCompleted) {
      cancel.complete();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final version = _version;
    final latest = _latest;
    final installing = _installing;
    final outdated = version != null && latest != null && latest != version;
    final error = _error;
    return SettingsGroup(
      title: widget.preview
          ? _previewText(context, 'ACP 独立预览', 'ACP standalone preview')
          : l10n.agyCli,
      description: widget.preview
          ? _previewText(
              context,
              'Google 官方的 Antigravity CLI，安装在预览自己的目录，只用官方浏览器登录。支持文字和图片。',
              "Google's own Antigravity CLI, installed in the preview's own "
                  'folder and signed in only through Google\'s browser. '
                  'Supports text and images.',
            )
          : l10n.agyCliDescription,
      children: [
        SettingsRow(
          label: widget.preview
              ? _previewText(context, '官方运行时', 'Official runtime')
              : l10n.agyCli,
          below: [
            Text(
              [
                if (installing != null)
                  l10n.agyInstalling((installing * 100).round())
                else if (version != null)
                  l10n.agyVersion(version)
                else if (_read)
                  l10n.agyNotInstalled,
                if (outdated && installing == null)
                  l10n.agyUpdateAvailable(latest),
                if (widget.preview && _read && version == null)
                  _previewText(
                    context,
                    '待安装：由 Abyss 安装固定的官方版本。',
                    'Waiting for installation: Abyss installs the pinned '
                        'official build.',
                  ),
              ].join(' · '),
              style: SettingsText.description,
            ),
          ],
          trailing: version == null || outdated
              ? IdeButton(
                  label: version == null ? l10n.agyInstall : l10n.agyUpdate,
                  icon: Codicons.cloudDownload,
                  secondary: version != null,
                  spinning: installing != null,
                  onPressed: installing != null || !_read
                      ? null
                      : () => unawaited(_install()),
                )
              : const SizedBox.shrink(),
        ),
        if (version != null) ...[
          SettingsRow(
            label: l10n.agyAccount,
            description: widget.preview
                ? _previewText(
                    context,
                    '登录会打开官方浏览器，凭据只保存在预览自己的目录，不影响终端里的 agy。',
                    'Signing in opens Google\'s browser; the credential stays '
                        'in the preview\'s own folder and does not affect agy '
                        'in a terminal.',
                  )
                : l10n.agyAccountDescription,
            below: [
              if (_busy && _signedIn != true)
                Text(l10n.agySigningIn, style: SettingsText.description)
              else if (_signedIn case final signedIn?)
                Text(
                  signedIn
                      ? (_account != null && _account!.isNotEmpty
                            ? l10n.agySignedInAs(_account!, _models)
                            : l10n.agySignedIn(_models))
                      : l10n.agyNotSignedIn,
                  style: SettingsText.description.copyWith(
                    color: signedIn ? AppColors.added : null,
                  ),
                )
              else if (_refreshing)
                Text(l10n.agyCheckingAccount, style: SettingsText.description),
              if (error != null)
                SelectableText(
                  error,
                  style: SettingsText.description.copyWith(
                    color: themeColors['errorForeground'],
                  ),
                ),
            ],
            trailing: switch (_cancelSignIn) {
              // Signing in, in the browser: given up here.
              final cancel? => IdeButton(
                label: l10n.commonCancel,
                icon: Codicons.close,
                secondary: true,
                onPressed: cancel.isCompleted
                    ? null
                    : () => setState(cancel.complete),
              ),
              null => SettingsButtons(
                children: [
                  IdeButton(
                    label: l10n.commonRefresh,
                    icon: Codicons.refresh,
                    secondary: true,
                    spinning: _refreshing,
                    onPressed: _busy || _refreshing
                        ? null
                        : () => unawaited(_list(refresh: true)),
                  ),
                  IdeButton(
                    label: _signedIn == true ? l10n.agySignOut : l10n.agySignIn,
                    icon: _signedIn == true
                        ? Codicons.signOut
                        : Codicons.account,
                    secondary: _signedIn == true,
                    spinning: _busy,
                    onPressed: _busy || _refreshing
                        ? null
                        : () => unawaited(_sign(_signedIn != true)),
                  ),
                ],
              ),
            },
          ),
          if (_signedIn == true)
            _AgyQuotaRow(
              quota: _quota,
              refreshing: _refreshingQuota,
              error: _quotaError,
              onRefresh: _busy || _refreshingQuota
                  ? null
                  : () => unawaited(_refreshQuota()),
            ),
        ] else if (error != null)
          SettingsRow(
            label: '',
            below: [
              SelectableText(
                error,
                style: SettingsText.description.copyWith(
                  color: themeColors['errorForeground'],
                ),
              ),
            ],
          ),
      ],
    );
  }
}

/// Settings → Models, Abyss's standalone Antigravity ACP preview: an explicit
/// opt-in that shows the boundary first, then the preview's own install and
/// official sign-in.
///
/// It is separate from the protected Abyss-hosted team path: this widget never
/// opens a team MCP, a task ledger, a worker or a model pool, and the runtime
/// it uses is the app's own preview runtime ([AbyssAgyPreviewRuntime.instance],
/// or [runtime] under test) — never [AgyRuntime.local].
class AbyssAcpPreviewGroup extends StatefulWidget {
  const AbyssAcpPreviewGroup({
    super.key,
    required this.onModels,
    this.runtime,
    this.install,
  });

  /// The models the signed-in official account has, listed for selection.
  final void Function(List<RemoteModel> models) onModels;

  /// The standalone preview runtime from the app; null to use the app's
  /// production singleton ([AbyssAgyPreviewRuntime.instance]).
  final acp.AgyRuntime? runtime;

  /// Installs the pinned official build, when the host does it.
  final AgyInstaller? install;

  @override
  State<AbyssAcpPreviewGroup> createState() => _AbyssAcpPreviewGroupState();
}

class _AbyssAcpPreviewGroupState extends State<AbyssAcpPreviewGroup> {
  late bool _enabled = AbyssAcpPreviewSettings.enabled;
  bool _busy = false;
  String? _error;

  static const _boundaryZh =
      'Google 官方 Antigravity CLI 的独立预览：由 Abyss 安装到预览自己的目录，'
      '只用官方浏览器登录。提示词只是行为引导，不是沙箱或执行前强制拦截；'
      'Antigravity 的原生工具和派工可能不经过 Abyss 审批。支持通过预览目录 MCP '
      '接入 Abyss 常驻子代理团队与任务账本（需逐次审批）。支持文字和图片。';
  static const _boundaryEn =
      "A standalone preview of Google's own Antigravity CLI: Abyss installs "
      "it into the preview's own folder and signs in only through Google's "
      'browser. The prompt is guidance, not a sandbox or a hard pre-execution '
      "gate; Antigravity's native tools and delegation may run without Abyss "
      'approval. Supports Abyss persistent subagent teams and task ledgers '
      'via the preview-local MCP (approved per dispatch). Supports text and '
      'images.';
  static const _detailZh =
      '这是独立的官方预览。请确认：\n\n'
      '• 提示词不是安全边界：Antigravity 的原生工具和派工可能不经过 Abyss 审批。\n'
      '• 支持通过预览目录 MCP 委派 Abyss 常驻子代理团队（每次派工需经 Abyss 审批，使用子代理模型池）。\n'
      '• 同一 Windows 账户下的 agy 仍可能访问该账户可访问的资源；独立目录不是操作系统沙箱。\n'
      '• 支持文字和图片，不发送其他附件或工作区文件引用。';
  static const _detailEn =
      'This is the standalone official preview. Please confirm:\n\n'
      '• The prompt is not a security boundary: Antigravity\'s native tools '
      'and delegation may run without Abyss approval.\n'
      '• Supports delegating to Abyss persistent subagent teams via the '
      'preview-local MCP (each dispatch requires Abyss approval and uses the '
      'subagent model pool).\n'
      '• Under the same Windows account, agy may still reach whatever that '
      'account can reach; a separate folder is not an operating-system '
      'sandbox.\n'
      '• Supports text and images; other attachments and workspace file '
      'references are not sent.';

  Future<void> _enable() async {
    final choice = await showIdeDialog(
      context,
      message: _previewText(
        context,
        '启用 ACP 独立预览？',
        'Enable the ACP standalone preview?',
      ),
      detail: _previewText(context, _detailZh, _detailEn),
      buttons: [_previewText(context, '启用', 'Enable')],
    );
    if (choice != 0 || !mounted) return;
    await _write(true);
  }

  Future<void> _write(bool value) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await AbyssAcpPreviewSettings.setEnabled(value);
      if (mounted) setState(() => _enabled = value);
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final runtime = widget.runtime ?? AbyssAgyPreviewRuntime.instance;
    final error = _error;
    return SettingsGroup(
      title: _previewText(context, 'ACP 独立预览', 'ACP standalone preview'),
      description: _previewText(context, _boundaryZh, _boundaryEn),
      children: [
        SettingsRow(
          label: _previewText(context, '独立预览', 'Standalone preview'),
          description: _previewText(
            context,
            '仅 Windows x64。提示词是行为引导，不是沙箱；'
                '支持通过预览目录 MCP 接入 Abyss 常驻团队。',
            'Windows x64 only. The prompt is guidance, not a sandbox; '
                'supports Abyss persistent teams via the preview-local MCP.',
          ),
          below: [
            Text(
              _enabled
                  ? _previewText(context, '已启用', 'Enabled')
                  : _previewText(context, '未启用', 'Not enabled'),
              style: SettingsText.description.copyWith(
                color: _enabled ? AppColors.added : null,
              ),
            ),
            if (error != null)
              SelectableText(
                error,
                style: SettingsText.description.copyWith(
                  color: themeColors['errorForeground'],
                ),
              ),
          ],
          trailing: IdeButton(
            label: _enabled
                ? _previewText(context, '关闭独立预览', 'Turn Off')
                : _previewText(context, '启用独立预览', 'Enable Preview'),
            icon: _enabled ? Codicons.close : Codicons.account,
            secondary: _enabled,
            spinning: _busy,
            onPressed: _busy
                ? null
                : () => unawaited(_enabled ? _write(false) : _enable()),
          ),
        ),
        if (_enabled)
          AgySettingsGroup(
            preview: true,
            runtime: runtime,
            install: widget.install,
            onModels: widget.onModels,
          ),
      ],
    );
  }
}

/// Model quota row inside [AgySettingsGroup]: shows cached/refreshed model
/// group quotas alongside a hoverable explanation of how BaoCode queries them.
class _AgyQuotaRow extends StatelessWidget {
  const _AgyQuotaRow({
    required this.quota,
    required this.refreshing,
    required this.error,
    required this.onRefresh,
  });

  final AgyQuota? quota;
  final bool refreshing;
  final String? error;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final quota = this.quota;
    final now = DateTime.now();

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(l10n.agyQuotaTitle, style: SettingsText.label),
            const _HowWeCheckUsageHint(),
          ],
        ),
        const SizedBox(height: 6),
        if (quota != null && quota.isNotEmpty) ...[
          for (final (i, group) in quota.groups.indexed) ...[
            if (i > 0) const SizedBox(height: 8),
            _AgyQuotaGroupBlock(group: group, now: now),
          ],
          const SizedBox(height: 6),
          Text(
            l10n.modelsQuotaLastUpdated(
              resetTime(quota.fetchedAt.toLocal(), l10n, now: now),
            ),
            style: SettingsText.description.copyWith(
              fontSize: 11.5,
              color: SettingsColors.textTertiary,
            ),
          ),
        ] else if (refreshing)
          Text(l10n.agyQuotaChecking, style: SettingsText.description)
        else if (error == null)
          Text(l10n.agyQuotaNotChecked, style: SettingsText.description),
        if (error case final err?) ...[
          if (quota != null && quota.isNotEmpty) const SizedBox(height: 4),
          SelectableText(
            err,
            maxLines: 3,
            style: SettingsText.description.copyWith(
              color: themeColors['errorForeground'],
            ),
          ),
        ],
      ],
    );

    final trailing = IdeButton(
      label: l10n.commonRefresh,
      icon: Codicons.refresh,
      secondary: true,
      spinning: refreshing,
      onPressed: onRefresh,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: LayoutBuilder(
        builder: (context, constraints) =>
            constraints.maxWidth < SettingsRow.stackBelow
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  body,
                  const SizedBox(height: 12),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: trailing,
                  ),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: body),
                  const SizedBox(width: 20),
                  trailing,
                ],
              ),
      ),
    );
  }
}

/// Hoverable trigger ("我们怎么查询的用量？" / "How do we check usage?") using
/// [IdeHover] to explain the official CLI `/usage` mechanism.
class _HowWeCheckUsageHint extends StatelessWidget {
  const _HowWeCheckUsageHint();

  static const _command = 'agy --print /usage --output-format json';

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return IdeHover(
      compact: false,
      message: l10n.agyQuotaHowWeCheckDetail,
      content: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.agyQuotaHowWeCheck,
                style: TextStyle(
                  color: IdeHoverColors.foreground,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                l10n.agyQuotaHowWeCheckDetail,
                style: TextStyle(
                  color: IdeHoverColors.foreground.withValues(alpha: 0.85),
                  fontSize: 12,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                  color: IdeHoverColors.codeBlock,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  _command,
                  style: TextStyle(
                    color: IdeHoverColors.foreground,
                    fontFamily: AppFonts.mono,
                    fontFamilyFallback: AppFonts.monoFallbacks,
                    fontSize: 11,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      child: HoverBuilder(
        cursor: SystemMouseCursors.help,
        builder: (context, hovered) {
          final color = hovered
              ? SettingsColors.textPrimary
              : SettingsColors.textTertiary;
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: hovered ? SettingsColors.hover : Colors.transparent,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Codicons.question, size: 12.5, color: color),
                const SizedBox(width: 4),
                Text(
                  l10n.agyQuotaHowWeCheck,
                  style: TextStyle(color: color, fontSize: 11.5),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _AgyQuotaGroupBlock extends StatelessWidget {
  const _AgyQuotaGroupBlock({required this.group, required this.now});

  final AgyQuotaGroup group;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    Widget heading = Text(
      group.name,
      style: SettingsText.description.copyWith(
        color: SettingsColors.textPrimary,
        fontWeight: FontWeight.w500,
      ),
    );
    if (group.description case final detail?) {
      heading = IdeHover(message: detail, child: heading);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        heading,
        const SizedBox(height: 2),
        for (final bucket in group.buckets)
          _AgyQuotaBucketLine(bucket: bucket, now: now),
      ],
    );
  }
}

class _AgyQuotaBucketLine extends StatelessWidget {
  const _AgyQuotaBucketLine({required this.bucket, required this.now});

  final AgyQuotaBucket bucket;
  final DateTime now;

  static String _windowLabel(AppLocalizations l10n, AgyQuotaBucket bucket) =>
      switch (bucket.window.toLowerCase().trim()) {
        '5h' || 'five_hour' => l10n.modelsQuotaHours(5),
        'weekly' || '7d' => l10n.modelsQuotaWeek,
        'daily' || '24h' || '1d' => l10n.modelsQuotaDays(1),
        final other when other.isNotEmpty => other,
        _ => bucket.name,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final reset = bucket.resetTime;
    final over = reset != null && !reset.isAfter(now);
    final used = over ? 0.0 : (bucket.usedFraction * 100).clamp(0.0, 100.0);
    final color = used >= 90
        ? themeColors['errorForeground']
        : used >= 70
        ? AppColors.caution
        : AppColors.added;
    final detail = [
      l10n.modelsQuotaUsed(used.round()),
      if (reset != null && !over) quotaResets(l10n, reset, now),
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          SizedBox(
            width: 56,
            child: Text(
              _windowLabel(l10n, bucket),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SettingsText.description,
            ),
          ),
          Container(
            width: 108,
            height: 4,
            alignment: AlignmentDirectional.centerStart,
            decoration: BoxDecoration(
              color: AppColors.textFaint.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
            child: FractionallySizedBox(
              widthFactor: used / 100,
              child: Container(
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              detail,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SettingsText.description,
            ),
          ),
        ],
      ),
    );
  }
}
