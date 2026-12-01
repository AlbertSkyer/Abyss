import 'dart:async';
import 'dart:convert';

import 'package:bao_agent/bao_agent.dart' show newUuid;
import 'package:crypto/crypto.dart';

import '../kernel_types.dart';
import 'agent_task_ledger.dart';

/// A task issued by the host after a structured, one-time approval.
typedef AbyssTeamWork = ({
  String project,
  String session,
  String team,
  String member,
  String taskId,
  String model,
  String prompt,
  bool resume,
});

typedef AbyssTeamExecute = Future<String> Function(
  AbyssTeamWork work,
  Future<void> cancelled,
);

typedef AbyssTeamApprove = Future<ApprovalAnswer> Function(
  String key,
  AgentApprovalRequest request,
  Future<void> cancelled,
);

/// One controller per Abyss main session. MCP transport state is never a source
/// of workspace paths, member resume IDs, or selected model IDs.
final class AbyssTeamDispatch {
  AbyssTeamDispatch({
    required this.session,
    required this.project,
    required this.ledger,
    required this.models,
    required this.approve,
    required this.execute,
    required this.changed,
    required this.limit,
  });

  final String session;
  final String project;
  final AgentTaskLedger ledger;
  final List<String> Function() models;
  final AbyssTeamApprove approve;
  final AbyssTeamExecute execute;
  final void Function() changed;
  final int Function() limit;

  final Map<
    String,
    ({String member, Completer<void> cancelled, Completer<void> settled})
  >
  _pending = {};
  final Map<String, Completer<void>> _active = {};
  bool _closed = false;

  /// Replays with the same host turn and normalized proposal never start again.
  /// The caller must obtain [turnId] from the active host turn, not MCP params.
  Future<String> propose({
    required String turnId,
    required String description,
    required String prompt,
    String? memberId,
    required Future<void> turnEnded,
  }) async {
    final short = description.trim();
    final task = prompt.trim();
    if (_closed ||
        turnId.isEmpty ||
        short.isEmpty ||
        short.length > 300 ||
        task.isEmpty ||
        task.length > 16000 ||
        (memberId?.length ?? 0) > 128) {
      throw StateError('Invalid or inactive task proposal');
    }
    final digest = sha256.convert(
      utf8.encode(jsonEncode([turnId, memberId, short, task])),
    );
    final key = 'abyss-dispatch:$digest';
    final prior = ledger.findTask(session, key);
    if (prior != null) return prior.taskId;
    if (_pending.containsKey(key)) {
      throw StateError('This task is awaiting approval');
    }
    if (_pending.length >= limit().clamp(0, 16)) {
      throw StateError('No worker slots are available');
    }

    final member = memberId == null ? null : ledger.member(session, memberId);
    if (memberId != null && !_canResume(member)) {
      throw StateError('This worker is not available to continue');
    }
    final memberKey = memberId ?? newUuid();
    if (_pending.values.any((p) => p.member == memberKey)) {
      throw StateError('This worker already has a task');
    }
    final allowed = _available(member);
    if (allowed.isEmpty) {
      throw StateError('No permitted worker model is available');
    }
    final cancellation = Completer<void>();
    _pending[key] = (
      member: memberKey,
      cancelled: cancellation,
      settled: Completer<void>(),
    );
    unawaited(
      turnEnded.then((_) {
        // A completed MCP proposal may outlive the turn that approved it.
        if (!_active.containsKey(key) && !cancellation.isCompleted) {
          cancellation.complete();
        }
      }),
    );
    var launched = false;
    try {
      final answer = await Future.any([
        approve(
          key,
          AgentApprovalRequest(
            id: key,
            title: member == null
                ? 'Approve a team task'
                : 'Continue a team member',
            toolName: 'Agent',
            description: short,
            prompt: task,
            agentType: 'CLI',
            model: allowed.first,
            models: allowed,
            forced: member != null,
            background: true,
          ),
          cancellation.future,
        ),
        cancellation.future.then<ApprovalAnswer>(
          (_) => const ApprovalAnswer(ApprovalDecision.deny),
        ),
      ]);
      final selected = answer.model ?? allowed.first;
      if (answer.decision != ApprovalDecision.allowOnce ||
          cancellation.isCompleted ||
          _closed ||
          !allowed.contains(selected) ||
          !_available(member).contains(selected) ||
          (member != null && !_canResume(ledger.member(session, memberKey)))) {
        ledger.cancelStart(session, key, result: 'Task was not approved.');
        await ledger.flush();
        changed();
        throw StateError('Task was not approved');
      }
      final worker =
          member ??
          ledger.bindWorker(
            sessionId: session,
            memberId: memberKey,
            cliSessionId: newUuid(),
            model: selected,
            description: short,
          );
      final row = ledger.recordStart(
        sessionId: session,
        toolUseId: key,
        memberId: memberKey,
        taskId: key,
        model: selected,
        description: short,
      );
      if (row == null || row.status != AgentTaskStatus.running) {
        throw StateError('Task could not be reserved');
      }
      await ledger.flush();
      final current = ledger.member(session, memberKey);
      final stillAllowed =
          _available(member).contains(selected) &&
          current != null &&
          current.enabled &&
          !current.archived &&
          current.cliSessionId == worker.cliSessionId &&
          current.model == selected;
      if (cancellation.isCompleted || _closed || !stillAllowed) {
        ledger.cancelStart(
          session,
          key,
          result: 'Task was cancelled before launch.',
        );
        await ledger.flush();
        changed();
        throw StateError('Task was cancelled');
      }
      _active[key] = Completer<void>();
      changed();
      launched = true;
      unawaited(
        _run(key, (
          project: project,
          session: worker.cliSessionId!,
          team: session,
          member: memberKey,
          taskId: row.taskId,
          model: selected,
          prompt: task,
          resume: member != null,
        ), cancellation),
      );
      return row.taskId;
    } finally {
      if (!launched) _pending.remove(key)?.settled.complete();
    }
  }

