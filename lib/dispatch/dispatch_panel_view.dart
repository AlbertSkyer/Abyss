import 'dart:async';

import 'package:flutter/material.dart';

import 'commit_push_executor.dart';
import 'dispatch_models.dart';

/// The host supplies the current snapshot and handles actions. This view does
/// not own a scheduler, start Workers or run Git.
class DispatchPanelView extends StatelessWidget {
  const DispatchPanelView({
    super.key,
    required this.tasks,
    this.onAction,
    this.onSendBack,
    this.onToggleDemo,
    this.isDemo = false,
  });

  final List<DispatchTask> tasks;
  final void Function(DispatchTask, DispatchAction)? onAction;
  final void Function(DispatchTask, String feedback)? onSendBack;
  final VoidCallback? onToggleDemo;
  final bool isDemo;

  @override
  Widget build(BuildContext context) {
    var running = 0;
    var queued = 0;
    var pending = 0;
    for (final task in tasks) {
      switch (task.runState) {
        case DispatchRunState.claimed:
        case DispatchRunState.running:
        case DispatchRunState.finalizing:
          running++;
        case DispatchRunState.queued:
          queued++;
        case DispatchRunState.idle:
        case DispatchRunState.waitingUser:
        case DispatchRunState.unknown:
        case DispatchRunState.failed:
          if (task.stage != DispatchStage.delivered) pending++;
        case DispatchRunState.cancelled:
          break;
      }
    }
    return Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
            child: Wrap(
              spacing: 12,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('执行中 $running'),
                Text('排队中 $queued'),
                Text('待处理 $pending'),
                if (onToggleDemo != null)
                  TextButton(
                    onPressed: onToggleDemo,
                    child: Text(isDemo ? '退出演示' : '查看本地演示'),
                  ),
                if (isDemo) const Text('演示模式 · 不启动任务、不执行 Git'),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: tasks.isEmpty
                ? const Center(child: Text('暂无调度任务'))
                : ListView.builder(
                    padding: const EdgeInsets.all(8),
                    itemCount: tasks.length,
                    itemBuilder: (context, index) {
                      final task = tasks[index];
                      return _TaskCard(
                        key: ValueKey(task.taskId),
                        task: task,
                        onAction: onAction,
                        onSendBack: onSendBack,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({
    super.key,
    required this.task,
    this.onAction,
    this.onSendBack,
  });

  final DispatchTask task;
  final void Function(DispatchTask, DispatchAction)? onAction;
  final void Function(DispatchTask, String)? onSendBack;

  Future<void> _showSpec(BuildContext context, DispatchTaskSpec spec) =>
      showDialog<void>(
        context: context,
        builder: (_) => _SpecPreviewDialog(spec: spec),
      );

  Future<void> _sendBack(BuildContext context) async {
    final feedback = await showDialog<String>(
      context: context,
      builder: (_) => const _FeedbackDialog(),
    );
    if (feedback != null && context.mounted) onSendBack?.call(task, feedback);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final actions = dispatchCardActions(task);
    final action = actions.primary.action;
    final secondary = actions.secondary.where(
      (a) => a != DispatchAction.sendBack,
    );
    final repo = task.projectPath
        .split(RegExp(r'[/\\]+'))
        .where((s) => s.isNotEmpty)
        .lastOrNull;
    final current = task.stages.indexOf(task.stage);
    final isAlert =
        task.runState == DispatchRunState.unknown ||
        task.runState == DispatchRunState.failed;
    final detail = switch (task.runState) {
      DispatchRunState.queued =>
        task.waitingReason ??
            (task.blockingTaskTitle == null
                ? '等待调度'
                : '等待「${task.blockingTaskTitle}」释放仓库'),
      DispatchRunState.unknown ||
      DispatchRunState.failed => task.lastError ?? '没有可用的错误详情',
      DispatchRunState.waitingUser => task.waitingReason,
      _ when task.stage == DispatchStage.delivered && task.commitHash != null =>
        'Commit ${_shortHash(task.commitHash!)}',
      _ => null,
    };
    final canOpenWorker =
        onAction != null &&
        task.workerSessionId != null &&
        task.runState == DispatchRunState.running;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: canOpenWorker
            ? () => onAction!(task, DispatchAction.openWorker)
            : null,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(task.title, style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (repo != null)
                    _Badge(icon: Icons.folder_outlined, label: repo),
                  _Badge(
                    icon: switch (task.runState) {
                      DispatchRunState.failed ||
                      DispatchRunState.unknown => Icons.warning_amber_outlined,
                      DispatchRunState.queued => Icons.schedule,
                      DispatchRunState.cancelled => Icons.cancel_outlined,
                      DispatchRunState.claimed ||
                      DispatchRunState.running ||
                      DispatchRunState.finalizing => Icons.play_circle_outline,
                      DispatchRunState.waitingUser => Icons.help_outline,
                      DispatchRunState.idle =>
                        task.stage == DispatchStage.delivered
                            ? Icons.check_circle_outline
                            : Icons.person_outline,
                    },
                    label: switch (task.runState) {
                      DispatchRunState.idle =>
                        task.stage == DispatchStage.delivered ? '交付完成' : '待人操作',
                      DispatchRunState.queued => '等待执行',
                      DispatchRunState.claimed => '启动准备',
                      DispatchRunState.running => '正在执行',
                      DispatchRunState.waitingUser => '等待用户',
                      DispatchRunState.finalizing => '正在收尾',
                      DispatchRunState.unknown => '状态未知',
                      DispatchRunState.failed => '执行异常',
                      DispatchRunState.cancelled => '已取消',
                    },
                    alert: isAlert,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final (index, stage) in task.stages.indexed)
                    _Badge(
                      icon:
                          index < current ||
                              (index == current &&
                                  stage == DispatchStage.delivered)
                          ? Icons.check_circle_outline
                          : index == current
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                      label: stage.label,
                      semantics:
                          index < current ||
                              (index == current &&
                                  stage == DispatchStage.delivered)
                          ? '已完成'
                          : index == current
                          ? '当前阶段'
                          : '未开始',
                      current: index == current,
                    ),
                ],
              ),
              if (detail != null) ...[
                const SizedBox(height: 8),
                Text(
                  detail,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: isAlert ? scheme.error : null,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton(
                    onPressed: action == null || onAction == null
                        ? null
                        : () => onAction!(task, action),
                    child: Text(actions.primary.label),
                  ),
                  if (actions.secondary.contains(DispatchAction.sendBack))
                    TextButton(
                      onPressed: onSendBack == null
                          ? null
                          : () => _sendBack(context),
                      child: const Text('打回修改'),
                    ),
                  if (task.spec case final spec?)
                    TextButton.icon(
                      onPressed: () => _showSpec(context, spec),
                      icon: const Icon(Icons.description_outlined, size: 16),
                      label: const Text('契约'),
                    ),
                  if (secondary.isNotEmpty)
                    PopupMenuButton<DispatchAction>(
                      tooltip: '更多操作',
                      enabled: onAction != null,
                      onSelected: (action) => onAction?.call(task, action),
                      itemBuilder: (_) => [
                        for (final action in secondary)
                          PopupMenuItem(
                            value: action,
                            child: Text(_secondaryLabel(action)),
                          ),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _secondaryLabel(DispatchAction action) => switch (action) {
  DispatchAction.cancelQueue => '取消排队',
  DispatchAction.cancelTask => '取消工单',
  DispatchAction.retryCheck => '重试检查',
  DispatchAction.skip => '跳过步骤',
  DispatchAction.verify => '需人工核验',
  _ => action.name,
};

String _shortHash(String hash) =>
    hash.length <= 8 ? hash : hash.substring(0, 8);

class _Badge extends StatelessWidget {
  const _Badge({
    required this.icon,
    required this.label,
    this.semantics,
    this.current = false,
    this.alert = false,
  });

  final IconData icon;
  final String label;
  final String? semantics;
  final bool current;
  final bool alert;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Semantics(
      label: semantics == null ? label : '$label：$semantics',
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: current
              ? scheme.primaryContainer
              : scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 13,
                color: alert
                    ? scheme.error
                    : current
                    ? scheme.onPrimaryContainer
                    : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: current
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Read-only structured view of the frozen contract. Long goals, paths and
/// feedback wrap and scroll without loading or modifying a source document.
class _SpecPreviewDialog extends StatelessWidget {
  const _SpecPreviewDialog({required this.spec});

  final DispatchTaskSpec spec;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('任务契约'),
    scrollable: true,
    content: SizedBox(
      width: 520,
      child: SelectionArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('范围模式：${spec.scopeMode.label}'),
            if (spec.sourceDocPath case final path?) Text('来源文档：$path'),
            _SpecSection(title: '目标', values: [spec.goal], numbered: false),
            _SpecSection(title: '计划修改范围', values: spec.plannedFiles),
            _SpecSection(title: '禁止触碰', values: spec.outOfScope),
            _SpecSection(title: '验收标准', values: spec.acceptanceCriteria),
            _SpecSection(title: '历次打回修改', values: spec.revisions),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}

class _SpecSection extends StatelessWidget {
  const _SpecSection({
    required this.title,
    required this.values,
    this.numbered = true,
  });

  final String title;
  final List<String> values;
  // Goals are prose; file lists and feedback read better numbered.
  final bool numbered;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        if (values.isEmpty)
          const Text('（无）')
        else
          for (final (index, value) in values.indexed)
            Text(numbered ? '${index + 1}. $value' : value),
      ],
    ),
  );
}

class _FeedbackDialog extends StatefulWidget {
  const _FeedbackDialog();

  @override
  State<_FeedbackDialog> createState() => _FeedbackDialogState();
}

class _FeedbackDialogState extends State<_FeedbackDialog> {
  String _feedback = '';

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('打回修改'),
    content: TextField(
      autofocus: true,
      maxLines: 3,
      decoration: const InputDecoration(labelText: '修改意见'),
      onChanged: (value) => setState(() => _feedback = value.trim()),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _feedback.isEmpty
            ? null
            : () => Navigator.pop(context, _feedback),
        child: const Text('确认打回'),
      ),
    ],
  );
}

/// Display data only; producing this preview does not authorize Git changes.
class DispatchCommitPreview {
  DispatchCommitPreview({
    required this.branch,
    required this.remote,
    required this.head,
    required Iterable<String> taskPaths,
  }) : taskPaths = List.unmodifiable(taskPaths.toSet());

  /// The caller must know which files belong to the task; a repository-wide
  /// preflight cannot establish ownership by itself.
  factory DispatchCommitPreview.fromPreflight(
    CommitPushPreflight preflight, {
    required Iterable<String> taskPaths,
  }) {
    final owned = taskPaths.toSet();
    return DispatchCommitPreview(
      branch: preflight.branch,
      remote: '${preflight.remoteName} · ${preflight.remoteRef}',
      head: preflight.headSha,
      taskPaths: preflight.changedPaths.where(owned.contains),
    );
  }

  final String branch;
  final String remote;
  final String head;
  final List<String> taskPaths;
}

typedef DispatchCommitSelection = ({
  List<String> paths,
  String message,
  bool push,
});

/// Shows an explicit, non-destructive confirmation. A real caller must build
/// a [CommitPushPlan] from the original preflight and revalidate before writes.
Future<DispatchCommitSelection?> showCommitPushConfirmDialog(
  BuildContext context, {
  DispatchCommitPreview? preview,
  CommitPushException? preflightError,
  DispatchTaskSpec? spec,
  required String initialMessage,
  bool isDemo = false,
  bool repositoryWide = false,
}) => showDialog<DispatchCommitSelection>(
  context: context,
  builder: (_) => _CommitDialog(
    preview: preview,
    error: preflightError,
    spec: spec,
    initialMessage: initialMessage,
    isDemo: isDemo,
    repositoryWide: repositoryWide,
  ),
);

class _CommitDialog extends StatefulWidget {
  const _CommitDialog({
    required this.preview,
    required this.error,
    required this.spec,
    required this.initialMessage,
    required this.isDemo,
    required this.repositoryWide,
  });

  final DispatchCommitPreview? preview;
  final CommitPushException? error;
  final DispatchTaskSpec? spec;
  final String initialMessage;
  final bool isDemo;

  /// The preview covers the repository, not only the task's paths: nothing is
  /// preselected, and the human must choose the files this commit carries.
  final bool repositoryWide;

  @override
  State<_CommitDialog> createState() => _CommitDialogState();
}

class _CommitDialogState extends State<_CommitDialog> {
  late final _scope = widget.spec?.checkScope(
    widget.preview?.taskPaths ?? const [],
  );
  late final _selected = <String>{
    if (!widget.repositoryWide)
      ...?(_scope?.inScope ?? widget.preview?.taskPaths),
  };
  late final _message = TextEditingController(text: widget.initialMessage);
  bool _push = true;
  Timer? _guard;
  bool _guardElapsed = false;

  @override
  void initState() {
    super.initState();
    if (widget.repositoryWide && widget.preview != null) {
      _guard = Timer(const Duration(seconds: 1), () {
        setState(() => _guardElapsed = true);
      });
    }
  }

  Widget _fileTile(
    String path,
    ColorScheme scheme, {
    bool highlight = false,
    bool blocked = false,
  }) => CheckboxListTile(
    title: Text(path),
    subtitle: highlight
        ? Text(
            blocked ? '超出契约范围 · 硬约束阻断' : '超出契约范围 · 需人工确认',
            style: TextStyle(color: scheme.error, fontWeight: FontWeight.w600),
          )
        : null,
    secondary: highlight
        ? Icon(Icons.warning_amber_outlined, color: scheme.error)
        : null,
    tileColor: highlight ? scheme.errorContainer.withValues(alpha: 0.3) : null,
    value: _selected.contains(path),
    dense: true,
    contentPadding: EdgeInsets.zero,
    onChanged: widget.error == null && !blocked
        ? (checked) => setState(() {
            if (checked == true) {
              _selected.add(path);
            } else {
              _selected.remove(path);
            }
          })
        : null,
  );

  @override
  void dispose() {
    _guard?.cancel();
    _message.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final preview = widget.preview;
    final error = widget.error;
    final outside = _scope?.outOfScope ?? const <String>[];
    final strictBlocked =
        widget.spec?.scopeMode == DispatchScopeMode.strict &&
        outside.isNotEmpty;
    final scheme = Theme.of(context).colorScheme;
    final warning = error?.reason == CommitPushFailure.dirtyIndex
        ? '暂存区非空或有冲突。请先手动处理；不会清空暂存区。'
        : error != null
        ? '预检失败：${error.message}'
        : preview == null
        ? '未取得预检结果，不能确认。'
        : preview.taskPaths.isEmpty
        ? '没有可确认的本任务改动文件。'
        : null;
    final allowed =
        warning == null &&
        !strictBlocked &&
        (!widget.repositoryWide || _guardElapsed) &&
        _selected.isNotEmpty &&
        _message.text.trim().isNotEmpty &&
        !_message.text.contains('\u0000');
    return AlertDialog(
      title: const Text('确认提交推送'),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.isDemo) ...[
              const Text('演示数据 · 不会创建提交或推送'),
              const SizedBox(height: 6),
            ],
            if (preview != null) ...[
              if (widget.repositoryWide)
                const Text('以下为仓库改动，不代表属于本工单。请核对后手动勾选。'),
              Text('分支：${preview.branch}'),
              Text('远端：${preview.remote}'),
              SelectableText('HEAD：${preview.head}'),
              if (widget.spec case final spec?) ...[
                const SizedBox(height: 4),
                Text('契约范围：${spec.scopeMode.label}'),
              ],
              const Divider(),
              if (_scope == null) ...[
                const Text('本任务改动文件'),
                for (final path in preview.taskPaths) _fileTile(path, scheme),
              ] else ...[
                Text('契约范围内文件（${_scope.inScope.length}）'),
                if (_scope.inScope.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 4),
                    child: Text('没有契约范围内的改动文件'),
                  ),
                for (final path in _scope.inScope) _fileTile(path, scheme),
                if (outside.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    '超出契约范围的文件（${outside.length}）',
                    style: TextStyle(
                      color: scheme.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  for (final path in outside)
                    _fileTile(
                      path,
                      scheme,
                      highlight: true,
                      blocked: strictBlocked,
                    ),
                ],
              ],
            ],
            if (strictBlocked) ...[
              const SizedBox(height: 8),
              Text(
                '硬约束：存在 ${outside.length} 个超出契约范围的文件，'
                '不能确认提交。请先移出这些改动或调整任务契约。',
                style: TextStyle(
                  color: scheme.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            if (warning != null)
              Text(warning, style: TextStyle(color: scheme.error)),
            const SizedBox(height: 8),
            TextField(
              controller: _message,
              decoration: const InputDecoration(labelText: 'Commit Message'),
              minLines: 1,
              maxLines: 3,
              onChanged: (_) => setState(() {}),
            ),
            SwitchListTile(
              title: const Text('同时推送到远端'),
              contentPadding: EdgeInsets.zero,
              value: _push,
              onChanged: (value) => setState(() => _push = value),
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
                  paths: List<String>.unmodifiable(
                    preview!.taskPaths.where(_selected.contains),
                  ),
                  message: _message.text.trim(),
                  push: _push,
                ))
              : null,
          child: Text(_push ? '确认提交并推送' : '仅本地提交'),
        ),
      ],
    );
  }
}
