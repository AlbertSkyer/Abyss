import 'dart:async';
import 'dart:io';

import 'package:baocode/kernel/claude_code/abyss_team_dispatch.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('only one approval starts work; denied continuation keeps member recoverable', () async {
    final root = await Directory.systemTemp.createTemp('abyss-team-');
    addTearDown(() => root.delete(recursive: true));
    final ledger = await AgentTaskLedger.open(
      path: p.join(root.path, 'ledger.json'),
    );
    final requests = <AgentApprovalRequest>[];
    final work = <AbyssTeamWork>[];
    final replies = StreamController<void>.broadcast(sync: true);
    addTearDown(replies.close);
    final ended = Completer<void>();
    var decision = const ApprovalAnswer(
      ApprovalDecision.allowOnce,
      model: 'chosen',
    );
    final team = AbyssTeamDispatch(
      session: 'main',
      project: root.path,
      ledger: ledger,
      changed: () => replies.add(null),
      models: () => ['default', 'chosen'],
      limit: () => 1,
      approve: (_, request, _) async {
        requests.add(request);
        return decision;
      },
      execute: (next, _) async {
        work.add(next);
        return 'result';
      },
    );
    Future<String> propose(String turn, {String? member}) => team.propose(
      turnId: turn,
      description: 'task',
      prompt: 'description',
      memberId: member,
      turnEnded: ended.future,
    );
    final firstCompletion = replies.stream.firstWhere(
      (_) => ledger
          .tasksFor('main')
          .any((t) => t.status == AgentTaskStatus.completed),
    );
    final first = await propose('turn1');
    await firstCompletion;
    expect(await propose('turn1'), first);
    expect(work.single.model, 'chosen');
    expect(work.single.resume, false);
    final worker = ledger.membersFor('main').single;
    expect(worker.cliAgentId, isNull);
    decision = const ApprovalAnswer(ApprovalDecision.deny);
    await expectLater(
      propose('turn2', member: worker.memberId),
      throwsStateError,
    );
    expect(work, hasLength(1));
    expect(
      ledger.projectMember('main', worker.memberId).contextRecoverable,
      true,
    );
    decision = const ApprovalAnswer(ApprovalDecision.allowOnce);
    final resumedCompletion = replies.stream.firstWhere(
      (_) =>
          ledger
              .tasksFor('main')
              .where((t) => t.status == AgentTaskStatus.completed)
              .length ==
          2,
    );
    await propose('turn3', member: worker.memberId);
    await resumedCompletion;
    expect(work.last.resume, true);
    expect(work.last.session, work.first.session);
    expect(work.last.model, 'chosen');
    expect(requests.map((e) => e.models), [
      ['default', 'chosen'],
      ['chosen'],
      ['chosen'],
    ]);
    ended.complete();
    team.close();
  });

  test(
    'closing the team waits for a running worker and its durable stop',
    () async {
      final root = await Directory.systemTemp.createTemp('abyss-team-');
      addTearDown(() => root.delete(recursive: true));
      final ledger = await AgentTaskLedger.open(
        path: p.join(root.path, 'ledger.json'),
      );
      final stopped = Completer<void>();
      final exit = Completer<void>();
      final team = AbyssTeamDispatch(
        session: 'main',
        project: root.path,
        ledger: ledger,
        changed: () {},
        models: () => ['model'],
        limit: () => 1,
        approve: (_, _, _) async =>
            const ApprovalAnswer(ApprovalDecision.allowOnce),
        execute: (_, cancelled) async {
          await cancelled;
          stopped.complete();
          await exit.future;
          return 'late';
        },
      );
      final id = await team.propose(
        turnId: 'turn',
        description: 'task',
        prompt: 'text',
        turnEnded: Completer<void>().future,
      );
      team.close();
      var drained = false;
      final settled = team.drained.then((_) => drained = true);
      await stopped.future;
      expect(drained, isFalse);
      exit.complete();
      await settled;
      expect(ledger.findTask('main', id)?.hostStopped, isTrue);
    },
  );

  test('closing the turn while waiting denies a late approval', () async {
    final root = await Directory.systemTemp.createTemp('abyss-team-');
    addTearDown(() => root.delete(recursive: true));
    final ledger = await AgentTaskLedger.open(
      path: p.join(root.path, 'ledger.json'),
    );
    final ended = Completer<void>();
    final answer = Completer<ApprovalAnswer>();
    final team = AbyssTeamDispatch(
      session: 'main',
      project: root.path,
      ledger: ledger,
      changed: () {},
      models: () => ['model'],
      limit: () => 1,
      approve: (_, _, _) => answer.future,
      execute: (_, _) async => fail('Cancelled work must not start'),
    );
    final proposal = team.propose(
      turnId: '1',
      description: 'task',
      prompt: 'text',
      turnEnded: ended.future,
    );
    final rejected = expectLater(proposal, throwsStateError);
    ended.complete();
    await rejected;
    answer.complete(const ApprovalAnswer(ApprovalDecision.allowOnce));
    expect(ledger.membersFor('main'), isEmpty);
    expect(ledger.tasksFor('main').single.status, AgentTaskStatus.cancelled);
    team.close();
  });
}
