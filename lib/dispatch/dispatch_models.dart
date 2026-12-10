enum DispatchStage {
  planReview('方案评审'),
  implement('实施'),
  aiReview('AI 审查'),
  humanReview('人工审查'),
  commitPush('提交推送'),
  delivered('已交付');

  const DispatchStage(this.label);
  final String label;

  static const standard = values;
  static const lightweight = [implement, humanReview, commitPush, delivered];
}

enum DispatchRunState {
  idle,
  queued,
  claimed,
  running,
  waitingUser,
  finalizing,
  unknown,
  failed,
  cancelled,
}

enum DispatchAction {
  queue,
  reviewDiff,
  commitPush,
  retryPush,
  retry,
  retryCheck,
  verify,
  openWorker,
  cancelQueue,
  cancelTask,
  sendBack,
  skip,
}

typedef DispatchButton = ({String label, DispatchAction? action});

typedef DispatchCardActions = ({
  DispatchButton primary,
  List<DispatchAction> secondary,
});

/// How strongly a [DispatchTaskSpec] restricts the files a Worker may change.
enum DispatchScopeMode {
  /// Warn about changes outside the declared files, but let a human include
  /// them in the review and the commit confirmation.
  soft('软约束'),

  /// Treat changes outside the declared files as out of scope and block the
  /// commit confirmation while such changes remain.
  strict('硬约束');

  const DispatchScopeMode(this.label);

  final String label;
}

typedef DispatchScopeReport = ({List<String> inScope, List<String> outOfScope});

/// The immutable contract a Dispatch task is enqueued with. [revisions]
/// records human send-back feedback so a retried Worker inherits the same
/// boundaries and the reasons it was sent back.
class DispatchTaskSpec {
  DispatchTaskSpec({
    required this.goal,
    Iterable<String> plannedFiles = const [],
    Iterable<String> outOfScope = const [],
    this.scopeMode = DispatchScopeMode.soft,
    Iterable<String> acceptanceCriteria = const [],
    this.sourceDocPath,
    Iterable<String> revisions = const [],
  }) : plannedFiles = List.unmodifiable(plannedFiles),
       outOfScope = List.unmodifiable(outOfScope),
       acceptanceCriteria = List.unmodifiable(acceptanceCriteria),
       revisions = List.unmodifiable(revisions);

  final String goal;
  final List<String> plannedFiles;
  final List<String> outOfScope;
  final DispatchScopeMode scopeMode;
  final List<String> acceptanceCriteria;
  final String? sourceDocPath;
  final List<String> revisions;

  /// Normalizes a repository-relative path for scope matching: `/`
  /// separators, no `.` segments, no trailing `/`.
  static String normalizePath(String path) {
    final value = path.replaceAll(r'\', '/');
    final segments = <String>[];
    for (final segment in value.split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..' && segments.isNotEmpty && segments.last != '..') {
        segments.removeLast();
      } else {
        segments.add(segment);
      }
    }
    return '${value.startsWith('/') ? '/' : ''}${segments.join('/')}';
  }

  // Windows checkouts treat path case as insignificant; match that way and
  // keep the caller's original spelling in the report.
  static String _key(String path) => normalizePath(path).toLowerCase();

  /// Whether [file] is [pattern] itself or lives under it. A declared file
  /// matches that exact path; a declared directory matches its subtree.
  static bool _covers(String pattern, String file) =>
      file == pattern || file.startsWith('$pattern/');

