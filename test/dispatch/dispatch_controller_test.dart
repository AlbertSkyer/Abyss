import 'dart:convert';
import 'dart:io';

import 'package:baocode/dispatch/claude_worker_adapter.dart';
import 'package:baocode/dispatch/commit_push_executor.dart';
import 'package:baocode/dispatch/dispatch_controller.dart';
import 'package:baocode/dispatch/dispatch_git_adapter.dart';
import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_panel_view.dart';
import 'package:baocode/dispatch/dispatch_scheduler.dart';
import 'package:baocode/dispatch/dispatch_store.dart';
import 'package:baocode/dispatch/dispatch_workbench_panel.dart';
import 'package:baocode/dispatch/repo_identity.dart';
import 'package:baocode/dispatch/sqlite_dispatch_store.dart';
import 'package:baocode/models/launch_environment.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/usage/usage_capture.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The controller is the only owner of the scheduler in production. These
/// tests inject a real SQLite store, a real temporary Git repository with a
/// local bare upstream, and a worker whose attempt events the test drives.
class _Identity implements RepoIdentityResolver {
  @override
  Future<String> resolve(String projectPath) async => projectPath;
}

typedef _Run = ({DispatchTask task, DispatchReport report});

class _BlockingWorker implements DispatchWorkerAdapter {
  final runs = <_Run>[];

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    runs.add((task: task, report: report));
    expect(
      await report((
        attemptId: task.activeAttemptId,
        kind: DispatchEventKind.started,
        detail: 'worker-${task.activeAttemptId}',
        result: null,
      )),
      isTrue,
    );
  }
}

const DispatchResult _success = (
  outcome: DispatchOutcome.success,
  error: null,
  commitHash: null,
);

Future<void> _finish(_Run run) async {
  expect(
    await run.report((
      attemptId: run.task.activeAttemptId,
      kind: DispatchEventKind.result,
      detail: null,
      result: _success,
    )),
    isTrue,
  );
  expect(
    await run.report((
      attemptId: run.task.activeAttemptId,
      kind: DispatchEventKind.exited,
      detail: null,
      result: null,
    )),
    isTrue,
  );
}

DispatchTask _task(DispatchController controller, String taskId) =>
    controller.tasks.singleWhere((task) => task.taskId == taskId);

String _gitExecutable() {
  final environment = Platform.environment;
  final candidates = [
    for (final name in ['ProgramFiles', 'ProgramW6432', 'ProgramFiles(x86)'])
      if (environment[name] case final root?) p.join(root, 'Git', 'cmd'),
    ...?environment['PATH']
        ?.split(';')
        .map((value) => value.trim().replaceAll('"', '')),
  ];
  for (final directory in candidates) {
    if (!RegExp(r'^[A-Za-z]:[\\/]').hasMatch(directory)) continue;
    final executable = p.join(directory, 'git.exe');
    if (File(executable).existsSync()) return executable;
  }
  throw StateError('找不到原生 git.exe，无法运行受管提交测试');
}

Future<void> _createRepository(String work, String bare, String parent) async {
  await Directory(work).create(recursive: true);
  await _git(work, ['init', '--initial-branch=main']);
  await _git(work, ['config', 'user.name', 'Dispatch Test']);
  await _git(work, ['config', 'user.email', 'dispatch@example.com']);
  await _git(work, ['config', 'core.autocrlf', 'false']);
  await _git(work, ['config', 'commit.gpgsign', 'false']);
  await _git(work, ['config', 'push.gpgSign', 'false']);
  await _write(work, 'base.txt', 'base\n');
  await _git(work, ['add', 'base.txt']);
  await _git(work, ['commit', '-m', 'base']);
  await _git(parent, ['init', '--bare', '--initial-branch=main', bare]);
  await _git(work, ['remote', 'add', 'origin', bare]);
  await _git(work, ['push', '-u', 'origin', 'main']);
}

Future<void> _write(String root, String relative, String text) async {
  final file = File(p.join(root, relative));
  await file.parent.create(recursive: true);
  await file.writeAsString(text);
}

Future<String> _rev(String directory, String revision) async {
  final result = await _git(directory, ['rev-parse', revision]);
  return result.stdout.toString().trim();
}

