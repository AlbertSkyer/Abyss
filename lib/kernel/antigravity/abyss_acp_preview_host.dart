import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:path/path.dart' as p;

import '../../platform/app_edition.dart';
import '../../platform/data_dir.dart';
import '../../remote/remote_location.dart';
import '../../settings/abyss_workbench_settings.dart';
import '../claude_code/abyss_preview_team_worker.dart';
import '../claude_code/abyss_team_dispatch.dart';
import '../claude_code/abyss_team_worktree.dart';
import '../claude_code/agent_task_ledger.dart';
import '../claude_code/claude_code_transport.dart';
import '../claude_code/local_claude_io.dart';
import 'abyss_acp_preview_settings.dart';
import 'abyss_agy_preview_runtime.dart';
import 'abyss_team_mcp.dart';
import 'agy_transport_io.dart';

/// Host-side persistent team context wired into practical-mode ACP preview.
typedef AbyssAcpPreviewTeamContext = ({
  AgentTaskLedger ledger,
  List<String> Function() models,
  AbyssTeamApprove approve,
  void Function() tasksChanged,
  AbyssTeamExecute? execute,
});

/// The desktop-only ACP route, with optional practical-mode Abyss team MCP.
final class AbyssAcpPreviewHost {
  AbyssAcpPreviewHost(this._runtime, {required this.isEnabled});

  static final instance = AbyssAcpPreviewHost(
    () => AbyssAgyPreviewRuntime.instance,
    isEnabled: () => AbyssAcpPreviewSettings.enabled,
  );

  static const _teamServerName = 'abyss_team';

  final AbyssAgyPreviewRuntime Function() _runtime;
  final bool Function() isEnabled;
  int _activeSessions = 0;
  int _activeTeamSessions = 0;
  acp.McpEndpoint? _teamEndpoint;
  final Map<String, AbyssTeamMcp> _teamSessions = {};
  Future<void> _pendingDrain = Future.value();
  Future<void> _mcpConfigQueue = Future.value();

  bool get enabled => isEnabled();
  bool offers(String model) => enabled && _runtime().hasModel(model);

  /// A saved preview session can revalidate its exact model on a cold start.
  /// Listing does not start OAuth or create a conversation.
  Future<void> refreshSavedModel(String model) async {
    if (!enabled || offers(model)) return;
    await _pendingDrain;
    try {
      await _runtime().models();
    } on acp.AgyUnavailable catch (error) {
      throw ClaudeUnavailable(error.message, detail: error.detail);
    }
  }