  /// Splits [changedFiles] into files declared by the contract and files
  /// outside it. An [outOfScope] entry always wins, even inside a planned
  /// directory. With no [plannedFiles] the contract does not restrict paths
  /// except for explicit [outOfScope] entries. Returned paths keep their
  /// original spelling and order; duplicates are dropped.
  DispatchScopeReport checkScope(Iterable<String> changedFiles) {
    final planned = [
      for (final path in plannedFiles)
        if (_key(path).isNotEmpty) _key(path),
    ];
    final blocked = [
      for (final path in outOfScope)
        if (_key(path).isNotEmpty) _key(path),
    ];
    final inside = <String>[];
    final outside = <String>[];
    final seen = <String>{};
    for (final raw in changedFiles) {
      final key = _key(raw);
      if (key.isEmpty || !seen.add(key)) continue;
      final declared = planned.isEmpty || planned.any((p) => _covers(p, key));
      final forbidden = blocked.any((p) => _covers(p, key));
      (declared && !forbidden ? inside : outside).add(raw);
    }
    return (
      inScope: List<String>.unmodifiable(inside),
      outOfScope: List<String>.unmodifiable(outside),
    );
  }

  DispatchTaskSpec copyWith({
    String? goal,
    Iterable<String>? plannedFiles,
    Iterable<String>? outOfScope,
    DispatchScopeMode? scopeMode,
    Iterable<String>? acceptanceCriteria,
    String? Function()? sourceDocPath,
    Iterable<String>? revisions,
  }) => DispatchTaskSpec(
    goal: goal ?? this.goal,
    plannedFiles: plannedFiles ?? this.plannedFiles,
    outOfScope: outOfScope ?? this.outOfScope,
    scopeMode: scopeMode ?? this.scopeMode,
    acceptanceCriteria: acceptanceCriteria ?? this.acceptanceCriteria,
    sourceDocPath: sourceDocPath == null ? this.sourceDocPath : sourceDocPath(),
    revisions: revisions ?? this.revisions,
  );

  Map<String, Object?> toJson() => {
    'goal': goal,
    'plannedFiles': plannedFiles,
    'outOfScope': outOfScope,
    'scopeMode': scopeMode.name,
    'acceptanceCriteria': acceptanceCriteria,
    'sourceDocPath': sourceDocPath,
    'revisions': revisions,
  };

  factory DispatchTaskSpec.fromJson(Map<String, dynamic> json) =>
      DispatchTaskSpec(
        goal: json['goal'] as String? ?? '',
        plannedFiles:
            (json['plannedFiles'] as List?)?.cast<String>() ?? const [],
        outOfScope: (json['outOfScope'] as List?)?.cast<String>() ?? const [],
        scopeMode:
            DispatchScopeMode.values.asNameMap()[json['scopeMode']] ??
            DispatchScopeMode.soft,
        acceptanceCriteria:
            (json['acceptanceCriteria'] as List?)?.cast<String>() ?? const [],
        sourceDocPath: json['sourceDocPath'] as String?,
        revisions: (json['revisions'] as List?)?.cast<String>() ?? const [],
      );

  /// Renders the contract as plain Markdown for a preview or a stored
  /// `specs/<taskId>.md` snapshot. Storage stays outside the target repo.
  String toMarkdown() {
    final source = sourceDocPath?.trim();
    final out = StringBuffer()
      ..writeln('# 任务契约')
      ..writeln()
      ..writeln('## 目标')
      ..writeln(goal.trim().isEmpty ? '（未填写）' : goal.trim())
      ..writeln()
      ..writeln('## 范围')
      ..writeln('- 范围模式：${scopeMode.label}');
    if (source != null && source.isNotEmpty) {
      out.writeln('- 来源文档：$source');
    }
    out
      ..writeln()
      ..writeln('### 计划修改范围')
      ..writeln(_bullets(plannedFiles, '- '))
      ..writeln()
      ..writeln('### 禁止触碰')
      ..writeln(_bullets(outOfScope, '- '))
      ..writeln()
      ..writeln('## 验收标准')
      ..writeln(_bullets(acceptanceCriteria, '- [ ] '))
      ..writeln()
      ..writeln('## 历次打回修改')
      ..writeln(
        revisions.isEmpty
            ? '（无）'
            : [
                for (final (index, revision) in revisions.indexed)
                  '${index + 1}. $revision',
              ].join('\n'),
      );
    return out.toString();
  }

