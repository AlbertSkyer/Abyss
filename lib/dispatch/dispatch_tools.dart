import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../kernel/claude_code/claude_sdk_tools.dart';
import '../platform/app_edition.dart';
import 'commit_push_executor.dart';
import 'dispatch_controller.dart';
import 'dispatch_models.dart';

/// The built-in MCP surface for Abyss's real, durable Dispatch queue.
abstract final class DispatchTools {
  static const _feature = 'dispatch';
  static const _list = 'dispatch_list';
  static const _read = 'dispatch_read';
  static const _enqueue = 'dispatch_enqueue';
  static const _confirmation =
      'Call dispatch_enqueue only when the user explicitly asks you to '
      'enqueue the specified work orders or confirms the proposed list.';

  static void register({DispatchController? controller}) {
    if (!AppEdition.isAbyss) return;
    final queue = controller ?? DispatchController.shared;
    ClaudeSdkTools.instructFor(
      _feature,
      (_) =>
          'In Task Queue mode, read the source document and present the '
          'proposed work orders (projects, goals, scope and acceptance criteria) '
          'for user confirmation. $_confirmation A lightweight work order '
          'can start running as soon as it is enqueued. Use dispatch_list '
          'for queue status and dispatch_read for details.',
    );
    for (final tool in [
      ClaudeSdkTool(
        name: _list,
        description:
            'List Dispatch work orders, optionally filtered by '
            'projectPath or stage. Both filters are combined when supplied.',
        inputSchema: _objectSchema({
          'projectPath': _projectPathSchema,
          'stage': _enumSchema(DispatchStage.values),
        }),
        run: (input, call) => _listTasks(queue, input, call),
      ),
      ClaudeSdkTool(
        name: _read,
        description:
            'Read a Dispatch work order by taskId, including its '
            'contract, current stage, latest attempt, blockers and current '
            'repository-wide pending file count when available.',
        inputSchema: _objectSchema({'taskId': _string}, required: ['taskId']),
        run: (input, _) => _readTask(queue, input),
      ),
      ClaudeSdkTool(
        name: _enqueue,
        description:
            'Enqueue one work order or a batch in the real Abyss '
            'Dispatch queue. $_confirmation This can immediately start work. '
            'Pass either single-task fields or a tasks array, not both.',
        inputSchema: _objectSchema(
          {
            ..._taskFields,
            'tasks': {
              'type': 'array',
              'minItems': 1,
              'items': _taskSchema(_taskFields),
            },
          },
          alternatives: [
            ..._singleTaskAlternatives,
            {
              'required': ['tasks'],
            },
          ],
        ),
        run: (input, call) => _enqueueTasks(queue, input, call),
      ),
    ]) {
      ClaudeSdkTools.register(tool);
    }
  }

  static void unregister() {
    for (final name in [_list, _read, _enqueue]) {
      ClaudeSdkTools.unregister(name);
    }
    ClaudeSdkTools.instruct(_feature, null);
  }

  static Future<void> _requireQueue(DispatchController queue) async {
    await queue.initialized;
    if (!queue.isReady) {
      throw StateError(
        'Dispatch queue unavailable: ${queue.error ?? 'not ready'}',
      );
    }
  }

  static Map<String, Object?> _summary(DispatchTask task) => {
    'taskId': task.taskId,
    'title': task.title,
    'projectPath': task.projectPath,
    'stage': task.stage.name,
    'runState': task.runState.name,
    'waitingReason': task.waitingReason,
    'sourceDoc': ?task.spec?.sourceDocPath,
  };

  static Future<String> _listTasks(
    DispatchController queue,
    Map<String, Object?> input,
    ClaudeSdkCall call,
  ) async {
    final project = _text(input, 'projectPath');
    final filter = project == null ? null : _localPath(project, call.cwd);
    final stage = _enumValue(input, 'stage', DispatchStage.values);
    await _requireQueue(queue);
    return jsonEncode({
      'tasks': [
        for (final task in queue.tasks)
          if ((filter == null || p.equals(filter, task.projectPath)) &&
              (stage == null || task.stage == stage))
            _summary(task),
      ],
    });
  }

