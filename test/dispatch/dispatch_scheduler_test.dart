import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_scheduler.dart';
import 'package:baocode/dispatch/dispatch_store.dart';
import 'package:baocode/dispatch/repo_identity.dart';

class _Identity implements RepoIdentityResolver {
  final keys = <String, String>{};
  final checks = <String>[];
  final occupied = <String>{};
  @override
  Future<String> resolve(String projectPath) async {
    checks.add(projectPath);
    if (occupied.contains(projectPath)) {
      throw RepoIdentityException(
        RepoIdentityFailure.sharingViolation,
        'Win32 error 32',
      );
    }
    return keys[projectPath] ?? projectPath;
  }
}

class _Worker implements DispatchWorkerAdapter, DispatchCommitAdapter {
  final started = <_Run>[];
  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    started.add((task: task, report: report));
    await _emit(
      started.last,
      DispatchEventKind.started,
      detail: 'worker-${task.activeAttemptId}',
    );
  }
}

typedef _Run = ({DispatchTask task, DispatchReport report});
const _ok = (outcome: DispatchOutcome.success, error: null, commitHash: null);

Future<bool> _emit(
  _Run run,
  DispatchEventKind kind, {
  String? detail,
  DispatchResult? result,
  bool unbound = false,
}) => run.report((
  attemptId: unbound ? null : run.task.activeAttemptId,
  kind: kind,
  detail: detail,
  result: result,
));

Future<void> _finish(_Run run, {String? commitHash}) async {
  expect(
    await _emit(
      run,
      DispatchEventKind.result,
      result: (
        outcome: DispatchOutcome.success,
        error: null,
        commitHash: commitHash,
      ),
    ),
    isTrue,
  );
  expect(await _emit(run, DispatchEventKind.exited), isTrue);
}

Future<DispatchTask> _add(
  DispatchScheduler scheduler,
  String id,
  String path, {
  List<DispatchStage> stages = DispatchStage.lightweight,
  DispatchTaskSpec? spec,
}) => scheduler.enqueue(
  requestId: id,
  title: 'task $id',
  prompt: 'identical instructions',
  projectPath: path,
  stages: stages,
  spec: spec,
);

Future<DispatchTask> _get(DispatchScheduler scheduler, String id) async =>
    (await scheduler.tasks()).singleWhere((task) => task.requestId == id);

