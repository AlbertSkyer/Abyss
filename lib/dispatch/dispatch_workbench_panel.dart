import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../workspace/window_controls.dart';
import 'commit_push_executor.dart';
import 'dispatch_controller.dart';
import 'dispatch_demo_panel.dart';
import 'dispatch_git_adapter.dart';
import 'dispatch_models.dart';
import 'dispatch_panel_view.dart';

Future<DispatchTask?> showDispatchEnqueueDialog(
  BuildContext context, {
  DispatchController? controller,
  String? projectPath,
  String title = '',
  String prompt = '',
}) => showDialog<DispatchTask>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _EnqueueDialog(
    controller: controller ?? DispatchController.shared,
    path: projectPath ?? '',
    title: title,
    prompt: prompt,
  ),
);

class _EnqueueDialog extends StatefulWidget {
  const _EnqueueDialog({
    required this.controller,
    required this.path,
    required this.title,
    required this.prompt,
  });
  final DispatchController controller;
  final String path, title, prompt;

  @override
  State<_EnqueueDialog> createState() => _EnqueueDialogState();
}

class _EnqueueDialogState extends State<_EnqueueDialog> {
  final _form = GlobalKey<FormState>();
  late final _path = TextEditingController(text: widget.path);
  late String _title = widget.title;
  late String _prompt = widget.prompt;
  late String _goal = widget.title;
  String _planned = '', _excluded = '', _criteria = '';
  bool _standard = false, _busy = false;
  DispatchScopeMode _scope = DispatchScopeMode.soft;
  String? _error, _requestId;

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  Future<void> _browse() async {
    final path = await WindowControls.pickDirectory();
    if (mounted && path != null) _path.text = path;
  }

  List<String> _lines(String text) =>
      text.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final random = Random.secure();
      final id = _requestId ??= List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final task = await widget.controller.enqueue(
        requestId: id,
        title: _title.trim(),
        prompt: _prompt.trim(),
        projectPath: _path.text.trim(),
        stages: _standard ? DispatchStage.standard : DispatchStage.lightweight,
        spec: DispatchTaskSpec(
          goal: _goal.trim(),
          plannedFiles: _lines(_planned),
          outOfScope: _lines(_excluded),
          acceptanceCriteria: _lines(_criteria),
          scopeMode: _scope,
        ),
      );
      if (mounted) Navigator.pop(context, task);
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$error';
        });
      }
    }
  }

  Widget _field(
    String label,
    String initial,
    ValueChanged<String> change, {
    bool required = false,
    int lines = 1,
    String? hint,
  }) => TextFormField(
    enabled: !_busy,
    initialValue: initial,
    minLines: lines,
    maxLines: lines == 1 ? 1 : 4,
    decoration: InputDecoration(labelText: label, hintText: hint),
    onChanged: change,
    validator: required
        ? (s) => s == null || s.trim().isEmpty ? '请填写$label' : null
        : null,
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.controller, widget.controller.demo]),
    builder: (context, _) => PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: const Text('确认加入执行队列'),
        scrollable: true,
        content: SizedBox(
          width: 500,
          child: Form(
            key: _form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('确认后，轻量工单可直接启动后台 Worker。请选择可信的本地 Git 仓库根目录。'),
                _field('标题', widget.title, (s) => _title = s, required: true),
                TextFormField(
                  controller: _path,
                  enabled: !_busy,
                  validator: (s) =>
                      s == null || s.trim().isEmpty ? '请填写项目路径' : null,
                  decoration: InputDecoration(
                    labelText: '项目路径',
                    suffixIcon: WindowControls.canPickDirectory
                        ? IconButton(
                            tooltip: '选择目录',
                            onPressed: _busy ? null : _browse,
                            icon: const Icon(Icons.folder_open),
                          )
                        : null,
                  ),
                ),
                _field(
                  '提示词',
                  widget.prompt,
                  (s) => _prompt = s,
                  required: true,
                  lines: 2,
                ),
                DropdownButtonFormField<bool>(
                  initialValue: _standard,
                  decoration: const InputDecoration(labelText: '阶段模板'),
                  items: const [
                    DropdownMenuItem(value: false, child: Text('轻量')),
                    DropdownMenuItem(value: true, child: Text('标准')),
                  ],
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _standard = v!),
                ),
                _field(
                  '目标',
                  widget.title,
                  (s) => _goal = s,
                  required: true,
                  lines: 2,
                ),
                _field(
                  '计划改动文件',
                  '',
                  (s) => _planned = s,
                  lines: 2,
                  hint: '仓库相对路径，每行一项',
                ),
                _field(
                  '明确不改范围',
                  '',
                  (s) => _excluded = s,
                  lines: 2,
                  hint: '仓库相对路径，每行一项',
                ),
                _field(
                  '验收条件',
                  '',
                  (s) => _criteria = s,
                  lines: 2,
                  hint: '每行一项',
                ),
                DropdownButtonFormField<DispatchScopeMode>(
                  initialValue: _scope,
                  decoration: const InputDecoration(labelText: '越界模式'),
                  items: [
                    for (final scope in DispatchScopeMode.values)
                      DropdownMenuItem(value: scope, child: Text(scope.label)),
                  ],
                  onChanged: _busy ? null : (v) => setState(() => _scope = v!),
                ),
                if (widget.controller.error case final error?)
                  Text('队列不可用：$error'),
                if (widget.controller.demo.isDemo) const Text('请退出演示后再加入真实队列。'),
                if (_error case final error?)
                  Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed:
                _busy ||
                    !widget.controller.isReady ||
                    widget.controller.demo.isDemo
                ? null
                : _submit,
            child: Text(_busy ? '正在入队…' : '确认入队'),
          ),
        ],
      ),
    ),
  );
}