  static String _bullets(List<String> values, String bullet) => values.isEmpty
      ? '$bullet（未声明）'
      : [for (final value in values) '$bullet$value'].join('\n');
}

class DispatchTask {
  DispatchTask({
    required this.taskId,
    required this.requestId,
    required this.enqueueSeq,
    required this.title,
    required this.prompt,
    required this.projectPath,
    required this.resourceKey,
    required this.stage,
    required this.runState,
    required Iterable<DispatchStage> stages,
    this.activeAttemptId,
    this.waitingReason,
    this.blockingTaskTitle,
    this.lastError,
    this.commitHash,
    this.workerSessionId,
    this.commitIntent,
    this.spec,
    Iterable<String> history = const [],
  }) : stages = List.unmodifiable(stages),
       history = List.unmodifiable(history);

  final String taskId;
  final String requestId;
  final int enqueueSeq;
  final String title;
  final String prompt;
  final String projectPath;
  final String resourceKey;
  final DispatchStage stage;
  final DispatchRunState runState;
  final List<DispatchStage> stages;
  final String? activeAttemptId;
  final String? waitingReason;
  final String? blockingTaskTitle;
  final String? lastError;
  final String? commitHash;
  final String? workerSessionId;
  // Durable serialized confirmation, not an instruction for a Worker.
  final String? commitIntent;
  // The frozen work-order contract; absent for tasks enqueued without one.
  final DispatchTaskSpec? spec;
  final List<String> history;

  DispatchTask copyWith({
    int? enqueueSeq,
    DispatchStage? stage,
    DispatchRunState? runState,
    String? Function()? activeAttemptId,
    String? Function()? waitingReason,
    String? Function()? blockingTaskTitle,
    String? Function()? lastError,
    String? Function()? commitHash,
    String? Function()? workerSessionId,
    String? Function()? commitIntent,
    DispatchTaskSpec? Function()? spec,
    String? historyEntry,
  }) => DispatchTask(
    taskId: taskId,
    requestId: requestId,
    enqueueSeq: enqueueSeq ?? this.enqueueSeq,
    title: title,
    prompt: prompt,
    projectPath: projectPath,
    resourceKey: resourceKey,
    stage: stage ?? this.stage,
    runState: runState ?? this.runState,
    stages: stages,
    activeAttemptId: activeAttemptId == null
        ? this.activeAttemptId
        : activeAttemptId(),
    waitingReason: waitingReason == null ? this.waitingReason : waitingReason(),
    blockingTaskTitle: blockingTaskTitle == null
        ? this.blockingTaskTitle
        : blockingTaskTitle(),
    lastError: lastError == null ? this.lastError : lastError(),
    commitHash: commitHash == null ? this.commitHash : commitHash(),
    workerSessionId: workerSessionId == null
        ? this.workerSessionId
        : workerSessionId(),
    commitIntent: commitIntent == null ? this.commitIntent : commitIntent(),
    spec: spec == null ? this.spec : spec(),
    history: [...history, ?historyEntry],
  );

  DispatchStage get nextStage => stages[stages.indexOf(stage) + 1];

  Map<String, Object?> toJson() => {
    'taskId': taskId,
    'requestId': requestId,
    'enqueueSeq': enqueueSeq,
    'title': title,
    'prompt': prompt,
    'projectPath': projectPath,
    'resourceKey': resourceKey,
    'stage': stage.name,
    'runState': runState.name,
    'stages': stages.map((stage) => stage.name).toList(),
    'activeAttemptId': activeAttemptId,
    'waitingReason': waitingReason,
    'blockingTaskTitle': blockingTaskTitle,
    'lastError': lastError,
    'commitHash': commitHash,
    'workerSessionId': workerSessionId,
    'commitIntent': commitIntent,
    'spec': spec?.toJson(),
    'history': history,
  };