void main() {
  late _Worker worker;
  late _Identity identity;
  late DispatchScheduler queue;

  setUp(() async {
    worker = _Worker();
    identity = _Identity()..keys['alias-a'] = 'a';
    queue = DispatchScheduler(
      store: SerialDispatchStore.memory(),
      identity: identity,
      worker: worker,
      commit: worker,
    );
    await queue.start();
  });

  test('concurrent requestId replay is idempotent, identical prompt with new ID is not', () async {
    final duplicates = await Future.wait(
      List.generate(8, (_) => _add(queue, 'same', 'a')),
    );
    final distinct = await _add(queue, 'different', 'a');
    await queue.settle();
    expect(duplicates.map((t) => t.taskId).toSet(), {duplicates.first.taskId});
    expect(distinct.taskId, isNot(duplicates.first.taskId));
    expect(await queue.tasks(), hasLength(2));
    expect(worker.started, hasLength(1));
  });

  test('FIFO across aliases; unrelated repos parallel; result alone cannot hand off', () async {
    await _add(queue, 'a1', 'a');
    await _add(queue, 'a2', 'alias-a');
    await _add(queue, 'b1', 'b');
    await _add(queue, 'c1', 'c');
    await queue.settle();
    expect(worker.started.map((r) => r.task.requestId), ['a1', 'b1']);
    expect((await _get(queue, 'a2')).blockingTaskTitle, 'task a1');
    expect((await _get(queue, 'c1')).waitingReason, '等待执行名额');
    final first = worker.started.first;
    expect(
      await _emit(first, DispatchEventKind.waitingUser, detail: 'permission'),
      isTrue,
    );
    expect((await _get(queue, 'a1')).runState, DispatchRunState.waitingUser);
    expect(await _emit(first, DispatchEventKind.result, result: _ok), isTrue);
    await queue.settle();
    expect(worker.started, hasLength(2));
    expect((await _get(queue, 'a1')).runState, DispatchRunState.finalizing);
    expect(await _emit(first, DispatchEventKind.exited), isTrue);
    await queue.settle();
    expect(worker.started.map((r) => r.task.requestId), ['a1', 'b1', 'c1']);
    expect((await _get(queue, 'a2')).blockingTaskTitle, 'task a1');
    await queue.cancelTask(first.task.taskId);
    await queue.settle();
    expect(worker.started, hasLength(3));
    await _finish(worker.started[1]);
    await queue.settle();
    expect(worker.started.last.task.requestId, 'a2');
    expect(await _emit(first, DispatchEventKind.exited), isFalse);
    final second = worker.started.last;
    expect(
      await _emit(second, DispatchEventKind.exited, unbound: true),
      isFalse,
    );
    expect((await _get(queue, 'a2')).runState, DispatchRunState.running);
  });

  test(
    'known exit without result frees capacity but keeps same-repo lease',
    () async {
      await _add(queue, 'a1', 'a');
      await _add(queue, 'a2', 'a');
      await _add(queue, 'b1', 'b');
      await _add(queue, 'c1', 'c');
      await queue.settle();
      final first = worker.started.first;
      await _emit(first, DispatchEventKind.exited);
      await _emit(first, DispatchEventKind.uncertain, detail: 'lost result');
      await queue.settle();
      expect(worker.started.map((r) => r.task.requestId), ['a1', 'b1', 'c1']);
      expect((await _get(queue, 'a1')).runState, DispatchRunState.unknown);
      expect((await _get(queue, 'a2')).blockingTaskTitle, 'task a1');
    },
  );

  test(
    'unknown stays locked until attested; cannot retry to bypass verification',
    () async {
      final first = await _add(queue, 'a1', 'a');
      await _add(queue, 'a2', 'a');
      await queue.settle();
      final run = worker.started.single;
      await _emit(run, DispatchEventKind.uncertain, detail: 'connection lost');
      await expectLater(queue.queueStage(first.taskId), throwsStateError);
      expect(await _emit(run, DispatchEventKind.result, result: _ok), isFalse);
      Future<void> verify(bool stopped) => queue.verifyUnknown(
        first.taskId,
        attemptId: run.task.activeAttemptId!,
        operator: 'operator',
        reason: 'checked tree',
        confirmedExited: stopped,
        reviewedChanges: true,
        succeeded: false,
      );
      await expectLater(verify(false), throwsStateError);
      await queue.settle();
      expect(worker.started, hasLength(1));
      await verify(true);
      await queue.settle();
      expect(worker.started, hasLength(1));
      expect((await _get(queue, 'a2')).blockingTaskTitle, 'task a1');
      expect((await _get(queue, 'a1')).history.last, contains('operator'));
      await queue.cancelTask(first.taskId);
      await queue.settle();
      expect(worker.started.last.task.requestId, 'a2');
      expect(await _emit(run, DispatchEventKind.exited), isFalse);
    },
  );

  for (final cancel in [false, true]) {
    test(
      'workspace stays with its owner until ${cancel ? 'cancellation' : 'delivery'}',
      () async {
        final first = await _add(
          queue,
          'first',
          'a',
          stages: DispatchStage.standard,
        );
        await queue.skip(first.taskId);
        await queue.settle();
        await _add(queue, 'second', 'alias-a');
        await _add(queue, 'other', 'b');
        await queue.settle();
        expect(worker.started.map((r) => r.task.requestId), ['first', 'other']);
        await expectLater(queue.cancelTask(first.taskId), throwsStateError);

        Future<void> expectBlocked(DispatchStage stage) async {
          await queue.settle();
          expect((await _get(queue, 'first')).stage, stage);
          final second = await _get(queue, 'second');
          expect(second.runState, DispatchRunState.queued);
          expect(second.blockingTaskTitle, 'task first');
          expect(second.waitingReason, '等待「task first」释放仓库');
          expect(
            worker.started.map((r) => r.task.requestId),
            isNot(contains('second')),
          );
        }

        await _finish(worker.started.first);
        await expectBlocked(DispatchStage.aiReview);
        await queue.skip(first.taskId);
        await expectBlocked(DispatchStage.humanReview);
        await queue.sendBack(first.taskId, 'revise');
        await expectBlocked(DispatchStage.implement);
        final redo = worker.started.last;
        expect(redo.task.taskId, first.taskId);
        expect(redo.task.stage, DispatchStage.implement);
        await _finish(redo);
        await queue.settle();
        await queue.skip(first.taskId);
        await queue.approveHumanReview(first.taskId);
        await expectBlocked(DispatchStage.commitPush);
        if (cancel) {
          await queue.cancelTask(first.taskId);
        } else {
          await queue.confirmCommit(first.taskId, 'confirmed');
          await expectBlocked(DispatchStage.commitPush);
          final commit = worker.started.last;
          expect(commit.task.taskId, first.taskId);
          expect(commit.task.stage, DispatchStage.commitPush);
          await _finish(commit, commitHash: 'abc123');
        }
        await queue.settle();
        final done = await _get(queue, 'first');
        if (cancel) {
          expect(done.runState, DispatchRunState.cancelled);
        } else {
          expect(done.stage, DispatchStage.delivered);
        }
        expect(worker.started.last.task.requestId, 'second');
        expect(
          (await _get(queue, 'second')).runState,
          DispatchRunState.running,
        );
        expect((await _get(queue, 'other')).runState, DispatchRunState.running);
      },
    );
  }

  test('first implementation after plan review follows repo FIFO', () async {
    final plan = await _add(queue, 'plan', 'a', stages: DispatchStage.standard);
    await queue.queueStage(plan.taskId);
    await queue.settle();
    await _add(queue, 'first-implementation', 'alias-a');
    await queue.settle();
    await _finish(worker.started.single);
    await queue.settle();
    expect(worker.started.last.task.requestId, 'first-implementation');
    final planned = await _get(queue, 'plan');
    expect(planned.stage, DispatchStage.implement);
    expect(planned.runState, DispatchRunState.idle);
    await queue.queueStage(plan.taskId);
    await queue.settle();
    expect(
      (await _get(queue, 'plan')).blockingTaskTitle,
      'task first-implementation',
    );
  });

  test('pausing a queued revision does not cancel the work order', () async {
    final first = await _add(queue, 'first', 'a');
    await queue.settle();
    await _finish(worker.started.single);
    await _add(queue, 'second', 'a');
    await _add(queue, 'other-b', 'b');
    await _add(queue, 'other-c', 'c');
    await queue.settle();
    await queue.sendBack(first.taskId, 'revise');
    await queue.cancelQueue(first.taskId);
    await _finish(
      worker.started.firstWhere((r) => r.task.requestId == 'other-b'),
    );
    await queue.settle();
    expect((await _get(queue, 'first')).runState, DispatchRunState.idle);
    expect((await _get(queue, 'second')).blockingTaskTitle, 'task first');
    await queue.queueStage(first.taskId);
    await queue.settle();
    expect(worker.started.last.task.taskId, first.taskId);
    expect((await _get(queue, 'second')).runState, DispatchRunState.queued);
  });

  test(
    'review rejection requeues same card with its feedback and a new attempt',
    () async {
      final initial = await _add(
        queue,
        'a',
        'a',
        stages: DispatchStage.standard,
      );
      expect(initial.stage, DispatchStage.planReview);
      await queue.skip(initial.taskId);
      await queue.settle();
      final first = worker.started.single;
      await _finish(first);
      await queue.settle();
      expect((await _get(queue, 'a')).stage, DispatchStage.aiReview);
      await queue.queueStage(initial.taskId);
      await queue.settle();
      await _finish(worker.started.last);
      await queue.settle();
      expect((await _get(queue, 'a')).stage, DispatchStage.humanReview);
      await queue.sendBack(initial.taskId, '补边界测试');
      await queue.settle();
      final redo = worker.started.last;
      expect(redo.task.taskId, initial.taskId);
      expect(redo.task.stage, DispatchStage.implement);
      expect(redo.task.activeAttemptId, isNot(first.task.activeAttemptId));
      expect(redo.task.history, contains('打回修改：补边界测试'));
      expect(await _emit(first, DispatchEventKind.exited), isFalse);
      await _finish(redo);
      await queue.settle();
      await queue.skip(initial.taskId);
      await queue.approveHumanReview(initial.taskId);
      expect((await _get(queue, 'a')).stage, DispatchStage.commitPush);
    },
  );

  test(
    'send back appends the feedback to the task contract for the retry',
    () async {
      final contract = DispatchTaskSpec(
        goal: '补齐搜索空态',
        plannedFiles: const ['lib/search'],
        acceptanceCriteria: const ['定向测试'],
        revisions: const ['首轮：补边界测试'],
      );
      final initial = await _add(
        queue,
        'spec',
        'a',
        stages: DispatchStage.standard,
        spec: contract,
      );
      expect(initial.spec?.goal, '补齐搜索空态');
      await queue.skip(initial.taskId);
      await queue.settle();
      await _finish(worker.started.single);
      await queue.settle();
      await queue.queueStage(initial.taskId);
      await queue.settle();
      await _finish(worker.started.last);
      await queue.settle();
      expect((await _get(queue, 'spec')).stage, DispatchStage.humanReview);

      await queue.sendBack(initial.taskId, '  修正空态边框  ');
      await queue.settle();
      final retried = worker.started.last.task;
      expect(retried.stage, DispatchStage.implement);
      expect(retried.spec?.goal, '补齐搜索空态');
      expect(retried.spec?.plannedFiles, ['lib/search']);
      expect(retried.spec?.acceptanceCriteria, ['定向测试']);
      expect(retried.spec?.revisions, ['首轮：补边界测试', '修正空态边框']);
      expect(retried.history, contains('打回修改：修正空态边框'));

      await _finish(worker.started.last);
      await queue.settle();
      expect((await _get(queue, 'spec')).stage, DispatchStage.aiReview);
      // A second round also goes through review before send-back is offered.
      await queue.queueStage(initial.taskId);
      await queue.settle();
      await _finish(worker.started.last);
      await queue.settle();
      expect((await _get(queue, 'spec')).stage, DispatchStage.humanReview);
      await queue.sendBack(initial.taskId, '再修正一次');
      await queue.settle();
      expect(worker.started.last.task.spec?.revisions, [
        '首轮：补边界测试',
        '修正空态边框',
        '再修正一次',
      ]);
    },
  );

  test('send back without a contract keeps the task unchanged', () async {
    final initial = await _add(
      queue,
      'plain',
      'a',
      stages: DispatchStage.standard,
    );
    await queue.skip(initial.taskId);
    await queue.settle();
    await _finish(worker.started.single);
    await queue.settle();
    await queue.queueStage(initial.taskId);
    await queue.settle();
    await _finish(worker.started.last);
    await queue.settle();
    expect((await _get(queue, 'plain')).stage, DispatchStage.humanReview);
    await queue.sendBack(initial.taskId, '补测试');
    await queue.settle();
    final retried = worker.started.last.task;
    expect(retried.spec, isNull);
    expect(retried.history, contains('打回修改：补测试'));
  });

  test(
    'identity is checked at enqueue and after claim; drift never starts Worker',
    () async {
      await _add(queue, 'hold', 'a');
      await queue.settle();
      await _add(queue, 'move', 'alias-a');
      identity.keys['alias-a'] = 'changed';
      final first = worker.started.single;
      await _finish(first);
      await queue.cancelTask(first.task.taskId);
      await queue.settle();
      expect(worker.started, hasLength(1));
      expect(identity.checks.where((path) => path == 'alias-a'), hasLength(2));
      expect((await _get(queue, 'move')).runState, DispatchRunState.failed);
    },
  );

  test('sharing conflict preserves FIFO and does not busy-retry', () async {
    await _add(queue, 'hold', 'a');
    await queue.settle();
    final conflict = await _add(queue, 'conflict', 'alias-a');
    await _add(queue, 'successor', 'a');
    identity.occupied.add('alias-a');
    final first = worker.started.single;
    await _finish(first);
    await queue.cancelTask(first.task.taskId);
    await queue.settle();
    expect(worker.started, hasLength(1));
    final blocked = await _get(queue, 'conflict');
    expect(blocked.waitingReason, dispatchExternalBlockedReason);
    expect(blocked.enqueueSeq, conflict.enqueueSeq);
    expect(
      dispatchCardActions(blocked).secondary,
      contains(DispatchAction.retryCheck),
    );
    await _add(queue, 'independent', 'b');
    await queue.settle();
    expect(worker.started.last.task.requestId, 'independent');
    expect(identity.checks.where((path) => path == 'alias-a'), hasLength(2));
    identity.occupied.clear();
    await queue.retryCheck(conflict.taskId);
    await queue.settle();
    expect(worker.started.last.task.requestId, 'conflict');
    expect(worker.started.last.task.enqueueSeq, conflict.enqueueSeq);
  });

  test(
    'primary button never dispatches from busy states; review offers send-back',
    () async {
      final task = await _add(queue, 'ui', 'a');
      DispatchCardActions project(
        DispatchRunState state, {
        DispatchStage? stage,
      }) => dispatchCardActions(task.copyWith(runState: state, stage: stage));
      for (final state in [
        DispatchRunState.queued,
        DispatchRunState.claimed,
        DispatchRunState.running,
        DispatchRunState.finalizing,
      ]) {
        expect(project(state).primary.action, isNull);
      }
      expect(project(DispatchRunState.queued).secondary, [
        DispatchAction.cancelQueue,
        DispatchAction.cancelTask,
      ]);
      expect(
        project(DispatchRunState.waitingUser).primary.action,
        DispatchAction.openWorker,
      );
      expect(
        project(DispatchRunState.unknown).primary.action,
        DispatchAction.verify,
      );
      final review = project(
        DispatchRunState.idle,
        stage: DispatchStage.humanReview,
      );
      expect(review.primary.action, DispatchAction.reviewDiff);
      expect(review.secondary, [
        DispatchAction.sendBack,
        DispatchAction.cancelTask,
      ]);
      expect(
        project(
          DispatchRunState.idle,
          stage: DispatchStage.delivered,
        ).primary.action,
        isNull,
      );
    },
  );

  group('task contract', () {
    test('JSON round trip and Markdown output retain the frozen contract', () {
      final contract = DispatchTaskSpec(
        goal: '实现搜索空态',
        plannedFiles: const ['lib/search', 'test/search_test.dart'],
        outOfScope: const ['lib/generated.dart'],
        scopeMode: DispatchScopeMode.strict,
        acceptanceCriteria: const ['定向测试通过', '界面可见'],
        sourceDocPath: 'docs/search.md',
        revisions: const ['补充错误处理'],
      );
      final restored = DispatchTaskSpec.fromJson(contract.toJson());
      expect(restored.toJson(), contract.toJson());
      final markdown = restored.toMarkdown();
      expect(markdown, contains('# 任务契约'));
      expect(markdown, contains('## 目标\n实现搜索空态'));
      expect(markdown, contains('- 范围模式：硬约束'));
      expect(markdown, contains('- 来源文档：docs/search.md'));
      expect(markdown, contains('### 计划修改范围\n- lib/search'));
      expect(markdown, contains('### 禁止触碰\n- lib/generated.dart'));
      expect(markdown, contains('- [ ] 定向测试通过'));
      expect(markdown, contains('1. 补充错误处理'));
    });

    test('minimal spec uses soft scope and immutable collections', () {
      final planned = ['lib/search'];
      final contract = DispatchTaskSpec(goal: 'scope', plannedFiles: planned);
      planned.add('docs');
      expect(contract.plannedFiles, ['lib/search']);
      expect(contract.scopeMode, DispatchScopeMode.soft);
      expect(
        () => contract.plannedFiles.add('elsewhere'),
        throwsUnsupportedError,
      );
      expect(() => contract.revisions.add('feedback'), throwsUnsupportedError);
      final restored = DispatchTaskSpec.fromJson({'goal': 'legacy'});
      expect(restored.scopeMode, DispatchScopeMode.soft);
      expect(restored.revisions, isEmpty);
      expect(restored.toMarkdown(), contains('## 历次打回修改\n（无）'));
    });

    test(
      'scope supports exact files, directory prefixes and forbidden paths',
      () {
        final contract = DispatchTaskSpec(
          goal: 'scope',
          plannedFiles: const ['lib/dispatch/', 'README.md'],
          outOfScope: const ['lib/dispatch/generated/'],
        );
        final report = contract.checkScope(const [
          r'.\lib\dispatch\panel.dart',
          'lib/dispatch/generated/file.dart',
          'README.md',
          'lib/dispatching/other.dart',
          'docs/other.md',
          'README.md',
        ]);
        expect(report.inScope, [r'.\lib\dispatch\panel.dart', 'README.md']);
        expect(report.outOfScope, [
          'lib/dispatch/generated/file.dart',
          'lib/dispatching/other.dart',
          'docs/other.md',
        ]);
        expect(() => report.inScope.add('file'), throwsUnsupportedError);
      },
    );

    test('path normalization is bounded and excludes use the same rules', () {
      final contract = DispatchTaskSpec(
        goal: 'scope',
        plannedFiles: const [r'lib\dispatch'],
        outOfScope: const ['lib/dispatch/no.dart'],
      );
      final report = contract.checkScope(const [
        'lib/dispatch/../outside.dart',
        './lib//dispatch/./a.dart',
        r'lib\dispatch\no.dart',
      ]);
      expect(report.inScope, ['./lib//dispatch/./a.dart']);
      expect(report.outOfScope, [
        'lib/dispatch/../outside.dart',
        r'lib\dispatch\no.dart',
      ]);
    });

    test('empty planned range permits files except forbidden paths', () {
      final report = DispatchTaskSpec(
        goal: 'scope',
        outOfScope: const ['docs'],
      ).checkScope(const ['lib/a.dart', 'docs/readme.md']);
      expect(report.inScope, ['lib/a.dart']);
      expect(report.outOfScope, ['docs/readme.md']);
    });

    test(
      'task JSON accepts absent spec and copyWith can replace or clear it',
      () {
        final task = DispatchTask(
          taskId: 'task-1',
          requestId: 'request-1',
          enqueueSeq: 1,
          title: 'Task',
          prompt: 'Prompt',
          projectPath: 'repo',
          resourceKey: 'repo',
          stage: DispatchStage.implement,
          runState: DispatchRunState.queued,
          stages: DispatchStage.lightweight,
          spec: DispatchTaskSpec(goal: 'Keep contract'),
        );
        expect(
          DispatchTask.fromJson(task.toJson()).spec?.goal,
          'Keep contract',
        );
        final legacy = task.toJson()..remove('spec');
        expect(DispatchTask.fromJson(legacy).spec, isNull);
        expect(task.copyWith().spec, same(task.spec));
        expect(task.copyWith(spec: () => null).spec, isNull);
        expect(
          task.copyWith(spec: () => DispatchTaskSpec(goal: 'new')).spec?.goal,
          'new',
        );
      },
    );
  });

  group('JSON recovery', () {
    late Directory journal;
    late SerialDispatchStore disk;

    setUp(() async {
      journal = await Directory.systemTemp.createTemp('dispatch-queue-');
      disk = await SerialDispatchStore.openJson(journal);
    });
    tearDown(() => journal.delete(recursive: true));

    test(
      'reopen after start intent: persisted result without exit stays unknown',
      () async {
        final before = DispatchScheduler(
          store: disk,
          identity: identity,
          worker: worker,
        );
        await before.start();
        await _add(before, 'active', 'a');
        await _add(before, 'waiting', 'a');
        await before.settle();
        await _emit(
          worker.started.single,
          DispatchEventKind.result,
          result: _ok,
        );
        await before.settle();
        final freshWorker = _Worker();
        final reopened = DispatchScheduler(
          store: await SerialDispatchStore.openJson(journal),
          identity: identity,
          worker: freshWorker,
        );
        await reopened.start(previousOwnerConfirmedExited: true);
        await reopened.settle();
        expect(freshWorker.started, isEmpty);
        expect(
          (await _get(reopened, 'active')).runState,
          DispatchRunState.unknown,
        );
        expect(
          (await _get(reopened, 'waiting')).runState,
          DispatchRunState.queued,
        );
      },
    );

    test(
      'reopen before intent: confirmed owner exit preserves FIFO sequence',
      () async {
        late DispatchTask initial;
        await disk.transaction((tx) {
          final seq = tx.nextSequence();
          final id = tx.nextAttemptId();
          initial = DispatchTask(
            taskId: 'fixture',
            requestId: 'pre-intent',
            enqueueSeq: seq,
            title: 'fixture',
            prompt: 'fixture',
            projectPath: 'a',
            resourceKey: 'a',
            stage: DispatchStage.implement,
            runState: DispatchRunState.claimed,
            stages: DispatchStage.lightweight,
            activeAttemptId: id,
          );
          tx.claim('a', DispatchLease(taskId: initial.taskId, attemptId: id));
          tx.putTask(initial);
        });
        final reopened = DispatchScheduler(
          store: await SerialDispatchStore.openJson(journal),
          identity: identity,
          worker: worker,
        );
        await reopened.start(previousOwnerConfirmedExited: true);
        await reopened.settle();
        expect(worker.started.single.task.enqueueSeq, initial.enqueueSeq);
        expect(
          worker.started.single.task.activeAttemptId,
          isNot(initial.activeAttemptId),
        );
      },
    );

    test(
      'review occupancy survives reopen and releases on cancellation',
      () async {
        await disk.transaction((tx) {
          for (final (id, state, stage) in [
            ('done', DispatchRunState.idle, DispatchStage.humanReview),
            ('next', DispatchRunState.queued, DispatchStage.implement),
          ]) {
            tx.putTask(
              DispatchTask(
                taskId: id,
                requestId: id,
                enqueueSeq: tx.nextSequence(),
                title: id,
                prompt: id,
                projectPath: 'a',
                resourceKey: 'a',
                stage: stage,
                runState: state,
                stages: DispatchStage.lightweight,
              ),
            );
          }
        });
        final reopened = DispatchScheduler(
          store: await SerialDispatchStore.openJson(journal),
          identity: identity,
          worker: worker,
        );
        await reopened.start();
        await reopened.settle();
        expect(worker.started, isEmpty);
        expect((await _get(reopened, 'next')).blockingTaskTitle, 'done');
        await reopened.cancelTask('done');
        await reopened.settle();
        expect(worker.started.single.task.taskId, 'next');
      },
    );

    test(
      'transaction rollback and corrupted latest snapshot fail closed',
      () async {
        expect(await disk.transaction((tx) => tx.nextSequence()), 1);
        await expectLater(
          disk.transaction<void>((tx) {
            tx.nextSequence();
            throw StateError('abort');
          }),
          throwsStateError,
        );
        expect(await disk.transaction((tx) => tx.nextSequence()), 2);
        await File.fromUri(journal.uri.resolve('snapshot-3.json'))
            .writeAsString('{broken');
        await expectLater(
          SerialDispatchStore.openJson(journal),
          throwsFormatException,
        );
      },
    );
  });
}
