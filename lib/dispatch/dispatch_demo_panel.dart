import 'dart:async';

import 'package:flutter/material.dart';

import 'dispatch_models.dart';
import 'dispatch_panel_view.dart';

/// Shared in-memory state for the demo dispatch panel so floating and docked
/// views always stay in sync across window detach/redock transitions.
class DispatchDemoController extends ChangeNotifier {
  static final DispatchDemoController shared = DispatchDemoController();

  bool _demo = false;
  List<DispatchTask> _tasks = const [];

  bool get isDemo => _demo;
  List<DispatchTask> get tasks => List.unmodifiable(_tasks);

  void toggleDemo() {
    _demo = !_demo;
    _tasks = _demo
        ? [
            _ticket(
              '1',
              '完善搜索空态',
              DispatchStage.humanReview,
              DispatchRunState.idle,
              spec: DispatchTaskSpec(
                goal: '搜索无结果时展示清晰空态引导与清空筛选按钮。',
                plannedFiles: const [
                  'lib/search_empty_state.dart',
                  'test/search_empty_state_test.dart',
                ],
                outOfScope: const ['lib/unrelated_helper.dart'],
                acceptanceCriteria: const [
                  '空结果展示引导文案与重置按钮',
                  'flutter test test/search_empty_state_test.dart 通过',
                ],
              ),
            ),
            _ticket(
              '2',
              '调整快捷键提示',
              DispatchStage.implement,
              DispatchRunState.queued,
              spec: DispatchTaskSpec(
                goal: '统一菜单栏与悬浮提示中的快捷键文案格式。',
                plannedFiles: const ['lib/shortcuts/shortcut_hints.dart'],
                acceptanceCriteria: const ['快捷键提示在不同主题下可读无截断'],
              ),
            ).copyWith(waitingReason: () => '等待「完善搜索空态」释放仓库'),
            _ticket(
              '3',
              '更新使用说明',
              DispatchStage.delivered,
              DispatchRunState.idle,
              spec: DispatchTaskSpec(
                goal: '补充工单调度三栏布局与提交确认窗说明。',
                plannedFiles: const ['docs/dispatch-layout-preset.md'],
                acceptanceCriteria: const ['文档与当前三栏布局一致'],
              ),
            ).copyWith(commitHash: () => 'd15ca7c401fe'),
          ]
        : const [];
    notifyListeners();
  }

  void replace(DispatchTask task) {
    _tasks = [
      for (final item in _tasks)
        if (item.taskId == task.taskId) task else item,
    ];
    notifyListeners();
  }

  void sendBack(DispatchTask task, String feedback) {
    final trimmed = feedback.trim();
    final updatedSpec = task.spec == null || trimmed.isEmpty
        ? task.spec
        : task.spec!.copyWith(revisions: [...task.spec!.revisions, trimmed]);
    replace(
      queued(
        task.copyWith(
          stage: DispatchStage.implement,
          spec: () => updatedSpec,
          historyEntry: '打回修改：$trimmed',
        ),
      ),
    );
  }

  DispatchTask queued(DispatchTask task) => task.copyWith(
    runState: DispatchRunState.queued,
    waitingReason: () => '本地演示不启动执行器',
  );

  DispatchTask _ticket(
    String id,
    String title,
    DispatchStage stage,
    DispatchRunState state, {
    DispatchTaskSpec? spec,
  }) => DispatchTask(
    taskId: id,
    requestId: id,
    enqueueSeq: int.parse(id),
    title: title,
    prompt: title,
    projectPath: '/demo/sample-repo',
    resourceKey: 'demo',
    stage: stage,
    runState: state,
    stages: DispatchStage.standard,
    spec: spec,
  );
}

/// The workbench intentionally has no real dispatch adapter wired up yet.
/// These fixtures and transitions are in-memory only.
class DispatchDemoPanel extends StatefulWidget {
  const DispatchDemoPanel({super.key, this.controller});

  final DispatchDemoController? controller;

  @override
  State<DispatchDemoPanel> createState() => _DispatchDemoPanelState();
}

class _DispatchDemoPanelState extends State<DispatchDemoPanel> {
  DispatchDemoController get _controller =>
      widget.controller ?? DispatchDemoController.shared;

  Future<void> _action(DispatchTask task, DispatchAction action) async {
    switch (action) {
      case DispatchAction.reviewDiff:
        final approved = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('演示 · 人工审查'),
            content: const Text('没有读取真实 Diff。可以模拟审查通过，预览下一步的提交确认。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('模拟审查通过'),
              ),
            ],
          ),
        );
        if (mounted && approved == true) {
          _controller.replace(task.copyWith(stage: task.nextStage));
        }
      case DispatchAction.commitPush:
        final selected = await showCommitPushConfirmDialog(
          context,
          preview: DispatchCommitPreview(
            branch: 'demo/search-empty-state',
            remote: 'origin · refs/heads/demo/search-empty-state',
            head: '3e04b48ee8dd9a2d3b9e703aa3521c06c5b8c047',
            taskPaths: const [
              'lib/search_empty_state.dart',
              'test/search_empty_state_test.dart',
              'lib/unrelated_helper.dart',
            ],
          ),
          spec: task.spec,
          initialMessage: 'demo: ${task.title}',
          isDemo: true,
        );
        if (mounted && selected != null) {
          _controller.replace(
            task.copyWith(
              stage: DispatchStage.delivered,
              commitHash: () => 'd15ca7c41c9b',
            ),
          );
        }
      case DispatchAction.cancelQueue:
        _controller.replace(
          task.copyWith(
            runState: DispatchRunState.idle,
            waitingReason: () => null,
          ),
        );
      case DispatchAction.cancelTask:
        _controller.replace(
          task.copyWith(
            runState: DispatchRunState.cancelled,
            waitingReason: () => null,
            blockingTaskTitle: () => null,
          ),
        );
      case DispatchAction.queue:
        _controller.replace(_controller.queued(task));
      default:
        break;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) => DispatchPanelView(
      tasks: _controller.tasks,
      isDemo: _controller.isDemo,
      onToggleDemo: _controller.toggleDemo,
      onAction: (task, action) => unawaited(_action(task, action)),
      onSendBack: _controller.sendBack,
    ),
  );
}
