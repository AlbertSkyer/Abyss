import 'dart:async';

import 'package:bao_remote/acp.dart' as acp;
import 'package:flutter/material.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_dialog.dart';
import '../../kernel/antigravity/abyss_acp_preview_settings.dart';
import '../../kernel/antigravity/abyss_agy_preview_runtime.dart';
import '../../kernel/antigravity/agy_runtime.dart';
import '../../l10n/l10n.dart';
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

/// The official preview's signed-in catalog as upstream models: text-only,
/// its thinking levels as efforts. The group merges these when it lists the
/// account; the app may merge the same on startup to prime the provider.
List<RemoteModel> abyssPreviewModels(List<acp.AgyModel> models) => [
  for (final model in models)
    RemoteModel(
      model.id,
      label: model.label,
      efforts: model.efforts.isEmpty ? null : model.efforts,
      // Text-only: the models never take images, whatever their name says.
      images: false,
      kind: ModelKind.chat,
    ),
];

/// An Antigravity CLI upstream's own settings: the CLI installed and kept
/// up to date by the app, and the Google account it is signed in with.
/// Its models are listed once signed in ([onModels]).
///
/// [preview] is Abyss's standalone official preview: its own runtime, its
/// own folder, and text-only models. It is never BaoCode's or the terminal's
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
  int _models = 0;
  bool _busy = false;
  String? _error;

  /// Completed to give up signing in, while signing in.
  Completer<void>? _cancelSignIn;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final version = await _runtime.version();
      if (!mounted) return;
      setState(() {
        _version = version;
        _read = true;
      });
      unawaited(_checkLatest());
      if (version != null) await _list();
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

  Future<void> _list() async {
    try {
      final models = await _runtime.models();
      if (!mounted) return;
      setState(() {
        _signedIn = true;
        _models = models.length;
        _error = null;
      });
      widget.onModels(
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
              ],
      );
    } on AgyUnavailable catch (error) {
      if (!mounted) return;
      setState(() {
        _signedIn = error.signIn ? false : _signedIn;
        _error = error.signIn ? null : '$error';
      });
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
      await _list();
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
        await _list();
      } else {
        await _runtime.signOut();
        if (mounted) setState(() => _signedIn = false);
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
              "Google 官方的 Antigravity CLI，安装在预览自己的目录，只用官方浏览器登录。只提供文本对话。",
              "Google's own Antigravity CLI, installed in the preview's own "
                  'folder and signed in only through Google\'s browser. '
                  'Text conversations only.',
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
        if (version != null)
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
                  signedIn ? l10n.agySignedIn(_models) : l10n.agyNotSignedIn,
                  style: SettingsText.description.copyWith(
                    color: signedIn ? AppColors.added : null,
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
              null => IdeButton(
                label: _signedIn == true ? l10n.agySignOut : l10n.agySignIn,
                icon: _signedIn == true ? Codicons.signOut : Codicons.account,
                secondary: _signedIn == true,
                spinning: _busy,
                onPressed: _busy
                    ? null
                    : () => unawaited(_sign(_signedIn != true)),
              ),
            },
          )
        else if (error != null)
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
        if (widget.preview && _signedIn == true)
          SettingsRow(
            label: _previewText(context, '仅文本', 'Text only'),
            description: _previewText(
              context,
              '这些模型只用于文本对话：不发送附件、图片或工作区文件引用。',
              'These models are for text conversations only: no attachments, '
                  'images or workspace file references are sent.',
            ),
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
      '只用官方浏览器登录。提示词只是行为引导，不是沙箱、执行前拦截或审批；'
      'Antigravity 的原生工具和派工可能不经过 Abyss 批准，也不使用 Abyss 团队、'
      '任务账本、成员凭据或模型池。仅支持文本对话。';
  static const _boundaryEn =
      "A standalone preview of Google's own Antigravity CLI: Abyss installs "
      "it into the preview's own folder and signs in only through Google's "
      'browser. The prompt is guidance, not a sandbox, a pre-execution gate '
      'or an approval; Antigravity\'s native tools and delegation may run '
      'without Abyss approval, and never use Abyss teams, task ledgers, '
      'member credentials or the model pool. Text conversations only.';
  static const _detailZh =
      '这是独立的官方预览。请确认：\n\n'
      '• 提示词不是安全边界：Antigravity 的原生工具和派工可能不经过 Abyss 审批。\n'
      '• 不使用 Abyss 团队、任务账本、成员凭据、API 密钥或模型池。\n'
      '• 同一 Windows 账户下的 agy 仍可能访问该账户可访问的资源；独立目录不是操作系统沙箱。\n'
      '• 仅支持文本对话，不发送附件、图片或工作区文件引用。';
  static const _detailEn =
      'This is the standalone official preview. Please confirm:\n\n'
      '• The prompt is not a security boundary: Antigravity\'s native tools '
      'and delegation may run without Abyss approval.\n'
      '• It never uses Abyss teams, task ledgers, member credentials, API '
      'keys or the model pool.\n'
      '• Under the same Windows account, agy may still reach whatever that '
      'account can reach; a separate folder is not an operating-system '
      'sandbox.\n'
      '• Text conversations only: no attachments, images or workspace file '
      'references are sent.';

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
            '仅 Windows x64。提示词是行为引导，不是沙箱或执行前审批；'
                '不使用 Abyss 团队。',
            'Windows x64 only. The prompt is guidance, not a sandbox or a '
                'pre-execution approval; no Abyss teams are used.',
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