  Future<ClaudeCodeTransport> start(
    ClaudeLaunch launch, {
    AbyssAcpPreviewTeamContext? team,
  }) async {
    final model = launch.model;
    if (!AppEdition.isAbyss ||
        !enabled ||
        !launch.agy ||
        RemoteLocation.isRemote(launch.cwd) ||
        model == null ||
        model.isEmpty) {
      throw const ClaudeUnavailable('Standalone ACP preview is unavailable');
    }
    if (_activeSessions == 0) {
      await _pendingDrain;
    }
    _activeSessions++;
    final runtime = _runtime();
    AbyssTeamMcp? mcp;
    String? teamSessionId;
    var joinedTeam = false;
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
        brainDir: p.join(
          runtime.profile.geminiDirectory,
          'antigravity-cli',
          'brain',
        ),
      );
      if (team != null) {
        _activeTeamSessions++;
        joinedTeam = true;
        final endpoint =
            _teamEndpoint ??= await acp.McpHttpServer.startPredeclared(
              _handleTeamMcp,
            );
        await _serializedMcpConfig(
          () => _writeTeamMcpConfig(runtime, endpoint.url),
        );
        final session = teamSessionId = core.hostSessionId;
        team.ledger.reconcileInterrupted(session);
        await team.ledger.flush();
        final workersDir = Directory(
          p.normalize(
            p.join(runtime.profile.root, '..', abyssTeamWorkersDirName),
          ),
        );
        final execute =
            team.execute ??
            (AbyssTeamWork work, Future<void> cancelled) async {
              final cli = await LocalClaude.locate();
              return AbyssPreviewTeamWorker(
                root: workersDir,
                executable: cli.executable,
                permissionMode: launch.permissionMode ?? 'acceptEdits',
                onStep: (step) {
                  team.ledger.recordStep(work.team, work.taskId, step);
                  team.tasksChanged();
                },
              ).execute(work, cancelled);
            };
        mcp = AbyssTeamMcp(
          AbyssTeamDispatch(
            session: session,
            project: launch.cwd,
            ledger: team.ledger,
            models: team.models,
            approve: team.approve,
            execute: execute,
            changed: team.tasksChanged,
            limit: AbyssWorkbenchSettings.autoDispatchConcurrency,
            // Practical mode: a standby member may continue on another
            // permitted model, and may work in its own git worktree.
            allowModelSwitch: true,
            prepareWorktree: (memberId) => prepareAbyssTeamWorktree(
              workersRoot: workersDir.path,
              project: launch.cwd,
              memberId: memberId,
            ),
          ),
        );
        _teamSessions[session] = mcp;
      }
      return _PreviewTransport(
        core,
        () => _drain(
          runtime,
          mcp: mcp,
          teamSessionId: teamSessionId,
          leaveTeam: joinedTeam,
        ),
        mcp: mcp,
      );
    } on Object {
      await _drain(
        runtime,
        mcp: mcp,
        teamSessionId: teamSessionId,
        leaveTeam: joinedTeam,
      );
      rethrow;
    }
  }

  Future<Map<String, Object?>> _handleTeamMcp(Map<String, Object?> message) async {
    final active = _resolveTeamSession(message);
    if (active == null) {
      return {
        'jsonrpc': '2.0',
        'id': message['id'],
        'error': {'code': -32000, 'message': 'Team dispatch is unavailable'},
      };
    }
    return active.handle(message);
  }

  /// Picks the session for one shared `abyss_team` endpoint call: an explicit
  /// `_meta`/`arguments.session_id` if given, else the single active turn, else
  /// the latest active team session.
  AbyssTeamMcp? _resolveTeamSession(Map<String, Object?> message) {
    final params = message['params'];
    if (params is Map) {
      final meta = params['_meta'];
      final metaId = meta is Map ? meta['session_id'] : null;
      if (metaId is String && _teamSessions[metaId] != null) {
        return _teamSessions[metaId];
      }
      final args = params['arguments'];
      final argId = args is Map ? args['session_id'] : null;
      if (argId is String && _teamSessions[argId] != null) {
        return _teamSessions[argId];
      }
    }
    final live = _teamSessions.values.where((session) => !session.isClosed);
    final inTurn = live.where((session) => session.hasActiveTurn).toList();
    if (inTurn.length == 1) return inTurn.single;
    if (inTurn.isNotEmpty) return inTurn.last;
    return live.lastOrNull;
  }

  Future<void> _serializedMcpConfig(Future<void> Function() action) {
    final next = _mcpConfigQueue.then((_) => action(), onError: (_) => action());
    _mcpConfigQueue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _drain(
    AbyssAgyPreviewRuntime runtime, {
    AbyssTeamMcp? mcp,
    String? teamSessionId,
    bool leaveTeam = false,
  }) {
    if (teamSessionId != null) {
      _teamSessions.remove(teamSessionId);
    }
    final remainingSessions = _activeSessions > 0 ? --_activeSessions : 0;
    final remainingTeamSessions = leaveTeam && _activeTeamSessions > 0
        ? --_activeTeamSessions
        : _activeTeamSessions;
    final shouldStopAll = remainingSessions == 0;
    final shouldClearMcpConfig = leaveTeam && remainingTeamSessions == 0;
    final endpoint = shouldClearMcpConfig ? _teamEndpoint : null;
    if (shouldClearMcpConfig) {
      _teamEndpoint = null;
    }
    final stopping = () async {
      mcp?.close();
      try {
        await Future.wait<void>([
          if (shouldStopAll) runtime.stopAll(),
          if (mcp != null)
            mcp.team.drained.timeout(
              const Duration(seconds: 15),
              onTimeout: () {},
            ),
        ]);
      } on Object {
        // Recover cleanly so subsequent ACP sessions can still start.
      } finally {
        if (shouldClearMcpConfig) {
          await _serializedMcpConfig(() => _removeTeamMcpConfig(runtime));
        }
        await endpoint?.close();
      }
    }().catchError((Object _, StackTrace _) {});
    if (shouldStopAll) {
      _pendingDrain = stopping;
    }
    return stopping;
  }

  static String _mcpConfigPath(AbyssAgyPreviewRuntime runtime) =>
      p.join(runtime.profile.geminiDirectory, 'config', 'mcp_config.json');

  static Future<void> _writeTeamMcpConfig(
    AbyssAgyPreviewRuntime runtime,
    Uri url,
  ) async {
    final path = _mcpConfigPath(runtime);
    await Directory(p.dirname(path)).create(recursive: true);
    final root = await _readMcpConfig(path);
    final servers = _serversOf(root);
    servers[_teamServerName] = {
      'disabled': false,
      'serverUrl': url.toString(),
    };
    root['mcpServers'] = servers;
    await writeFileAtomically(
      File(path),
      const JsonEncoder.withIndent('  ').convert(root),
    );
  }

  static Future<void> _removeTeamMcpConfig(
    AbyssAgyPreviewRuntime runtime,
  ) async {
    final path = _mcpConfigPath(runtime);
    try {
      final file = File(path);
      if (!await file.exists()) return;
      final root = await _readMcpConfig(path);
      final servers = _serversOf(root);
      if (servers.remove(_teamServerName) == null) return;
      root['mcpServers'] = servers;
      await writeFileAtomically(
        file,
        const JsonEncoder.withIndent('  ').convert(root),
      );
    } on Object {
      // Best-effort cleanup of the preview-local MCP config.
    }
  }

  static Future<Map<String, Object?>> _readMcpConfig(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return <String, Object?>{};
      final text = (await file.readAsString()).trim();
      if (text.isEmpty) return <String, Object?>{};
      final decoded = jsonDecode(text);
      if (decoded is Map) return decoded.cast<String, Object?>();
    } on Object {
      // Fall back to a fresh config object if the file was empty or malformed.
    }
    return <String, Object?>{};
  }

  static Map<String, Object?> _serversOf(Map<String, Object?> root) {
    final raw = root['mcpServers'];
    if (raw is Map) return Map<String, Object?>.of(raw.cast<String, Object?>());
    return <String, Object?>{};
  }
}

