import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/antigravity/abyss_team_mcp.dart';
import 'package:baocode/kernel/claude_code/abyss_team_dispatch.dart';
import 'package:baocode/kernel/claude_code/abyss_team_worktree.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

ProcessResult _git(List<String> args, {String? cwd}) {
  final result = Process.runSync(
    'git',
    args,
    workingDirectory: cwd,
    runInShell: false,
  );
  if (result.exitCode != 0) {
    throw StateError(
      'git ${args.join(' ')} failed: ${result.stderr}',
    );
  }
  return result;
}

/// A completed proposal so the member becomes standby and recoverable.
Future<void> _finish(AbyssTeamDispatch team, String id) async {
  await team.briefResult(id, Completer<void>().future);
}

void main() {
  test(
    'named member persists name/role, boundary precedes the prompt, and '
    'list_members returns them',
    () async {
      final root = await Directory.systemTemp.createTemp('abyss-roles-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } on Object {
          // Best-effort cleanup.
        }
      });
      final ledger = await AgentTaskLedger.open(
        path: p.join(root.path, 'ledger.json'),
      );
      final work = <AbyssTeamWork>[];
      final team = AbyssTeamDispatch(
        session: 'main',
        project: root.path,
        ledger: ledger,
        changed: () {},
        models: () => ['m1', 'm2'],
        limit: () => 1,
        approve: (_, _, _) async =>
            const ApprovalAnswer(ApprovalDecision.allowOnce, model: 'm1'),
        execute: (next, _) async {
          work.add(next);
          return 'ok';
        },
      );
      final id = await team.propose(
        turnId: 'turn1',
        description: 'inspect the ui',
        prompt: 'Look at the files.',
        name: 'ui-author',
        role: 'owns UI components',
        boundary: 'only inspect files, do not edit',
        turnEnded: Completer<void>().future,
      );
      await _finish(team, id);

      final member = ledger.membersFor('main').single;
      expect(member.name, 'ui-author');
      expect(member.role, 'owns UI components');
      expect(member.model, 'm1');
      expect(member.workspaceMode, 'inherit');

      final prompt = work.single.prompt;
      expect(prompt, startsWith('<task-boundary>'));
      expect(prompt, contains('only inspect files, do not edit'));
      expect(prompt, contains('immutable'));
      expect(prompt, endsWith('Look at the files.'));

      final bridge = AbyssTeamMcp(team);
      addTearDown(bridge.close);
      bridge.beginTurn('list-turn');
      final reply = await bridge.handle({
        'id': 7,
        'method': 'tools/call',
        'params': {'name': 'list_members', 'arguments': <String, Object?>{}},
      });
      final content = (reply['result']! as Map)['content'] as List;
      final text = (content.single as Map)['text'] as String;
      final listed = (jsonDecode(text) as List).cast<Map<String, Object?>>();
      expect(listed, hasLength(1));
      expect(listed.single['name'], 'ui-author');
      expect(listed.single['role'], 'owns UI components');
      expect(listed.single['model'], 'm1');
      expect(listed.single['workspace_mode'], 'inherit');
      team.close();
    },
  );

  test(
    'standby member switches model, keeps cliSessionId, and rejects '
    'out-of-pool models',
    () async {
      final root = await Directory.systemTemp.createTemp('abyss-switch-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } on Object {
          // Best-effort cleanup.
        }
      });
      final ledger = await AgentTaskLedger.open(
        path: p.join(root.path, 'ledger.json'),
      );
      final work = <AbyssTeamWork>[];
      final requests = <AgentApprovalRequest>[];
      final team = AbyssTeamDispatch(
        session: 'main',
        project: root.path,
        ledger: ledger,
        changed: () {},
        models: () => ['m1', 'm2', 'm3'],
        limit: () => 1,
        allowModelSwitch: true,
        approve: (_, request, _) async {
          requests.add(request);
          return ApprovalAnswer(ApprovalDecision.allowOnce, model: request.model);
        },
        execute: (next, _) async {
          work.add(next);
          return 'ok';
        },
      );
      final ended = Completer<void>();
      final id1 = await team.propose(
        turnId: 'turn1',
        description: 'first',
        prompt: 'p1',
        name: 'worker',
        role: 'anything',
        model: 'm1',
        turnEnded: ended.future,
      );
      await _finish(team, id1);
      final member = ledger.membersFor('main').single;
      final cliSessionId = member.cliSessionId;
      expect(member.model, 'm1');
      expect(requests.last.forced, isFalse);
      expect(requests.last.models, ['m1', 'm2', 'm3']);

      final id2 = await team.propose(
        turnId: 'turn2',
        description: 'second',
        prompt: 'p2',
        memberId: member.memberId,
        model: 'm2',
        turnEnded: ended.future,
      );
      await _finish(team, id2);
      final after = ledger.member('main', member.memberId)!;
      expect(after.model, 'm2');
      expect(after.cliSessionId, cliSessionId);
      expect(work.last.resume, isTrue);
      expect(work.last.session, work.first.session);
      expect(work.last.model, 'm2');

      await expectLater(
        team.propose(
          turnId: 'turn3',
          description: 'third',
          prompt: 'p3',
          memberId: member.memberId,
          model: 'not-in-pool',
          turnEnded: ended.future,
        ),
        throwsStateError,
      );
      ended.complete();
      team.close();
    },
  );

  test(
    'worktree isolation creates, reuses on resume, and cleans up',
    () async {
      final root = await Directory.systemTemp.createTemp('abyss-wt-');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } on Object {
          // Best-effort cleanup of a git repository on Windows.
        }
      });
      final project = Directory(p.join(root.path, 'project'));
      final workers = Directory(p.join(root.path, 'team-workers'));
      await project.create(recursive: true);
      _git(['init', '-q'], cwd: project.path);
      _git(['config', 'user.email', 'test@example.com'], cwd: project.path);
      _git(['config', 'user.name', 'Abyss Test'], cwd: project.path);
      File(p.join(project.path, 'README.md')).writeAsStringSync('hi\n');
      _git(['add', 'README.md'], cwd: project.path);
      _git(['commit', '-q', '-m', 'init'], cwd: project.path);

      final ledger = await AgentTaskLedger.open(
        path: p.join(root.path, 'ledger.json'),
      );
      final work = <AbyssTeamWork>[];
      final team = AbyssTeamDispatch(
        session: 'main',
        project: project.path,
        ledger: ledger,
        changed: () {},
        models: () => ['m1'],
        limit: () => 1,
        approve: (_, _, _) async =>
            const ApprovalAnswer(ApprovalDecision.allowOnce, model: 'm1'),
        execute: (next, _) async {
          work.add(next);
          return 'ok';
        },
        prepareWorktree: (memberId) => prepareAbyssTeamWorktree(
          workersRoot: workers.path,
          project: project.path,
          memberId: memberId,
        ),
      );

      final id1 = await team.propose(
        turnId: 'turn1',
        description: 'edit files',
        prompt: 'do it',
        workspace: abyssTeamWorkspaceWorktree,
        turnEnded: Completer<void>().future,
      );
      await _finish(team, id1);

      final member = ledger.membersFor('main').single;
      final cwd = work.single.cwd;
      expect(cwd, isNot(project.path));
      expect(p.isWithin(workers.path, cwd), isTrue);
      expect(Directory(cwd).existsSync(), isTrue);
      expect(member.workspaceMode, 'worktree');
      expect(member.worktreePath, cwd);
      expect(member.worktreeBranch, startsWith('abyss-team/'));
      final top = _git(['rev-parse', '--show-toplevel'], cwd: cwd);
      expect(
        p.equals(p.normalize('${top.stdout}'.trim()), p.normalize(cwd)),
        isTrue,
      );

      // Resuming reuses the same worktree on the member's branch.
      final id2 = await team.propose(
        turnId: 'turn2',
        description: 'edit more',
        prompt: 'more',
        memberId: member.memberId,
        turnEnded: Completer<void>().future,
      );
      await _finish(team, id2);
      expect(work.last.resume, isTrue);
      expect(work.last.cwd, cwd);
      final after = ledger.member('main', member.memberId)!;
      expect(after.worktreePath, cwd);

      final removed = await removeAbyssTeamWorktree(cwd);
      expect(removed, isTrue);
      expect(Directory(cwd).existsSync(), isFalse);
      team.close();
    },
  );

  test('worktree dispatch outside a git repository fails with a clear error', () async {
    final root = await Directory.systemTemp.createTemp('abyss-wt-nogit-');
    addTearDown(() async {
      try {
        await root.delete(recursive: true);
      } on Object {
        // Best-effort cleanup.
      }
    });
    final workers = Directory(p.join(root.path, 'team-workers'));
    await workers.create(recursive: true);
    final ledger = await AgentTaskLedger.open(
      path: p.join(root.path, 'ledger.json'),
    );
    final team = AbyssTeamDispatch(
      session: 'main',
      project: root.path,
      ledger: ledger,
      changed: () {},
      models: () => ['m1'],
      limit: () => 1,
      approve: (_, _, _) async =>
          const ApprovalAnswer(ApprovalDecision.allowOnce, model: 'm1'),
      execute: (_, _) async => 'ok',
      prepareWorktree: (memberId) => prepareAbyssTeamWorktree(
        workersRoot: workers.path,
        project: root.path,
        memberId: memberId,
      ),
    );
    await expectLater(
      team.propose(
        turnId: 'turn1',
        description: 'edit files',
        prompt: 'do it',
        workspace: abyssTeamWorkspaceWorktree,
        turnEnded: Completer<void>().future,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('not inside one'),
        ),
      ),
    );
    team.close();
  });
}
