import 'dart:convert';
import 'dart:io';

import 'package:baocode/dispatch/commit_push_executor.dart';
import 'package:baocode/dispatch/dispatch_controller.dart';
import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_scheduler.dart';
import 'package:baocode/dispatch/dispatch_store.dart';
import 'package:baocode/dispatch/dispatch_tools.dart';
import 'package:baocode/dispatch/repo_identity.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Identity implements RepoIdentityResolver {
  @override
  Future<String> resolve(String projectPath) async {
    if (p.basename(projectPath) == 'rejected') {
      throw RepoIdentityException(
        RepoIdentityFailure.notGitRepository,
        'not Git',
      );
    }
    return projectPath;
  }
}

class _Worker implements DispatchWorkerAdapter {
  final reports = <String, DispatchReport>{};

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    reports[task.taskId] = report;
    expect(
      await report((
        attemptId: task.activeAttemptId,
        kind: DispatchEventKind.started,
        detail: 'test-worker',
        result: null,
      )),
      isTrue,
    );
  }
}

void main() {
  late Directory project;
  late DispatchController queue;
  late _Worker worker;
  ClaudeSdkGate? originalGate;
  const order = {'title': 'Fix a bug', 'goal': 'Restore the expected behavior'};

  Future<Map<String, Object?>> rpc(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    final reply = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': method,
      'params': params,
    }, ClaudeSdkCall(cwd: project.path));
    return (reply['result'] as Map).cast<String, Object?>();
  }

  Future<Map<String, Object?>> call(
    String name, [
    Map<String, Object?> input = const {},
  ]) => rpc('tools/call', {'name': 'dispatch_$name', 'arguments': input});

  String text(Map<String, Object?> result) =>
      ((result['content'] as List).single as Map)['text'] as String;

  Map<String, dynamic> data(Map<String, Object?> result) {
    expect(result['isError'], isNot(true), reason: text(result));
    return jsonDecode(text(result)) as Map<String, dynamic>;
  }

  List<Map<String, dynamic>> tasks(Map<String, Object?> result) =>
      (data(result)['tasks'] as List).cast<Map<String, dynamic>>();

  void fails(Map<String, Object?> result, String message) {
    expect(result['isError'], isTrue);
    expect(text(result), contains(message));
  }

  setUp(() async {
    originalGate = ClaudeSdkTools.gate;
    ClaudeSdkTools.gate = null;
    project = await Directory.systemTemp.createTemp('abyss-dispatch-mcp-');
    worker = _Worker();
    queue = DispatchController(
      store: SerialDispatchStore.memory(),
      identity: _Identity(),
      worker: worker,
    );
    DispatchTools.register(controller: queue);
  });

  tearDown(() async {
    DispatchTools.unregister();
    ClaudeSdkTools.gate = originalGate;
    await queue.settle();
    queue.dispose();
    await project.delete(recursive: true);
  });

  test(
    'offers three tools and confirmation guidance; unregister removes both',
    () async {
      final tools = ((await rpc('tools/list'))['tools'] as List).cast<Map>();
      expect(
        tools.map((tool) => tool['name']),
        containsAll(['dispatch_list', 'dispatch_read', 'dispatch_enqueue']),
      );
      final enqueue = tools.singleWhere(
        (tool) => tool['name'] == 'dispatch_enqueue',
      );
      expect(
        enqueue['description'],
        contains('only when the user explicitly asks'),
      );
      expect(
        (await rpc('initialize'))['instructions'],
        contains('confirms the proposed list'),
      );
      DispatchTools.unregister();
      final remaining = ((await rpc('tools/list'))['tools'] as List)
          .cast<Map>();
      expect(
        remaining.map((tool) => tool['name']),
        isNot(contains(startsWith('dispatch_'))),
      );
      expect(
        (await rpc('initialize'))['instructions'] ?? '',
        isNot(contains('dispatch_enqueue')),
      );
      fails(await call('list'), 'No tool dispatch_list');
    },
  );

  test(
    'single enqueue defaults to cwd; read returns the contract and attempt',
    () async {
      expect(tasks(await call('list')), isEmpty);
      final enqueued = tasks(
        await call('enqueue', {
          ...order,
          'prompt': 'Use the existing implementation',
          'scopeMode': 'strict',
          'plannedFiles': ['lib'],
          'outOfScope': ['lib/generated'],
          'acceptanceCriteria': ['The regression is fixed'],
          'verificationCommands': ['flutter test test/regression_test.dart'],
          'docPath': 'docs/bugs.md',
        }),
      ).single;
      final id = enqueued['taskId'] as String;
      expect(enqueued, containsPair('projectPath', p.normalize(project.path)));
      expect(enqueued, containsPair('title', order['title']));
      expect(enqueued, containsPair('stage', 'implement'));
      expect(enqueued, containsPair('waitingReason', '等待调度'));
      expect(enqueued, containsPair('sourceDoc', 'docs/bugs.md'));

      await queue.settle();
      final input = {'taskId': id};
      final read = data(await call('read', input));
      expect(read['spec'], containsPair('goal', order['goal']));
      expect(read['spec'], containsPair('plannedFiles', ['lib']));
      expect(read['spec'], containsPair('outOfScope', ['lib/generated']));
      expect(
        read['spec'],
        containsPair('acceptanceCriteria', ['The regression is fixed']),
      );
      expect(read['spec'], containsPair('scopeMode', 'strict'));
      expect(read['spec'], containsPair('sourceDocPath', 'docs/bugs.md'));
      expect(read['prompt'], startsWith('Use the existing implementation'));
      expect(
        read['prompt'],
        contains('flutter test test/regression_test.dart'),
      );
      expect(read['changedFileCount'], isNull);
      expect(read['changedFileCountUnavailable'], 'noGitExecutor');
      final attempt = read['latestAttempt'] as Map;
      expect(attempt['status'], 'running');
      final attemptId = attempt['attemptId'] as String;
      final report = worker.reports[id]!;
      expect(
        await report((
          attemptId: attemptId,
          kind: DispatchEventKind.result,
          detail: null,
          result: (
            outcome: DispatchOutcome.success,
            error: null,
            commitHash: null,
          ),
        )),
        isTrue,
      );
      expect(
        await report((
          attemptId: attemptId,
          kind: DispatchEventKind.exited,
          detail: null,
          result: null,
        )),
        isTrue,
      );
      await queue.settle();
      final completed = data(await call('read', input));
      expect(completed['stage'], 'humanReview');
      expect(completed['latestAttempt'], {
        'attemptId': attemptId,
        'status': 'success',
        'active': false,
      });
    },
  );

  test(
    'reports live repository-wide changes without returning the patch',
    () async {
      Future<void> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: project.path,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }

      await git(['init']);
      await git([
        '-c',
        'user.name=Dispatch Test',
        '-c',
        'user.email=dispatch@example.invalid',
        '-c',
        'commit.gpgSign=false',
        '-c',
        'core.hooksPath=.git/absent-hooks',
        'commit',
        '--allow-empty',
        '-m',
        'base',
      ]);
      await File(p.join(project.path, 'one.txt')).writeAsString('one');
      await File(p.join(project.path, 'two.txt')).writeAsString('two');
      queue.commitExecutor = CommitPushExecutor();
      final id = tasks(await call('enqueue', order)).single['taskId'];
      final read = data(await call('read', {'taskId': id}));
      expect(read['changedFileCount'], 2);
      expect(read['changedFileCountScope'], 'currentRepository');
      expect(read, isNot(contains('patch')));
    },
  );

  test(
    'batch returns IDs in input order and list combines both filters',
    () async {
      final other = await Directory(p.join(project.path, 'other')).create();
      final added = tasks(
        await call('enqueue', {
          'tasks': [
            order,
            {
              'title': 'Second',
              'prompt': 'A separate fix',
              'projectPath': 'other',
            },
            {...order, 'title': 'Third'},
          ],
        }),
      );
      expect(added.map((task) => task['title']), [
        order['title'],
        'Second',
        'Third',
      ]);
      final ids = added.map((task) => task['taskId']).toList();
      expect(ids.toSet(), hasLength(3));
      await queue.settle();
      final second = data(await call('read', {'taskId': ids[1]}));
      expect(second['spec'], containsPair('scopeMode', 'soft'));
      expect(second['spec'], containsPair('goal', 'A separate fix'));
      expect(second['projectPath'], p.normalize(other.path));
      expect(second, isNot(contains('sourceDoc')));
      final blocked = data(await call('read', {'taskId': ids[2]}));
      expect(blocked['waitingReason'], isNotNull);
      expect(blocked['blockingTaskTitle'], order['title']);
      expect(tasks(await call('list', {'stage': 'implement'})), hasLength(3));
      expect(tasks(await call('list', {'projectPath': 'other'})), hasLength(1));
      expect(
        tasks(
          await call('list', {'projectPath': 'other', 'stage': 'implement'}),
        ).single['taskId'],
        ids[1],
      );
      expect(
        tasks(
          await call('list', {'projectPath': 'other', 'stage': 'delivered'}),
        ),
        isEmpty,
      );
    },
  );

  test(
    'invalid arguments are MCP errors; a malformed batch adds nothing',
    () async {
      final file = await File(p.join(project.path, 'not-a-directory')).create();
      for (final (input, message) in <(Map<String, Object?>, String)>[
        ({...order, 'projectPath': '  '}, 'projectPath'),
        ({...order, 'projectPath': 'missing'}, 'existing local directory'),
        ({...order, 'projectPath': file.path}, 'existing local directory'),
        ({'title': 'No goal'}, 'goal or prompt'),
        ({'goal': 'No title'}, 'title'),
        ({...order, 'scopeMode': 'unknown'}, 'scopeMode'),
        (
          {...order, 'acceptanceCriteria': 'not an array'},
          'acceptanceCriteria',
        ),
        (
          {
            ...order,
            'verificationCommands': [5],
          },
          'verificationCommands',
        ),
        ({'tasks': []}, 'non-empty tasks array'),
        (
          {
            ...order,
            'tasks': [order],
          },
          'either single-task fields',
        ),
        (
          {
            'tasks': [order, 'not an object'],
          },
          'tasks[1]',
        ),
        (
          {
            'tasks': [
              order,
              {...order, 'projectPath': 'missing'},
            ],
          },
          'tasks[1]',
        ),
      ]) {
        fails(await call('enqueue', input), message);
      }
      fails(await call('list', {'stage': 'bad'}), 'stage');
      fails(await call('read', {'taskId': ''}), 'taskId');
      fails(
        await call('read', {'taskId': 'missing'}),
        'Unknown Dispatch taskId',
      );
      expect(tasks(await call('list')), isEmpty);
    },
  );

  test('runtime batch failure identifies work already enqueued', () async {
    await Directory(p.join(project.path, 'rejected')).create();
    final result = await call('enqueue', {
      'tasks': [
        order,
        {...order, 'projectPath': 'rejected'},
        order,
      ],
    });
    fails(result, 'tasks[1] failed');
    final added = tasks(await call('list')).single;
    expect(text(result), contains(added['taskId']));
  });
}