final class _PreviewTransport
    implements
        ClaudeCodeTransport,
        StopsHostedTeamWorkers,
        TracksHostedTeamWorkers {
  _PreviewTransport(this._core, this._drain, {required this.mcp}) {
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
  final AbyssTeamMcp? mcp;
  final Future<void> Function() _drain;
  final _exited = Completer<void>();
  bool _closed = false;

  @override
  Stream<Map<String, Object?>> get messages => _core.messages.map((message) {
    if (message['type'] == 'result') {
      mcp?.endTurn();
    }
    return message;
  });

  @override
  void write(Map<String, Object?> message) {
    if (message['type'] == 'user') {
      final id = message['uuid'];
      if (id is String && id.isNotEmpty) {
        mcp?.beginTurn(id);
      }
    } else if (message case {
      'type': 'control_request',
      'request': {'subtype': 'interrupt'},
    }) {
      mcp?.endTurn();
    }
    _core.write(message);
  }

  @override
  bool stopWorker(String taskId) => mcp?.team.stop(taskId) ?? false;

  @override
  bool get hasActiveWorkers => mcp?.team.hasActiveWorkers ?? false;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    mcp?.close();
    try {
      _core.close();
    } finally {
      _exited.complete(_drain());
    }
  }

  @override
  Future<void> get exited => _exited.future;
}