class DispatchWorkbenchPanel extends StatefulWidget {
  const DispatchWorkbenchPanel({super.key, this.controller, this.projectPath});
  final DispatchController? controller;
  final String? projectPath;

  @override
  State<DispatchWorkbenchPanel> createState() => _DispatchWorkbenchPanelState();
}

class _DispatchWorkbenchPanelState extends State<DispatchWorkbenchPanel> {
  DispatchController get _controller =>
      widget.controller ?? DispatchController.shared;
  bool _busy = false;

  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('队列操作未完成'),
            scrollable: true,
            content: Text('$error'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, Widget body, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          scrollable: true,
          content: body,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _action(DispatchTask task, DispatchAction action) async {
    switch (action) {
      case DispatchAction.queue:
      case DispatchAction.retry:
        await _controller.apply((s) => s.queueStage(task.taskId));
      case DispatchAction.skip:
        await _controller.apply((s) => s.skip(task.taskId));
      case DispatchAction.cancelQueue:
        await _controller.apply((s) => s.cancelQueue(task.taskId));
      case DispatchAction.cancelTask:
        final approved = await _confirm(
          '取消工单 · ${task.title}',
          const Text('取消后，同仓库的下一张工单可以开始。请先检查并处理当前工单留下的改动；取消不会撤销文件改动或提交。'),
          '确认取消工单',
        );
        if (approved && mounted) {
          await _controller.apply((s) => s.cancelTask(task.taskId));
        }
      case DispatchAction.retryCheck:
        await _controller.apply((s) => s.retryCheck(task.taskId));
      case DispatchAction.retryPush:
        final approved = await _confirm(
          '重试推送',
          Text('仅重试已记录的提交 ${task.commitHash}，不会创建新提交。'),
          '确认重试',
        );
        if (approved && mounted) {
          await _controller.apply((s) => s.retryPush(task.taskId));
        }
      case DispatchAction.reviewDiff:
        final changes = await _executor.previewDiff(repoPath: task.projectPath);
        if (!mounted) return;
        final approved = await _confirm(
          '人工审查 · ${task.title}',
          SizedBox(
            width: 580,
            child: SelectionArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('下列为仓库当前改动。补丁不含未跟踪文件；请另外核对其内容。'),
                  const SizedBox(height: 8),
                  Text(changes.changedPaths.join('\n')),
                  if (changes.patch.isNotEmpty) Text(changes.patch),
                  if (changes.truncated) const Text('补丁已截断；请在仓库中核对其余改动。'),
                ],
              ),
            ),
          ),
          '确认审查通过',
        );
        if (approved && mounted) {
          await _controller.apply((s) => s.approveHumanReview(task.taskId));
        }
      case DispatchAction.commitPush:
        await _commit(task);
      case DispatchAction.verify:
        final result = await showDialog<_Attestation>(
          context: context,
          builder: (_) => _VerifyDialog(task: task),
        );
        if (result != null && mounted) {
          await _controller.apply(
            (s) => s.verifyUnknown(
              task.taskId,
              attemptId: task.activeAttemptId!,
              operator: result.operator,
              reason: result.reason,
              confirmedExited: true,
              reviewedChanges: true,
              succeeded: result.succeeded,
              commitHash: result.hash,
            ),
          );
        }
      case DispatchAction.openWorker:
        await _confirm(
          '后台执行',
          Text('受管 Worker 不提供交互会话。\n${task.workerSessionId ?? ''}'),
          '关闭',
        );
      case DispatchAction.sendBack:
        // DispatchPanelView collects feedback before invoking onSendBack.
        break;
    }
  }

  CommitPushExecutor get _executor =>
      _controller.commitExecutor ?? (throw StateError('Git 执行器不可用'));

  Future<void> _commit(DispatchTask task) async {
    final CommitPushPreflight preflight;
    try {
      preflight = await _executor.prepare(repoPath: task.projectPath);
    } on CommitPushException catch (error) {
      if (mounted) {
        await showCommitPushConfirmDialog(
          context,
          preflightError: error,
          initialMessage: task.title,
        );
      }
      return;
    }
    if (!mounted) return;
    final selection = await showCommitPushConfirmDialog(
      context,
      preview: DispatchCommitPreview.fromPreflight(
        preflight,
        taskPaths: preflight.changedPaths,
      ),
      initialMessage: task.title,
      spec: task.spec,
      repositoryWide: true,
    );
    if (selection == null || !mounted) return;
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: selection.paths,
      message: selection.message,
    );
    await _controller.apply(
      (s) => s.confirmCommit(
        task.taskId,
        DispatchGitConfirmation(plan, push: selection.push).encode(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_controller, _controller.demo]),
    builder: (context, _) {
      final demo = _controller.demo;
      if (demo.isDemo) return DispatchDemoPanel(controller: demo);
      final enabled = !_busy && _controller.isReady;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_controller.error case final error?)
            Material(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  '队列已停用：$error',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              icon: const Icon(Icons.add),
              label: const Text('新建工单…'),
              onPressed: enabled
                  ? () => _perform(() async {
                      await showDispatchEnqueueDialog(
                        context,
                        controller: _controller,
                        projectPath: widget.projectPath,
                      );
                    })
                  : null,
            ),
          ),
          Expanded(
            child: DispatchPanelView(
              tasks: _controller.tasks,
              onToggleDemo: demo.toggleDemo,
              onAction: enabled
                  ? (task, action) =>
                        unawaited(_perform(() => _action(task, action)))
                  : null,
              onSendBack: enabled
                  ? (task, feedback) => unawaited(
                      _perform(
                        () => _controller.apply(
                          (s) => s.sendBack(task.taskId, feedback),
                        ),
                      ),
                    )
                  : null,
            ),
          ),
        ],
      );
    },
  );
}

