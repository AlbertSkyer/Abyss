import 'dart:async';
import 'dart:convert';

import '../claude_code/abyss_team_dispatch.dart';
import '../claude_code/agent_task_ledger.dart';
import '../claude_code/claude_sdk_tools.dart';

/// Serves only team tools on an endpoint bound to one host-owned ACP session.
/// The caller authenticates the endpoint and assigns the host turn scope.
final class AbyssTeamMcp {
  AbyssTeamMcp(this.team) {
    _tools = {
      'request_dispatch': ClaudeSdkTool(
        name: 'request_dispatch',
        description:
            'Ask Abyss to approve a background task. Specify a known '
            'member_id to continue that same member (its history is kept). '
            'Give a new member a short role name (`name`, e.g. ui-author) and '
            'what it owns (`role`). `boundary` is an immutable scope placed '
            'before the task (e.g. "only inspect files, do not edit"). '
            '`model` preselects a permitted worker model. `workspace` is '
            '"inherit" (the project directory, default) or "worktree" (an '
            'isolated git worktree on its own branch).',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'description': {'type': 'string', 'maxLength': 300},
            'prompt': {'type': 'string', 'maxLength': 16000},
            'member_id': {'type': 'string', 'maxLength': 128},
            'name': {
              'type': 'string',
              'maxLength': 80,
              'description': 'Concise role/roster name of the member.',
            },
            'role': {
              'type': 'string',
              'maxLength': 200,
              'description': 'What this member owns or specializes in.',
            },
            'boundary': {
              'type': 'string',
              'maxLength': 1000,
              'description': 'Immutable scope of this dispatch.',
            },
            'model': {
              'type': 'string',
              'maxLength': 160,
              'description': 'A permitted worker model to run on.',
            },
            'workspace': {
              'type': 'string',
              'enum': [
                abyssTeamWorkspaceInherit,
                abyssTeamWorkspaceWorktree,
              ],
            },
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

  static const _dispatchKeys = {
    'description',
    'prompt',
    'member_id',
    'name',
    'role',
    'boundary',
    'model',
    'workspace',
  };

  final AbyssTeamDispatch team;
  late final Map<String, ClaudeSdkTool> _tools;
  ({String id, Completer<void> ended})? _turn;
  bool _closed = false;

  bool get isClosed => _closed;
  bool get hasActiveTurn => _turn != null;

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
        input.keys.any((k) => !_dispatchKeys.contains(k)) ||
        input['description'] is! String ||
        input['prompt'] is! String ||
        _dispatchKeys.any(
          (k) => input.containsKey(k) && input[k] is! String,
        )) {
      throw StateError('Invalid task proposal');
    }
    final id = await team.propose(
      turnId: scope.id,
      description: input['description']! as String,
      prompt: input['prompt']! as String,
      memberId: input['member_id'] as String?,
      name: input['name'] as String?,
      role: input['role'] as String?,
      boundary: input['boundary'] as String?,
      model: input['model'] as String?,
      workspace: input['workspace'] as String?,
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
      ..._memberFields(task?.memberId),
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
      ..._memberFields(task.memberId),
      'result': ?task.result,
      if (task.steps.isNotEmpty) 'steps': task.steps,
    });
  }

  /// The member's label, model and workspace, for the coordinator.
  Map<String, Object?> _memberFields(String? memberId) {
    final member = memberId == null
        ? null
        : team.ledger.member(team.session, memberId);
    if (member == null) return const {};
    return _describe(member);
  }

  static Map<String, Object?> _describe(AgentMemberRecord member) => {
    'name': member.name,
    'role': member.role,
    'model': member.model,
    'workspace_mode': member.workspaceMode,
    'worktree_path': ?member.worktreePath,
    'worktree_branch': ?member.worktreeBranch,
  };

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
            ..._describe(record.member),
          },
    ]);
  }
}
