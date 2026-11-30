import 'dart:async';
import 'dart:convert';

import '../claude_code/abyss_team_dispatch.dart';
import '../claude_code/claude_sdk_tools.dart';

/// Serves only team tools on an endpoint bound to one host-owned ACP session.
/// The caller authenticates the endpoint and assigns the host turn scope.
final class AbyssTeamMcp {
  AbyssTeamMcp(this.team) {
    _tools = {
      'request_dispatch': ClaudeSdkTool(
        name: 'request_dispatch',
        description: 'Ask Abyss to approve a background task. Specify a known member_id to continue that same member.',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'description': {'type': 'string', 'maxLength': 300},
            'prompt': {'type': 'string', 'maxLength': 16000},
            'member_id': {'type': 'string', 'maxLength': 128},
          },
          'required': ['description', 'prompt'],
          'additionalProperties': false,
        },
        run: _dispatch,
      ),
      'task_status': ClaudeSdkTool(
        name: 'task_status',
        description:
            'Read a task and its result from the same Abyss conversation.',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'task_id': {'type': 'string', 'maxLength': 128},
          },
          'required': ['task_id'],
          'additionalProperties': false,
        },
        run: _status,
      ),
      'list_members': ClaudeSdkTool(
        name: 'list_members',
        description: 'Read the Abyss members of the current conversation. Return member IDs to reference in task proposals.',
        inputSchema: const {
          'type': 'object',
          'properties': <String, Object>{},
          'additionalProperties': false,
        },
        run: _members,
      ),
    };
  }

  final AbyssTeamDispatch team;
  late final Map<String, ClaudeSdkTool> _tools;
  ({String id, Completer<void> ended})? _turn;
  bool _closed = false;

  void beginTurn(String id) {
    endTurn();
    if (!_closed) _turn = (id: id, ended: Completer<void>());
  }

  void endTurn() {
    final scope = _turn;
    _turn = null;
    scope?.ended.complete();
  }

  void close() {
    _closed = true;
    endTurn();
    team.close();
  }

  Future<Map<String, Object?>> handle(Map<String, Object?> message) {
    final scope = _turn;
    final params = message['params'];
    if (_closed ||
        (message['method'] == 'tools/call' &&
            (scope == null ||
                params is! Map<String, Object?> ||
                params['arguments'] != null &&
                    params['arguments'] is! Map<String, Object?>))) {
      return Future.value({
        'jsonrpc': '2.0',
        'id': message['id'],
        'error': {
          'code': -32000,
          'message': 'No active Abyss conversation turn',
        },
      });
    }
    return ClaudeSdkTools.handle(
      message,
      ClaudeSdkCall(
        cwd: team.project,
        sessionId: team.session,
        cancelled: scope?.ended.future,
      ),
      scopedTools: _tools,
    );
  }

  Future<Object> _dispatch(
    Map<String, Object?> input,
    ClaudeSdkCall call,
  ) async {
    final scope = _turn;
    if (scope == null ||
        input.keys.any(
          (k) => k != 'description' && k != 'prompt' && k != 'member_id',
        ) ||
        input['description'] is! String ||
        input['prompt'] is! String ||
        (input.containsKey('member_id') && input['member_id'] is! String)) {
      throw StateError('Invalid task proposal');
    }
    final id = await team.propose(
      turnId: scope.id,
      description: input['description']! as String,
      prompt: input['prompt']! as String,
      memberId: input['member_id'] as String?,
      turnEnded: call.cancelled ?? scope.ended.future,
    );
    final task = await team.briefResult(
      id,
      call.cancelled ?? scope.ended.future,
    );
    return jsonEncode({
      'task_id': id,
      'status': task?.status.name,
      'member_id': task?.memberId,
      'result': ?task?.result,
    });
  }

  Future<Object> _status(Map<String, Object?> input, ClaudeSdkCall call) async {
    if (input.length != 1 || input['task_id'] is! String) {
      throw StateError('Invalid task id');
    }
    final task = team.task(input['task_id']! as String);
    if (task == null || !task.toolUseId.startsWith('abyss-dispatch:')) {
      throw StateError('Unknown team task');
    }
    return jsonEncode({
      'task_id': task.taskId,
      'status': task.status.name,
      'member_id': task.memberId,
      'result': ?task.result,
    });
  }

  Future<Object> _members(
    Map<String, Object?> input,
    ClaudeSdkCall call,
  ) async {
    if (input.isNotEmpty) throw StateError('This tool accepts no arguments');
    return jsonEncode([
      for (final record in team.ledger.memberStatesFor(team.session))
        if (record.member.cliSessionId != null)
          {
            'member_id': record.member.memberId,
            'state': record.state.name,
            'description': record.member.description,
            'name': record.member.name,
            'model': record.member.model,
          },
    ]);
  }
}
