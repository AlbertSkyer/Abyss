import 'dart:async';

import 'package:bao_remote/acp.dart' as acp;

import '../../platform/app_edition.dart';
import '../claude_code/abyss_team_dispatch.dart';
import '../claude_code/agent_task_ledger.dart';
import '../claude_code/claude_code_transport.dart';
import 'abyss_acp_product.dart' show AbyssAcpProductDrainFailure;
import 'abyss_guarded_acp_transport.dart';
import 'abyss_team_mcp.dart';
import 'agy_transport_io.dart';

/// The explicitly provisioned developer candidate. It deliberately has no
/// settings or product registration: a harness owns login, guard
/// provisioning and the verified local worker endpoint.
final class AbyssTeamAcpCandidate
    implements ClaudeCodeTransport, StopsHostedTeamWorkers {
  AbyssTeamAcpCandidate._(
    this._transport,
    this._endpoint,
    this._mcp,
    this._runtime,
  );

  final ClaudeCodeTransport _transport;
  final AbyssPreparedAgyRuntime _runtime;
  final acp.McpEndpoint _endpoint;
  final AbyssTeamMcp _mcp;
  bool _closed = false;
  bool _awaitingResult = false;

  static Future<AbyssTeamAcpCandidate> start({
    required ClaudeLaunch launch,
    required Future<AbyssPreparedAgyRuntime> Function(Uri predeclaredEndpoint)
    provision,
    required acp.AgyPrimarySessionPolicy Function(
      AbyssPreparedAgyRuntime runtime,
    )
    policy,
    required acp.AgyPrimarySessionOwnership ownership,
    required AgentTaskLedger ledger,
    required List<String> Function() models,
    required AbyssTeamApprove approve,
    required AbyssTeamExecute execute,
    required void Function() changed,
    Uri? retainedEndpoint,
  }) async {
    if (!AppEdition.isAbyss) throw StateError('Abyss development only');
    if (launch.resume != null && retainedEndpoint == null) {
      throw StateError('The approved ACP session has no retained MCP endpoint');
    }
    AbyssTeamMcp? mcp;
    AgyTransport? started;
    String? server;
    final endpoint = await acp.McpHttpServer.startPredeclared((message) async {
      final active = mcp;
      if (active == null) {
        return {
          'jsonrpc': '2.0',
          'id': message['id'],
          'error': {'code': -32000, 'message': 'Team dispatch is unavailable'},
        };
      }
      if (message['method'] == 'tools/call') {
        final params = message['params'];
        final meta = params is Map ? params['_meta'] : null;
        final origin = meta is Map
            ? meta['antigravity.google/conversation_id']
            : null;
        final currentServer = server;
        if (currentServer == null ||
            params is! Map ||
            started?.consumeProtectedMcpCall(
                  origin,
                  currentServer,
                  params['name'],
                  params['arguments'] ?? const <String, Object?>{},
                ) !=
                true) {
          return {
            'jsonrpc': '2.0',
            'id': message['id'],
            'error': {
              'code': -32000,
              'message':
                  'Team proposals require the active ACP primary session',
            },
          };
        }
      }
      return active.handle(message);
    }, retainedEndpoint: retainedEndpoint);
    AbyssPreparedAgyRuntime? provisionedRuntime;
    try {
      final runtime = provisionedRuntime = await provision(endpoint.url);
      if (runtime.guard.mcpEndpoint?.uri != endpoint.url) {
        throw StateError('The ACP endpoint does not belong to this candidate');
      }
      final transport = await startAbyssGuardedAcp(
        launch,
        runtime: runtime,
        policy: policy(runtime),
        ownership: ownership,
      );
      started = transport;
      server = runtime.guard.proposalIdentity.serverName;
      final session = transport.hostSessionId;
      ledger.reconcileInterrupted(session);
      await ledger.flush();
      mcp = AbyssTeamMcp(
        AbyssTeamDispatch(
          session: session,
          project: launch.cwd,
          ledger: ledger,
          models: models,
          approve: approve,
          execute: execute,
          changed: changed,
          limit: () => 1,
        ),
      );
      final candidate = AbyssTeamAcpCandidate._(
        transport,
        endpoint,
        mcp,
        runtime,
      );
      unawaited(transport.exited.then<void>((_) => candidate.close()));
      return candidate;
    } on Object {
      try {
        try {
          started?.close();
          await provisionedRuntime?.stopAll();
        } finally {
          await endpoint.close();
        }
      } on Object {
        throw const AbyssAcpProductDrainFailure();
      }
      rethrow;
    }
  }

  @override
  Stream<Map<String, Object?>> get messages =>
      _transport.messages.map((message) {
        if (message['type'] == 'result') {
          _mcp.endTurn();
          _awaitingResult = false;
        }
        return message;
      });

  @override
  Future<void> get exited => _transport.exited.then((_) => endpointClosed);

  @override
  void write(Map<String, Object?> message) {
    if (_closed) throw StateError('The ACP candidate is closed');
    if (message['type'] == 'user' &&
        (message['message'] is! Map ||
            (message['message'] as Map)['content'] is! List)) {
      throw const FormatException(
        'A protected turn needs stream-json content blocks',
      );
    }
    if (message['type'] == 'user') {
      if (_awaitingResult) {
        throw StateError('Finish the current ACP turn first');
      }
      final id = message['uuid'];
      if (id is! String || id.isEmpty) throw StateError('No host turn ID');
      _mcp.beginTurn(id);
      _awaitingResult = true;
    } else if (message case {
      'type': 'control_request',
      'request': {'subtype': 'interrupt'},
    }) {
      _mcp.endTurn();
    }
    try {
      _transport.write(message);
    } on Object {
      _mcp.endTurn();
      _awaitingResult = false;
      rethrow;
    }
  }

  String get hostSessionId => _mcp.team.session;

  @override
  bool stopWorker(String taskId) => _mcp.team.stop(taskId);

  Future<void> get endpointClosed => _endpointClosed.future;
  final _endpointClosed = Completer<void>();

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _mcp.close();
    _transport.close();
    _endpointClosed.complete(_stopRuntime());
    _endpointClosed.future.ignore();
  }

  Future<void> _stopRuntime() async {
    try {
      await Future.wait<void>([
        _runtime.stopAll(),
        _mcp.team.drained.timeout(const Duration(seconds: 15)),
      ]);
    } finally {
      await _endpoint.close();
    }
  }
}