  static Future<String> _readTask(
    DispatchController queue,
    Map<String, Object?> input,
  ) async {
    final taskId = _text(input, 'taskId', required: true)!;
    await _requireQueue(queue);
    final task = queue.tasks.where((task) => task.taskId == taskId).firstOrNull;
    if (task == null) throw ArgumentError('Unknown Dispatch taskId: $taskId');

    // The scheduler persists terminal outcomes in history after releasing the
    // active lease. Use the latest attempt record, not the new stage's state.
    final attemptEntry = task.history.reversed
        .map(RegExp(r'^(attempt-\d+)[:：]\s*([^\n]+)').firstMatch)
        .nonNulls
        .firstOrNull;
    final attemptId = task.activeAttemptId ?? attemptEntry?.group(1);
    int? changedFileCount;
    String? changedFileCountUnavailable;
    if (queue.commitExecutor case final executor?) {
      try {
        final preview = await executor.previewDiff(
          repoPath: task.projectPath,
          maxBytes: 1,
        );
        changedFileCount = preview.changedPaths.length;
      } on CommitPushException catch (error) {
        changedFileCountUnavailable = error.reason.name;
      }
    } else {
      changedFileCountUnavailable = 'noGitExecutor';
    }
    return jsonEncode({
      ..._summary(task),
      'prompt': task.prompt,
      'spec': task.spec?.toJson(),
      'stages': task.stages.map((stage) => stage.name).toList(),
      'latestAttempt': attemptId == null
          ? null
          : {
              'attemptId': attemptId,
              'status': task.activeAttemptId != null
                  ? task.runState.name
                  : attemptEntry!.group(2)!.split(' — ').first,
              'active': task.activeAttemptId != null,
            },
      'blockingTaskTitle': task.blockingTaskTitle,
      'lastError': task.lastError,
      'commitHash': task.commitHash,
      'workerSessionId': task.workerSessionId,
      'history': task.history,
      'changedFileCount': changedFileCount,
      'changedFileCountScope': 'currentRepository',
      'changedFileCountUnavailable': ?changedFileCountUnavailable,
    });
  }

  static Future<String> _enqueueTasks(
    DispatchController queue,
    Map<String, Object?> input,
    ClaudeSdkCall call,
  ) async {
    var cancelled = false;
    call.cancelled?.then((_) => cancelled = true);
    final batch = input.containsKey('tasks');
    final List<Object?> items;
    if (batch) {
      final tasks = input['tasks'];
      if (input.length != 1 || tasks is! List || tasks.isEmpty) {
        throw ArgumentError(
          'Provide either single-task fields or a non-empty tasks array.',
        );
      }
      items = tasks.cast<Object?>();
    } else {
      items = [input];
    }
    // Validate every input before the first real enqueue. The controller still
    // owns repository identity checks and writes, one task at a time.
    final prepared = <_WorkOrder>[];
    for (final (index, item) in items.indexed) {
      try {
        if (item is! Map<String, Object?>) {
          throw ArgumentError('Expected a work order object.');
        }
        prepared.add(await _workOrder(item, call.cwd));
      } on ArgumentError catch (error) {
        if (!batch) rethrow;
        throw ArgumentError('tasks[$index]: ${error.message}');
      }
    }
    await _requireQueue(queue);
    final random = Random.secure();
    final requestId = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final added = <DispatchTask>[];
    for (final (index, order) in prepared.indexed) {
      try {
        if (cancelled) throw StateError('Enqueue call cancelled.');
        added.add(
          await queue.enqueue(
            requestId: 'mcp-$requestId-$index',
            title: order.title,
            prompt: order.prompt,
            projectPath: order.projectPath,
            spec: order.spec,
          ),
        );
      } on Exception catch (error) {
        if (!batch) rethrow;
        throw _enqueueError(index, added, error);
      } on StateError catch (error) {
        if (!batch) rethrow;
        throw _enqueueError(index, added, error);
      }
    }
    return jsonEncode({'tasks': added.map(_summary).toList()});
  }

  static StateError _enqueueError(
    int index,
    List<DispatchTask> added,
    Object error,
  ) => StateError(
    'tasks[$index] failed: $error. Already enqueued by this call: '
    '${jsonEncode(added.map(_summary).toList())}. '
    'Check dispatch_list before retrying; do not re-enqueue those tasks.',
  );