typedef _Attestation = ({
  String operator,
  String reason,
  bool succeeded,
  String? hash,
});

class _VerifyDialog extends StatefulWidget {
  const _VerifyDialog({required this.task});
  final DispatchTask task;
  @override
  State<_VerifyDialog> createState() => _VerifyDialogState();
}

class _VerifyDialogState extends State<_VerifyDialog> {
  String _operator = '', _reason = '', _hash = '';
  bool _exited = false, _reviewed = false, _succeeded = false;

  @override
  Widget build(BuildContext context) {
    final commit = widget.task.stage == DispatchStage.commitPush;
    final validHash = RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$')
        .hasMatch(_hash);
    final allowed =
        _exited &&
        _reviewed &&
        _operator.isNotEmpty &&
        _reason.isNotEmpty &&
        (!commit || (_hash.isEmpty ? !_succeeded : validHash));
    return AlertDialog(
      title: const Text('人工核验 · 解除仓库锁'),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('尝试：${widget.task.activeAttemptId}。只有实际核对后才可解除锁；不会自动重试此工单。'),
            TextField(
              decoration: const InputDecoration(labelText: '核验人'),
              onChanged: (s) => setState(() => _operator = s.trim()),
            ),
            TextField(
              decoration: const InputDecoration(labelText: '核验依据'),
              onChanged: (s) => setState(() => _reason = s.trim()),
            ),
            CheckboxListTile(
              title: const Text('已确认执行进程及其子进程全部退出'),
              value: _exited,
              onChanged: (v) => setState(() => _exited = v!),
            ),
            CheckboxListTile(
              title: const Text('已核对工作区改动及本阶段结果'),
              value: _reviewed,
              onChanged: (v) => setState(() => _reviewed = v!),
            ),
            SwitchListTile(
              title: Text(commit ? '已核实提交及所需推送成功' : '此阶段确认成功'),
              value: _succeeded,
              onChanged: (v) => setState(() => _succeeded = v),
            ),
            if (commit)
              TextField(
                decoration: const InputDecoration(
                  labelText: '已核实的完整 Commit SHA（成功时必填）',
                ),
                onChanged: (s) =>
                    setState(() => _hash = s.trim().toLowerCase()),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: allowed
              ? () => Navigator.pop(context, (
                  operator: _operator,
                  reason: _reason,
                  succeeded: _succeeded,
                  hash: _hash.isEmpty ? null : _hash,
                ))
              : null,
          child: const Text('确认核验'),
        ),
      ],
    );
  }
}