Future<List<String>> _changedNames(String directory, String commit) async {
  final result = await _git(directory, [
    'diff-tree',
    '--no-commit-id',
    '--name-only',
    '-r',
    '-z',
    '--no-renames',
    commit,
  ]);
  final parts = (result.stdout as String).split('\u0000');
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  return parts;
}

Future<ProcessResult> _gitResult(String directory, List<String> arguments) =>
    Process.run(
      'git',
      arguments,
      workingDirectory: directory,
      environment: <String, String>{
        ...Platform.environment,
        'GIT_TERMINAL_PROMPT': '0',
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );

Future<ProcessResult> _git(String directory, List<String> arguments) async {
  final result = await _gitResult(directory, arguments);
  if (result.exitCode != 0) {
    throw StateError(
      'git ${arguments.join(' ')} failed (${result.exitCode}):\n'
      '${result.stderr}\n${result.stdout}',
    );
  }
  return result;
}

void main() {
  group('Dispatch provider environment', () {
    const first = ModelProvider(
      id: 'first',
      name: 'First',
      baseUrl: 'https://first.example.test',
      modelsOrdered: true,
      models: [
        ProviderModel(id: 'disabled', enabled: false),
        ProviderModel(id: 'missing', missing: true),
        ProviderModel(id: 'gpt-image-1'),
        ProviderModel(id: 'first-chat'),
        ProviderModel(id: 'second-chat'),
      ],
    );
    const preferred = ModelProvider(
      id: 'preferred',
      name: 'Preferred',
      baseUrl: 'https://preferred.example.test',
      models: [ProviderModel(id: 'preferred-chat')],
      env: {
        'VENDOR_OPTION': 'ignore me',
        'CLAUDE_CONFIG_DIR': 'ignore me too',
        'ANTHROPIC_CUSTOM_HEADERS': 'X-Example: value',
        'CLAUDE_CODE_USE_BEDROCK': '1',
      },
    );
    const disconnected = ModelProvider(
      id: 'disconnected',
      name: 'Disconnected',
      models: [ProviderModel(id: 'unavailable')],
    );
    const agy = ModelProvider(
      id: 'agy',
      name: 'ACP only',
      protocol: ProviderProtocol.agy,
      models: [ProviderModel(id: 'agy-chat')],
    );

    test(
      'configured default wins and receives a Dispatch usage session',
      () async {
        final providers = ModelProviders.memory(providers: [first, preferred]);
        addTearDown(providers.dispose);
        await providers.setDefaultModel(
          modelRef(preferred.id, 'preferred-chat'),
        );
        final env = await resolveDispatchProviderEnvironment(
          taskId: 'task-7',
          providers: providers,
          recordUsage: true,
          systemEnvironment: const {'ANTHROPIC_API_KEY': 'unused-system-key'},
          launch: (provider, model) async {
            expect(provider.id, preferred.id);
            expect(model, 'preferred-chat');
            return launchEnvironment(
              provider: provider,
              model: model,
              proxy: (
                baseUrl: 'http://127.0.0.1:1/p/preferred',
                token: 'proxy-token',
              ),
              recordUsage: true,
            );
          },
        );
        expect(env['ANTHROPIC_BASE_URL'], 'http://127.0.0.1:1/p/preferred');
        expect(env['ANTHROPIC_AUTH_TOKEN'], 'proxy-token');
        expect(env['ANTHROPIC_API_KEY'], isEmpty);
        expect(env['ANTHROPIC_MODEL'], 'preferred-chat');
        expect(env[UsageHeaders.gatewayHintsVariable], '1');
        expect(env['NO_PROXY'], '127.0.0.1,localhost');
        expect(env['no_proxy'], env['NO_PROXY']);
        expect(
          env['ANTHROPIC_CUSTOM_HEADERS'],
          'X-Example: value\n${UsageHeaders.session}: dispatch:task-7',
        );
        expect(env, isNot(contains('VENDOR_OPTION')));
        expect(env, isNot(contains('CLAUDE_CONFIG_DIR')));
        expect(env, isNot(contains('CLAUDE_CODE_USE_BEDROCK')));
        expect(
          () => ClaudeWorkerAdapter(
            executable: 'unused',
            providerEnvironment: env,
          ),
          returnsNormally,
        );
      },
    );

    test(
      'skips unusable defaults and selects the first connected chat model',
      () async {
        for (final defaultRef in [
          modelRef(agy.id, 'agy-chat'),
          modelRef(disconnected.id, 'unavailable'),
          modelRef(first.id, 'disabled'),
          modelRef(first.id, 'missing'),
          modelRef(first.id, 'gpt-image-1'),
        ]) {
          // Read a persisted default directly: Abyss no longer allows setting
          // an ACP model as default through its current settings UI.
          final settings = <String, Object?>{
            ModelProviders.defaultKey: defaultRef,
            ModelProviders.providersKey: [
              for (final provider in [agy, disconnected, first, preferred])
                provider.toJson(),
            ],
          };
          final providers = ModelProviders(
            read: (key) => settings[key],
            write: (_, _) async {},
          );
          addTearDown(providers.dispose);
          final env = await resolveDispatchProviderEnvironment(
            taskId: 'task-8',
            providers: providers,
            recordUsage: false,
            systemEnvironment: const {},
            launch: (provider, model) async => launchEnvironment(
              provider: provider,
              model: model,
              key: 'configured-key',
            ),
          );
          expect(env['ANTHROPIC_BASE_URL'], first.baseUrl, reason: defaultRef);
          expect(env['ANTHROPIC_MODEL'], 'first-chat', reason: defaultRef);
          expect(env['ANTHROPIC_AUTH_TOKEN'], 'configured-key');
          expect(env['ANTHROPIC_CUSTOM_HEADERS'], isEmpty);
          expect(env, isNot(contains(UsageHeaders.gatewayHintsVariable)));
        }
      },
    );

    test(
      'falls back to approved system variables without inventing credentials',
      () async {
        final providers = ModelProviders.memory(providers: [agy, disconnected]);
        addTearDown(providers.dispose);
        const allowed = {
          'ANTHROPIC_BASE_URL': 'https://fallback.example.test',
          'ANTHROPIC_API_KEY': 'fallback-key',
          'NO_PROXY': 'localhost',
          'no_proxy': 'localhost',
        };
        for (final environment in [allowed, const <String, String>{}]) {
          final env = await resolveDispatchProviderEnvironment(
            taskId: 'task-9',
            providers: providers,
            recordUsage: true,
            systemEnvironment: {
              ...environment,
              'ANTHROPIC_UNRECOGNIZED': 'ignore me',
              'HOME': 'ignore me',
              UsageHeaders.gatewayHintsVariable: '1',
            },
            launch: (_, _) async => throw StateError('no upstream to launch'),
          );
          expect(env, environment);
        }
      },
    );
  });

  if (!Platform.isWindows) {
    test('dispatch controller integration is Windows-only', () {}, skip: true);
    return;
  }

  group('controller with SQLite and managed Git', () {
    late Directory scratch;
    late String work;
    late String bare;
    late CommitPushExecutor executor;
    late SqliteDispatchStore store;
    late _BlockingWorker worker;
    late DispatchController controller;

    setUp(() async {
      scratch = await Directory.systemTemp.createTemp(
        'abyss dispatch controller ',
      );
      work = p.join(scratch.path, 'work repo');
      bare = p.join(scratch.path, 'remote.git');
      await _createRepository(work, bare, scratch.path);
      executor = CommitPushExecutor(
        gitExecutable: _gitExecutable(),
        managedWindows: true,
        timeout: const Duration(minutes: 1),
      );
      store = await SqliteDispatchStore.open(
        p.join(scratch.path, 'queue', 'queue.db'),
      );
      worker = _BlockingWorker();
      controller = DispatchController(
        store: store,
        identity: _Identity(),
        worker: worker,
        commit: ProcessDispatchGitAdapter(executor),
        commitExecutor: executor,
      );
      await controller.initialized;
    });

    tearDown(() async {
      controller.dispose();
      await store.close();
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // A Git or SQLite handle may still be releasing a file on Windows.
      }
    });

    test(
      'enqueue/cancel leaves the queue, then confirmation commits and pushes',
      () async {
        expect(controller.isReady, isTrue);

        final first = await controller.enqueue(
          requestId: 'cancel-first',
          title: 'First',
          prompt: 'do first',
          projectPath: work,
          spec: DispatchTaskSpec(
            goal: 'first goal',
            plannedFiles: const ['feature.txt'],
          ),
        );
        await controller.settle();
        expect(worker.runs, hasLength(1));
        expect(
          _task(controller, first.taskId).runState,
          DispatchRunState.running,
        );

        final second = await controller.enqueue(
          requestId: 'cancel-second',
          title: 'Second',
          prompt: 'do second',
          projectPath: work,
          spec: DispatchTaskSpec(goal: 'second goal'),
        );
        await controller.settle();
        final blocked = _task(controller, second.taskId);
        expect(blocked.runState, DispatchRunState.queued);
        expect(blocked.blockingTaskTitle, 'First');

        await controller.apply((scheduler) {
          return scheduler.cancelQueue(second.taskId);
        });
        await controller.settle();
        expect(
          _task(controller, second.taskId).runState,
          DispatchRunState.idle,
        );
        final persistedCancel = await store.transaction(
          (tx) => tx.task(second.taskId),
        );
        expect(persistedCancel?.runState, DispatchRunState.idle);

        // Completing the first attempt must not auto-start the cancelled task.
        await _finish(worker.runs.single);
        await controller.settle();
        expect(
          _task(controller, first.taskId).stage,
          DispatchStage.humanReview,
        );
        expect(worker.runs, hasLength(1));

        await controller.apply((scheduler) {
          return scheduler.sendBack(first.taskId, '补齐验收条件');
        });
        await controller.settle();
        expect(worker.runs, hasLength(2));
        expect(worker.runs.last.task.spec?.revisions, ['补齐验收条件']);
        await _finish(worker.runs.last);
        await controller.settle();
        await controller.apply((scheduler) {
          return scheduler.approveHumanReview(first.taskId);
        });
        expect(_task(controller, first.taskId).stage, DispatchStage.commitPush);

        await _write(work, 'feature.txt', 'feature\n');
        final preflight = await executor.preflight(repoPath: work);
        expect(preflight.changedPaths, ['feature.txt']);
        final plan = CommitPushPlan.confirm(
          preflight,
          paths: ['feature.txt'],
          message: 'dispatch: managed commit',
        );

        await controller.apply((scheduler) {
          return scheduler.confirmCommit(
            first.taskId,
            DispatchGitConfirmation(plan).encode(),
          );
        });
        await controller.settle();

        final delivered = _task(controller, first.taskId);
        expect(delivered.stage, DispatchStage.delivered);
        expect(delivered.runState, DispatchRunState.idle);
        expect(delivered.commitHash, await _rev(work, 'HEAD'));
        expect(
          await _rev(bare, 'refs/heads/main'),
          delivered.commitHash,
          reason: 'the bare upstream must receive the managed push',
        );
        expect(await _changedNames(work, delivered.commitHash!), [
          'feature.txt',
        ], reason: 'only the confirmed file may be committed');
        expect(
          await store.transaction((tx) => tx.lease(first.resourceKey)),
          isNull,
          reason: 'a confirmed result and proven exit release the lease',
        );
        expect(worker.runs, hasLength(2));
        expect(controller.error, isNull);
      },
    );
  });

  group('injected worker revisions', () {
    late Directory scratch;
    late SqliteDispatchStore store;
    late _BlockingWorker worker;
    late DispatchController controller;

    setUp(() async {
      scratch = await Directory.systemTemp.createTemp(
        'abyss dispatch revisions ',
      );
      store = await SqliteDispatchStore.open(p.join(scratch.path, 'queue.db'));
      worker = _BlockingWorker();
      controller = DispatchController(
        store: store,
        identity: _Identity(),
        worker: worker,
      );
      await controller.initialized;
    });

    tearDown(() async {
      controller.dispose();
      await store.close();
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // Best effort; SQLite may still be releasing a handle.
      }
    });

    test(
      'send back appends the revision the retried worker receives',
      () async {
        final task = await controller.enqueue(
          requestId: 'revisions',
          title: 'Revisions',
          prompt: 'implement',
          projectPath: 'repo-a',
          stages: DispatchStage.standard,
          spec: DispatchTaskSpec(
            goal: 'keep goal',
            plannedFiles: const ['lib/a.dart'],
            acceptanceCriteria: const ['tests'],
            revisions: const ['initial note'],
          ),
        );
        await controller.settle();
        expect(worker.runs, isEmpty, reason: 'plan review waits for a human');

        await controller.apply((scheduler) => scheduler.skip(task.taskId));
        await controller.settle();
        expect(worker.runs, hasLength(1));
        expect(worker.runs.last.task.stage, DispatchStage.implement);
        expect(worker.runs.last.task.spec?.revisions, ['initial note']);
        await _finish(worker.runs.last);
        await controller.settle();
        expect(_task(controller, task.taskId).stage, DispatchStage.aiReview);

        await controller.apply((scheduler) {
          return scheduler.queueStage(task.taskId);
        });
        await controller.settle();
        expect(worker.runs, hasLength(2));
        await _finish(worker.runs.last);
        await controller.settle();
        expect(_task(controller, task.taskId).stage, DispatchStage.humanReview);

        await controller.apply((scheduler) {
          return scheduler.sendBack(task.taskId, '  补充边界测试  ');
        });
        await controller.settle();

        expect(worker.runs, hasLength(3));
        final retried = worker.runs.last.task;
        expect(retried.stage, DispatchStage.implement);
        expect(retried.spec?.goal, 'keep goal');
        expect(retried.spec?.plannedFiles, ['lib/a.dart']);
        expect(retried.spec?.acceptanceCriteria, ['tests']);
        expect(retried.spec?.revisions, ['initial note', '补充边界测试']);
        expect(retried.history, contains('打回修改：补充边界测试'));

        final persisted = await store.transaction((tx) => tx.task(task.taskId));
        expect(persisted?.spec?.revisions, ['initial note', '补充边界测试']);
        expect(persisted?.activeAttemptId, retried.activeAttemptId);

        await _finish(worker.runs.last);
        await controller.settle();
        expect(_task(controller, task.taskId).stage, DispatchStage.aiReview);
      },
    );
  });

  group('widget commit confirmation', () {
    late Directory scratch;
    late String work;
    late String bare;
    late CommitPushExecutor executor;

    setUp(() async {
      scratch = await Directory.systemTemp.createTemp(
        'abyss dispatch confirm ',
      );
      work = p.join(scratch.path, 'work repo');
      bare = p.join(scratch.path, 'remote.git');
      await _createRepository(work, bare, scratch.path);
      executor = CommitPushExecutor(
        gitExecutable: _gitExecutable(),
        managedWindows: true,
        timeout: const Duration(minutes: 1),
      );
    });

    tearDown(() async {
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // Best effort on Windows.
      }
    });

    testWidgets(
      'the explicit confirmation holds the first second and commits the selection',
      (tester) async {
        late CommitPushPreflight preflight;
        await tester.runAsync(() async {
          await _write(work, 'feature.txt', 'feature\n');
          preflight = await executor.preflight(repoPath: work);
        });
        expect(preflight.changedPaths, ['feature.txt']);

        DispatchCommitSelection? selection;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    selection = await showCommitPushConfirmDialog(
                      context,
                      preview: DispatchCommitPreview.fromPreflight(
                        preflight,
                        taskPaths: preflight.changedPaths,
                      ),
                      initialMessage: 'feat: real commit',
                      repositoryWide: true,
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('确认提交推送'), findsOneWidget);

        // repositoryWide starts with nothing selected; select the real change.
        await tester.tap(find.text('feature.txt'));
        await tester.pump();
        FilledButton confirmButton() => tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, '确认提交并推送'),
        );
        expect(confirmButton().onPressed, isNull);

        await tester.pump(const Duration(milliseconds: 500));
        expect(
          confirmButton().onPressed,
          isNull,
          reason: 'the deliberate paste/confirmation guard is still holding',
        );
        await tester.pump(const Duration(milliseconds: 500));
        expect(confirmButton().onPressed, isNotNull);

        await tester.tap(find.widgetWithText(FilledButton, '确认提交并推送'));
        await tester.pump();
        expect(selection?.paths, ['feature.txt']);
        expect(selection?.message, 'feat: real commit');
        expect(selection?.push, isTrue);

        late CommitPushResult result;
        await tester.runAsync(() async {
          final plan = CommitPushPlan.confirm(
            preflight,
            paths: selection!.paths,
            message: selection!.message,
          );
          result = await executor.execute(plan: plan, push: selection!.push);
        });
        expect(result.pushed, isTrue);
        await tester.runAsync(() async {
          expect(await _rev(work, 'HEAD'), result.commitSha);
          expect(await _rev(bare, 'refs/heads/main'), result.commitSha);
          expect(await _changedNames(work, result.commitSha), ['feature.txt']);
        });
      },
    );
  });

  group('shared views demo isolation', () {
    late Directory scratch;
    late SqliteDispatchStore store;
    late _BlockingWorker worker;
    late DispatchController controller;

    setUp(() async {
      scratch = await Directory.systemTemp.createTemp('abyss dispatch views ');
      store = await SqliteDispatchStore.open(p.join(scratch.path, 'queue.db'));
      worker = _BlockingWorker();
      controller = DispatchController(
        store: store,
        identity: _Identity(),
        worker: worker,
      );
      await controller.initialized;
    });

    tearDown(() async {
      controller.dispose();
      await store.close();
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // Best effort on Windows.
      }
    });

    testWidgets('enqueue dialog is explicit and preserves its draft', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1000, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<DispatchTask?>? submitted;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => submitted = showDispatchEnqueueDialog(
                  context,
                  controller: controller,
                  projectPath: 'repo-a',
                  title: 'Draft title',
                  prompt: 'Draft body',
                ),
                child: const Text('Open draft'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open draft'));
      await tester.pumpAndSettle();
      expect(find.text('Draft title'), findsNWidgets(2));
      expect(find.text('Draft body'), findsOneWidget);
      expect(find.text('repo-a'), findsOneWidget);
      expect(controller.tasks, isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(await submitted, isNull);
      expect(controller.tasks, isEmpty);

      await tester.tap(find.text('Open draft'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('确认入队'));
        await controller.settle();
      });
      await tester.pumpAndSettle();
      expect(find.text('确认加入执行队列'), findsNothing);
      final task = (await submitted)!;
      expect(task.projectPath, 'repo-a');
      expect(task.prompt, 'Draft body');
      expect(task.spec?.goal, 'Draft title');
      expect(controller.tasks.single.requestId, isNotEmpty);
    });

    testWidgets(
      'two workbench views share demo state without touching the real queue',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final real = await tester.runAsync(
          () => controller.enqueue(
            requestId: 'real-ticket',
            title: 'Real ticket',
            prompt: 'real work',
            projectPath: 'repo-a',
            stages: DispatchStage.standard,
            spec: DispatchTaskSpec(goal: 'real goal'),
          ),
        );
        expect(real, isNotNull);
        await tester.runAsync(controller.settle);
        expect(worker.runs, isEmpty);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Row(
                children: [
                  Expanded(
                    child: DispatchWorkbenchPanel(controller: controller),
                  ),
                  Expanded(
                    child: DispatchWorkbenchPanel(controller: controller),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Real ticket'), findsNWidgets(2));

        await tester.tap(find.text('查看本地演示').first);
        await tester.pump();
        expect(
          find.text('演示模式 · 不启动任务、不执行 Git'),
          findsNWidgets(2),
          reason: 'both views share the controller demo state',
        );
        expect(find.text('完善搜索空态'), findsNWidgets(2));
        expect(find.text('Real ticket'), findsNothing);

        await tester.runAsync(() async {
          await expectLater(
            controller.enqueue(
              requestId: 'demo-blocked',
              title: 'Blocked',
              prompt: 'blocked',
              projectPath: 'repo-a',
              spec: DispatchTaskSpec(goal: 'blocked'),
            ),
            throwsStateError,
          );
          await expectLater(
            controller.apply((scheduler) {
              return scheduler.cancelQueue(real!.taskId);
            }),
            throwsStateError,
          );
        });
        expect(controller.tasks.map((task) => task.title), [
          'Real ticket',
        ], reason: 'demo interactions never enter the real SQLite queue');
        expect(worker.runs, isEmpty);

        await tester.tap(find.text('退出演示').first);
        await tester.pump();
        expect(find.text('Real ticket'), findsNWidgets(2));
        expect(find.text('完善搜索空态'), findsNothing);
      },
    );
  });
}
