import 'package:baocode/dispatch/commit_push_executor.dart';
import 'package:baocode/dispatch/dispatch_demo_panel.dart';
import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_panel_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

DispatchTask task(
  String title,
  DispatchStage stage, {
  DispatchRunState state = DispatchRunState.idle,
  String? waitingReason,
  String? blockingTaskTitle,
  String? lastError,
  String? commitHash,
  DispatchTaskSpec? spec,
  List<DispatchStage> stages = DispatchStage.lightweight,
}) => DispatchTask(
  taskId: title,
  requestId: title,
  enqueueSeq: 1,
  title: title,
  prompt: title,
  projectPath: r'D:\repo\sample',
  resourceKey: 'repo',
  stage: stage,
  runState: state,
  stages: stages,
  waitingReason: waitingReason,
  blockingTaskTitle: blockingTaskTitle,
  lastError: lastError,
  commitHash: commitHash,
  spec: spec,
);

Widget app(Widget panel) => MaterialApp(home: Scaffold(body: panel));
Finder button(String text) => find.widgetWithText(FilledButton, text);

DispatchCommitPreview preview({
  List<String> paths = const ['lib/task.dart', 'test/task_test.dart'],
}) => DispatchCommitPreview(
  branch: 'feature/task',
  remote: 'origin · refs/heads/feature/task',
  head: 'abcdef012345',
  taskPaths: paths,
);

DispatchTaskSpec spec({DispatchScopeMode mode = DispatchScopeMode.soft}) =>
    DispatchTaskSpec(
      goal: '让搜索空态可被键盘关闭',
      plannedFiles: const ['lib/search', 'test/search_test.dart'],
      outOfScope: const ['lib/core/secret.dart'],
      scopeMode: mode,
      acceptanceCriteria: const ['flutter test test/search_test.dart'],
      sourceDocPath: 'docs/search.md',
      revisions: const ['补充边界测试'],
    );