  factory DispatchTask.fromJson(Map<String, dynamic> json) => DispatchTask(
    taskId: json['taskId'] as String,
    requestId: json['requestId'] as String,
    enqueueSeq: json['enqueueSeq'] as int,
    title: json['title'] as String,
    prompt: json['prompt'] as String,
    projectPath: json['projectPath'] as String,
    resourceKey: json['resourceKey'] as String,
    stage: DispatchStage.values.byName(json['stage'] as String),
    runState: DispatchRunState.values.byName(json['runState'] as String),
    stages: (json['stages'] as List).cast<String>().map(
      DispatchStage.values.byName,
    ),
    activeAttemptId: json['activeAttemptId'] as String?,
    waitingReason: json['waitingReason'] as String?,
    blockingTaskTitle: json['blockingTaskTitle'] as String?,
    lastError: json['lastError'] as String?,
    commitHash: json['commitHash'] as String?,
    workerSessionId: json['workerSessionId'] as String?,
    commitIntent: json['commitIntent'] as String?,
    spec: switch (json['spec']) {
      final Map<String, dynamic> value => DispatchTaskSpec.fromJson(value),
      _ => null,
    },
    history: (json['history'] as List).cast<String>(),
  );
}

const dispatchExternalBlockedReason = '外部占用，需重试检查';

DispatchCardActions dispatchCardActions(DispatchTask task) {
  final (label, action, secondary) = switch (task.runState) {
    DispatchRunState.queued => (
      '排队中',
      null,
      [
        DispatchAction.cancelQueue,
        if (task.waitingReason == dispatchExternalBlockedReason)
          DispatchAction.retryCheck,
      ],
    ),
    DispatchRunState.claimed ||
    DispatchRunState.running ||
    DispatchRunState.finalizing => (
      '${task.stage.label}中…',
      null,
      <DispatchAction>[],
    ),
    DispatchRunState.waitingUser => (
      '去处理提问',
      DispatchAction.openWorker,
      <DispatchAction>[],
    ),
    DispatchRunState.unknown => (
      '需人工核验',
      DispatchAction.verify,
      <DispatchAction>[],
    ),
    DispatchRunState.failed
        when task.commitHash != null &&
            task.stage == DispatchStage.commitPush =>
      ('推送失败 · 重试', DispatchAction.retryPush, <DispatchAction>[]),
    DispatchRunState.failed when task.stage == DispatchStage.commitPush => (
      '重新确认提交',
      DispatchAction.commitPush,
      <DispatchAction>[],
    ),
    DispatchRunState.failed => (
      '重试检查',
      DispatchAction.retry,
      <DispatchAction>[],
    ),
    DispatchRunState.cancelled => ('工单已取消', null, <DispatchAction>[]),
    DispatchRunState.idle => switch (task.stage) {
      DispatchStage.planReview => (
        '确认方案并入队',
        DispatchAction.queue,
        [DispatchAction.skip],
      ),
      DispatchStage.implement => (
        '实施并入队',
        DispatchAction.queue,
        <DispatchAction>[],
      ),
      DispatchStage.aiReview => (
        '发起 AI 审查',
        DispatchAction.queue,
        [DispatchAction.sendBack, DispatchAction.skip],
      ),
      DispatchStage.humanReview => (
        '审 Diff',
        DispatchAction.reviewDiff,
        [DispatchAction.sendBack],
      ),
      DispatchStage.commitPush => (
        '提交并推送',
        DispatchAction.commitPush,
        <DispatchAction>[],
      ),
      DispatchStage.delivered => ('已交付', null, <DispatchAction>[]),
    },
  };
  return (
    primary: (label: label, action: action),
    secondary: List.unmodifiable([
      ...secondary,
      if (task.stage != DispatchStage.delivered &&
          (task.runState == DispatchRunState.idle ||
              task.runState == DispatchRunState.failed ||
              task.runState == DispatchRunState.queued))
        DispatchAction.cancelTask,
    ]),
  );
}