  List<String> _available(AgentMemberRecord? member) {
    final pool = models().where((model) => model.isNotEmpty).toSet();
    if (member == null) return pool.toList(growable: false);
    return [
      if (member.model case final model? when pool.contains(model)) model,
    ];
  }

  bool _canResume(AgentMemberRecord? member) {
    if (member?.cliSessionId == null || member?.model == null) return false;
    return ledger.projectMember(session, member!.memberId).contextRecoverable;
  }

  Future<void> _run(
    String key,
    AbyssTeamWork work,
    Completer<void> cancel,
  ) async {
    try {
      // The executor is invoked synchronously after the final cancellation check.
      final output = await execute(work, cancel.future);
      if (!cancel.isCompleted) {
        ledger.recordEnd(
          session,
          key,
          status: AgentTaskStatus.completed,
          result: output.length > 16000 ? output.substring(0, 16000) : output,
        );
      } else {
        ledger.stopTask(session, key);
      }
    } on Object {
      if (cancel.isCompleted) {
        ledger.stopTask(session, key);
      } else {
        ledger.recordEnd(
          session,
          key,
          status: AgentTaskStatus.failed,
          result: 'The worker did not complete the task.',
        );
      }
    } finally {
      try {
        await ledger.flush();
      } on Object {
        // Do not overwrite uncertain state or start another worker until the
        // owning session is rebuilt from the authoritative ledger.
        _closed = true;
      }
      _active.remove(key)?.complete();
      _pending.remove(key)?.settled.complete();
      changed();
    }
  }

  AgentTaskRecord? task(String taskId) => ledger.findTask(session, taskId);

  /// Give short workers time to finish within one MCP round-trip. Long ones
  /// keep running and can be checked with the read-only status tool.
  Future<AgentTaskRecord?> briefResult(
    String taskId,
    Future<void> cancelled,
  ) async {
    if (_active[taskId] case final completion?) {
      try {
        await Future.any([completion.future, cancelled])
            .timeout(const Duration(seconds: 8));
      } on TimeoutException {
        // A poll must never start or repeat the work.
      }
    }
    return task(taskId);
  }

  bool get hasActiveWorkers => _active.isNotEmpty;

  bool stop(String taskId) {
    final item = _pending[taskId];
    if (item == null || item.cancelled.isCompleted) return false;
    item.cancelled.complete();
    return true;
  }

  void close() {
    _closed = true;
    for (final item in _pending.values) {
      if (!item.cancelled.isCompleted) item.cancelled.complete();
    }
  }

  Future<void> get drained async {
    await Future.wait<void>([
      for (final item in _pending.values) item.settled.future,
    ]);
  }
}