Future<void> openCommitDialog(
  WidgetTester tester, {
  required DispatchTaskSpec? taskSpec,
  required List<String> paths,
  void Function(DispatchCommitSelection?)? onResult,
}) async {
  await tester.pumpWidget(
    app(
      Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            final result = await showCommitPushConfirmDialog(
              context,
              preview: preview(paths: paths),
              spec: taskSpec,
              initialMessage: 'feat: task',
            );
            onResult?.call(result);
          },
          child: const Text('Open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'narrow vertical queue shows stage template, reasons and status',
    (tester) async {
      await tester.pumpWidget(
        app(
          Center(
            child: SizedBox(
              width: 266,
              child: DispatchPanelView(
                tasks: [
                  task(
                    'First',
                    DispatchStage.implement,
                    state: DispatchRunState.queued,
                    waitingReason: '等待执行名额',
                  ),
                  task(
                    'Second',
                    DispatchStage.aiReview,
                    state: DispatchRunState.running,
                    stages: DispatchStage.standard,
                  ),
                  task(
                    'Unknown',
                    DispatchStage.implement,
                    state: DispatchRunState.unknown,
                    lastError: '无法确认退出',
                  ),
                  task(
                    'Done',
                    DispatchStage.delivered,
                    commitHash: 'abcdef012345',
                  ),
                ],
                onAction: (_, _) {},
              ),
            ),
          ),
        ),
      );
      expect(find.byType(ListView), findsOneWidget);
      expect(find.text('执行中 1'), findsOneWidget);
      expect(find.text('排队中 1'), findsOneWidget);
      expect(find.text('待处理 1'), findsOneWidget);
      final first = find.byKey(const ValueKey('First'));
      final second = find.byKey(const ValueKey('Second'));
      expect(
        find.descendant(of: first, matching: find.text('方案评审')),
        findsNothing,
      );
      expect(
        find.descendant(of: second, matching: find.text('方案评审')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: first, matching: find.text('sample')),
        findsOneWidget,
      );
      expect(find.text('等待执行名额'), findsOneWidget);
      expect(tester.widget<FilledButton>(button('排队中')).onPressed, isNull);
      expect(tester.widget<FilledButton>(button('AI 审查中…')).onPressed, isNull);
      await tester.scrollUntilVisible(
        find.text('Commit abcdef01'),
        140,
        scrollable: find.byType(Scrollable),
      );
      expect(find.text('无法确认退出'), findsOneWidget);
      expect(find.text('Commit abcdef01'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('queue menu sends only the projected secondary action', (
    tester,
  ) async {
    final queued = task(
      'Queued',
      DispatchStage.implement,
      state: DispatchRunState.queued,
      blockingTaskTitle: 'Blocking task',
    );
    final events = <DispatchAction>[];
    await tester.pumpWidget(
      app(
        DispatchPanelView(
          tasks: [queued],
          onAction: (source, action) {
            expect(source, same(queued));
            events.add(action);
          },
        ),
      ),
    );
    expect(find.text('等待「Blocking task」释放仓库'), findsOneWidget);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('跳过步骤'), findsNothing);
    await tester.tap(find.text('取消排队'));
    await tester.pumpAndSettle();
    expect(events, [DispatchAction.cancelQueue]);
  });

  testWidgets(
    'commit card opens explicit confirmation with editable selection',
    (tester) async {
      DispatchCommitSelection? result;
      late final DispatchTask commit = task(
        'Ready to commit',
        DispatchStage.commitPush,
      );
      await tester.pumpWidget(
        app(
          Builder(
            builder: (context) => DispatchPanelView(
              tasks: [commit],
              onAction: (source, action) async {
                expect(source, same(commit));
                expect(action, DispatchAction.commitPush);
                result = await showCommitPushConfirmDialog(
                  context,
                  preview: preview(),
                  initialMessage: 'feat: task',
                );
              },
            ),
          ),
        ),
      );
      await tester.tap(button('提交并推送'));
      await tester.pumpAndSettle();
      expect(find.text('分支：feature/task'), findsOneWidget);
      expect(find.text('远端：origin · refs/heads/feature/task'), findsOneWidget);
      expect(find.text('HEAD：abcdef012345'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'feat: task',
      );
      final files = find.byType(CheckboxListTile);
      expect(
        tester.widgetList<CheckboxListTile>(files).map((tile) => tile.value),
        [true, true],
      );
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      await tester.tap(find.text('test/task_test.dart'));
      await tester.tap(find.text('同时推送到远端'));
      await tester.enterText(find.byType(TextField), 'feat: reviewed task');
      await tester.pumpAndSettle();
      await tester.tap(button('仅本地提交'));
      await tester.pumpAndSettle();
      expect(result?.paths, ['lib/task.dart']);
      expect(result?.message, 'feat: reviewed task');
      expect(result?.push, isFalse);
    },
  );

  for (final (reason, text) in [
    (CommitPushFailure.dirtyIndex, '暂存区非空或有冲突。请先手动处理；不会清空暂存区。'),
    (CommitPushFailure.gitFailed, '预检失败：test failure'),
  ]) {
    testWidgets(
      'preflight failure ${reason.name} disables both confirmation modes',
      (tester) async {
        await tester.pumpWidget(
          app(
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showCommitPushConfirmDialog(
                  context,
                  preview: preview(),
                  initialMessage: 'feat: task',
                  preflightError: CommitPushException(
                    stage: CommitPushStage.preflight,
                    reason: reason,
                    message: 'test failure',
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.text(text), findsOneWidget);
        expect(
          tester.widget<FilledButton>(button('确认提交并推送')).onPressed,
          isNull,
        );
        await tester.tap(find.text('同时推送到远端'));
        await tester.pumpAndSettle();
        expect(tester.widget<FilledButton>(button('仅本地提交')).onPressed, isNull);
      },
    );
  }

  testWidgets('contract badge opens a read-only preview of the spec', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(
        DispatchPanelView(
          tasks: [task('Contract', DispatchStage.humanReview, spec: spec())],
        ),
      ),
    );
    await tester.tap(find.widgetWithText(TextButton, '契约'));
    await tester.pumpAndSettle();
    expect(find.text('任务契约'), findsOneWidget);
    expect(find.text('范围模式：软约束'), findsOneWidget);
    expect(find.text('来源文档：docs/search.md'), findsOneWidget);
    expect(find.text('让搜索空态可被键盘关闭'), findsOneWidget);
    expect(find.text('1. lib/search'), findsOneWidget);
    expect(find.text('1. lib/core/secret.dart'), findsOneWidget);
    expect(find.text('1. flutter test test/search_test.dart'), findsOneWidget);
    expect(find.text('1. 补充边界测试'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    expect(find.text('任务契约'), findsNothing);
  });

  testWidgets('tasks without a spec do not offer a contract preview', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(DispatchPanelView(tasks: [task('Plain', DispatchStage.humanReview)])),
    );
    expect(find.widgetWithText(TextButton, '契约'), findsNothing);
  });

  testWidgets(
    'soft scope preselects declared files and flags out-of-scope ones',
    (tester) async {
      DispatchCommitSelection? result;
      await openCommitDialog(
        tester,
        taskSpec: spec(),
        paths: const [
          'lib/search/panel.dart',
          'lib/core/secret.dart',
          r'lib\search\state.dart',
        ],
        onResult: (value) => result = value,
      );
      expect(find.text('契约范围：软约束'), findsOneWidget);
      expect(find.text('契约范围内文件（2）'), findsOneWidget);
      expect(find.text('超出契约范围的文件（1）'), findsOneWidget);
      expect(find.text('超出契约范围 · 需人工确认'), findsOneWidget);
      final tiles = tester.widgetList<CheckboxListTile>(
        find.byType(CheckboxListTile),
      );
      expect(tiles.map((tile) => tile.value), [true, true, false]);
      expect(tiles.last.onChanged, isNotNull);
      expect(
        tester.widget<FilledButton>(button('确认提交并推送')).onPressed,
        isNotNull,
      );
      await tester.tap(find.text('lib/core/secret.dart'));
      await tester.pumpAndSettle();
      await tester.tap(button('确认提交并推送'));
      await tester.pumpAndSettle();
      // Selection follows the preflight order, as the caller revalidates by it.
      expect(result?.paths, [
        'lib/search/panel.dart',
        'lib/core/secret.dart',
        r'lib\search\state.dart',
      ]);
    },
  );

  testWidgets('strict scope blocks confirmation while files are out of scope', (
    tester,
  ) async {
    await openCommitDialog(
      tester,
      taskSpec: spec(mode: DispatchScopeMode.strict),
      paths: const ['lib/search/panel.dart', 'lib/core/secret.dart'],
    );
    expect(find.text('契约范围：硬约束'), findsOneWidget);
    expect(find.textContaining('硬约束：存在 1 个超出契约范围的文件'), findsOneWidget);
    expect(find.text('超出契约范围 · 硬约束阻断'), findsOneWidget);
    final tiles = tester.widgetList<CheckboxListTile>(
      find.byType(CheckboxListTile),
    );
    expect(tiles.map((tile) => tile.value), [true, false]);
    expect(tiles.last.onChanged, isNull);
    expect(tester.widget<FilledButton>(button('确认提交并推送')).onPressed, isNull);
  });

  testWidgets('strict scope confirms when every change is declared', (
    tester,
  ) async {
    await openCommitDialog(
      tester,
      taskSpec: spec(mode: DispatchScopeMode.strict),
      paths: const ['lib/search/panel.dart', 'test/search_test.dart'],
    );
    expect(find.text('超出契约范围的文件（0）'), findsNothing);
    expect(tester.widget<FilledButton>(button('确认提交并推送')).onPressed, isNotNull);
  });

  testWidgets('human review and send back use independent callbacks', (
    tester,
  ) async {
    final review = task('Review me', DispatchStage.humanReview);
    final events = <Object>[];
    await tester.pumpWidget(
      app(
        DispatchPanelView(
          tasks: [review],
          onAction: (source, action) => events.add((source, action)),
          onSendBack: (source, feedback) => events.add((source, feedback)),
        ),
      ),
    );
    await tester.tap(button('审 Diff'));
    await tester.tap(find.widgetWithText(TextButton, '打回修改'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(button('确认打回')).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '  补充错误处理  ');
    await tester.pumpAndSettle();
    await tester.tap(button('确认打回'));
    await tester.pumpAndSettle();
    expect(events, [(review, DispatchAction.reviewDiff), (review, '补充错误处理')]);
  });

  testWidgets('demo is opt-in and review reaches demo-only confirmation', (
    tester,
  ) async {
    final controller = DispatchDemoController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(app(DispatchDemoPanel(controller: controller)));
    expect(find.text('暂无调度任务'), findsOneWidget);
    await tester.tap(find.text('查看本地演示'));
    await tester.pumpAndSettle();
    await tester.tap(button('审 Diff'));
    await tester.pumpAndSettle();
    await tester.tap(button('模拟审查通过'));
    await tester.pumpAndSettle();
    await tester.tap(button('提交并推送'));
    await tester.pumpAndSettle();
    expect(find.text('演示数据 · 不会创建提交或推送'), findsOneWidget);
    expect(find.text('超出契约范围的文件（1）'), findsOneWidget);
  });

  testWidgets('shared demo controller preserves state across detach and redock', (
    tester,
  ) async {
    final controller = DispatchDemoController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      app(DispatchDemoPanel(key: const ValueKey('docked'), controller: controller)),
    );
    await tester.tap(find.text('查看本地演示'));
    await tester.pumpAndSettle();
    await tester.tap(button('审 Diff'));
    await tester.pumpAndSettle();
    await tester.tap(button('模拟审查通过'));
    await tester.pumpAndSettle();
    expect(find.text('提交并推送'), findsOneWidget);

    // Simulate detaching to a floating window (new widget instance) and redocking.
    await tester.pumpWidget(
      app(
        DispatchDemoPanel(key: const ValueKey('floating'), controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('提交并推送'), findsOneWidget);
    expect(find.text('退出演示'), findsOneWidget);
  });
}
