import 'dart:async';

import 'package:bao_remote/acp.dart' as acp;
import 'package:path/path.dart' as p;

import '../../platform/app_edition.dart';
import '../../remote/remote_location.dart';
import '../claude_code/claude_code_transport.dart';
import 'abyss_acp_preview_settings.dart';
import 'abyss_agy_ownership.dart';
import 'abyss_agy_preview_runtime.dart';
import 'agy_transport_io.dart';

/// The desktop-only ACP route, independent of the Abyss team host.
final class AbyssAcpPreviewHost {
  AbyssAcpPreviewHost(this._runtime, {required this.isEnabled});

  static final instance = AbyssAcpPreviewHost(
    () => AbyssAgyPreviewRuntime.instance,
    isEnabled: () => AbyssAcpPreviewSettings.enabled,
  );

  final AbyssAgyPreviewRuntime Function() _runtime;
  final bool Function() isEnabled;
  bool _leased = false;
  bool _drainFailed = false;
  Future<void> _pendingDrain = Future.value();

  bool get enabled => isEnabled();
  bool offers(String model) => enabled && _runtime().hasModel(model);

  /// A saved preview session can revalidate its exact model on a cold start.
  /// Listing does not start OAuth or create a conversation.
  Future<void> refreshSavedModel(String model) async {
    if (!enabled || offers(model)) return;
    await _pendingDrain;
    if (_leased || _drainFailed) {
      throw const ClaudeUnavailable(
        'Close the active ACP preview before reopening another',
      );
    }
    await _runtime().models();
  }

  Future<ClaudeCodeTransport> start(ClaudeLaunch launch) async {
    final model = launch.model;
    if (!AppEdition.isAbyss ||
        !enabled ||
        !launch.agy ||
        !launch.persist ||
        RemoteLocation.isRemote(launch.cwd) ||
        launch.approvesAll ||
        launch.ownPrompt ||
        launch.userServers ||
        launch.sdkServers.isNotEmpty ||
        launch.directories.isNotEmpty ||
        model == null ||
        model.isEmpty) {
      throw const ClaudeUnavailable('Standalone ACP preview is unavailable');
    }
    await _pendingDrain;
    if (_leased || _drainFailed) {
      throw const ClaudeUnavailable('The previous ACP preview has not stopped');
    }
    _leased = true;
    final runtime = _runtime();
    try {
      final version = await runtime.version();
      if (version == null || !offers(model)) {
        throw const ClaudeUnavailable(
          'Sign in and select an available Antigravity model',
        );
      }
      final core = await AgyTransport.start(
        launch,
        runtime: runtime,
        standalonePreview: true,
        primarySessionPolicy: acp.AgyPrimarySessionPolicy(
          host: 'abyss-standalone-preview',
          project: launch.cwd,
          runtime: version,
          policyVersion: 'abyss-standalone-preview-v1',
          workspaceDir: runtime.workspace,
        ),
        ownership: AbyssAgyOwnership(
          p.join(runtime.profile.root, '..', 'preview-primary.json'),
        ),
      );
      return _PreviewTransport(core, () => _drain(runtime));
    } on Object {
      await _drain(runtime);
      rethrow;
    }
  }

  Future<void> _drain(AbyssAgyPreviewRuntime runtime) {
    final stopping = runtime.stopAll().then<void>(
      (_) {
        _leased = false;
      },
      onError: (Object _, StackTrace _) {
        _drainFailed = true;
      },
    );
    return _pendingDrain = stopping;
  }
}

final class _PreviewTransport implements ClaudeCodeTransport {
  _PreviewTransport(this._core, this._drain) {
    _core.exited
        .then<void>(
          (_) => close(),
          onError: (Object _, StackTrace _) {
            close();
          },
        )
        .ignore();
  }

  final ClaudeCodeTransport _core;
  final Future<void> Function() _drain;
  final _exited = Completer<void>();
  bool _closed = false;

  @override
  Stream<Map<String, Object?>> get messages => _core.messages;

  @override
  void write(Map<String, Object?> message) => _core.write(message);

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _core.close();
    } finally {
      _exited.complete(_drain());
    }
  }

  @override
  Future<void> get exited => _exited.future;
}