  static Future<_WorkOrder> _workOrder(
    Map<String, Object?> input,
    String cwd,
  ) async {
    for (final key in input.keys) {
      if (!_taskFields.containsKey(key)) {
        throw ArgumentError('Unknown field: $key');
      }
    }
    final title = _text(input, 'title', required: true)!;
    final goal = _text(input, 'goal');
    final prompt = _text(input, 'prompt');
    if (goal == null && prompt == null) {
      throw ArgumentError('Provide goal or prompt.');
    }
    final projectPath = _localPath(_text(input, 'projectPath') ?? cwd, cwd);
    if (!await Directory(projectPath).exists()) {
      throw ArgumentError(
        'projectPath is not an existing local directory: $projectPath',
      );
    }
    final spec = DispatchTaskSpec(
      goal: goal ?? prompt!,
      scopeMode:
          _enumValue(input, 'scopeMode', DispatchScopeMode.values) ??
          DispatchScopeMode.soft,
      plannedFiles: _strings(input, 'plannedFiles'),
      outOfScope: _strings(input, 'outOfScope'),
      acceptanceCriteria: _strings(input, 'acceptanceCriteria'),
      sourceDocPath: _text(input, 'docPath'),
    );
    final commands = _strings(input, 'verificationCommands');
    final workerPrompt = prompt ?? goal!;
    return (
      title: title,
      prompt: commands.isEmpty
          ? workerPrompt
          : '$workerPrompt\n\n'
                'Verification commands for the worker:\n${commands.join('\n')}',
      projectPath: projectPath,
      spec: spec,
    );
  }

  static String _localPath(String value, String cwd) {
    final base = cwd.trim();
    if (value.isEmpty || (!p.isAbsolute(value) && !p.isAbsolute(base))) {
      throw ArgumentError(
        'projectPath must be absolute or relative to a local session directory.',
      );
    }
    final path = p.normalize(p.isAbsolute(value) ? value : p.join(base, value));
    if (Platform.isWindows && !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path)) {
      throw ArgumentError('projectPath must be on a local drive.');
    }
    return path;
  }

  static String? _text(
    Map<String, Object?> input,
    String key, {
    bool required = false,
  }) {
    if (!required && !input.containsKey(key)) return null;
    final value = input[key];
    if (value is! String || value.trim().isEmpty) {
      throw ArgumentError('$key must be a non-empty string.');
    }
    return value.trim();
  }

  static List<String> _strings(Map<String, Object?> input, String key) {
    if (!input.containsKey(key)) return const [];
    final value = input[key];
    if (value is! List ||
        value.any((item) => item is! String || item.trim().isEmpty)) {
      throw ArgumentError('$key must be an array of non-empty strings.');
    }
    return [for (final item in value.cast<String>()) item.trim()];
  }

  static T? _enumValue<T extends Enum>(
    Map<String, Object?> input,
    String key,
    List<T> values,
  ) {
    final name = _text(input, key);
    if (name == null) return null;
    return values.asNameMap()[name] ??
        (throw ArgumentError(
          '$key must be one of: ${values.map((v) => v.name).join(', ')}.',
        ));
  }

  static const _string = {'type': 'string', 'minLength': 1};
  static const _stringList = {'type': 'array', 'items': _string};
  static const _projectPathSchema = {
    ..._string,
    'description':
        'Local directory, absolute or relative to the session cwd. '
        'When enqueuing, defaults to the session cwd if omitted.',
  };
  static final _taskFields = <String, Object?>{
    'projectPath': _projectPathSchema,
    'title': _string,
    'goal': _string,
    'prompt': _string,
    'scopeMode': _enumSchema(DispatchScopeMode.values),
    'plannedFiles': _stringList,
    'outOfScope': _stringList,
    'acceptanceCriteria': _stringList,
    'verificationCommands': _stringList,
    'docPath': {
      ..._string,
      'description': 'Source document path for provenance.',
    },
  };
  static const _singleTaskAlternatives = [
    {
      'required': ['title', 'goal'],
    },
    {
      'required': ['title', 'prompt'],
    },
  ];
  static Map<String, Object?> _taskSchema(Map<String, Object?> properties) =>
      _objectSchema(properties, alternatives: _singleTaskAlternatives);

  static Map<String, Object?> _enumSchema(List<Enum> values) => {
    'type': 'string',
    'enum': [for (final value in values) value.name],
  };

  static Map<String, Object?> _objectSchema(
    Map<String, Object?> properties, {
    List<String>? required,
    List<Map<String, Object?>>? alternatives,
  }) => {
    'type': 'object',
    'properties': properties,
    'additionalProperties': false,
    'required': ?required,
    'anyOf': ?alternatives,
  };
}

typedef _WorkOrder = ({
  String title,
  String prompt,
  String projectPath,
  DispatchTaskSpec spec,
});
