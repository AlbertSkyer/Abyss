import 'dart:convert';
import 'dart:io';

import 'dispatch_models.dart';

/// Callbacks are synchronous, with no I/O. Returning normally commits the
/// transaction before publishing any state; throwing rolls it back.
abstract interface class DispatchStore {
  Future<T> transaction<T>(T Function(DispatchTransaction tx) action);
}

enum DispatchOutcome { success, failure, rejected }

typedef DispatchResult = ({
  DispatchOutcome outcome,
  String? error,
  String? commitHash,
});

class DispatchLease {
  const DispatchLease({
    required this.taskId,
    required this.attemptId,
    this.startIntent = false,
    this.exited = false,
    this.result,
  });

  final String taskId;
  final String attemptId;
  final bool startIntent;
  final bool exited;
  final DispatchResult? result;

  DispatchLease copyWith({
    bool? startIntent,
    bool? exited,
    DispatchResult? result,
  }) => DispatchLease(
    taskId: taskId,
    attemptId: attemptId,
    startIntent: startIntent ?? this.startIntent,
    exited: exited ?? this.exited,
    result: result ?? this.result,
  );

  Map<String, Object?> toJson() => {
    'taskId': taskId,
    'attemptId': attemptId,
    'startIntent': startIntent,
    'exited': exited,
    if (result case final value?)
      'result': {
        'outcome': value.outcome.name,
        'error': value.error,
        'commitHash': value.commitHash,
      },
  };

  factory DispatchLease.fromJson(Map<String, dynamic> data) {
    final result = data['result'] as Map<String, dynamic>?;
    return DispatchLease(
      taskId: data['taskId'] as String,
      attemptId: data['attemptId'] as String,
      startIntent: data['startIntent'] as bool,
      exited: data['exited'] as bool,
      result: result == null
          ? null
          : (
              outcome: DispatchOutcome.values.byName(
                result['outcome'] as String,
              ),
              error: result['error'] as String?,
              commitHash: result['commitHash'] as String?,
            ),
    );
  }
}

abstract interface class DispatchTransaction {
  Iterable<DispatchTask> get tasks;
  Iterable<DispatchLease> get leases;
  DispatchTask? task(String taskId);
  DispatchTask? request(String requestId);
  DispatchLease? lease(String resourceKey);
  int nextSequence();
  String nextAttemptId();
  void putTask(DispatchTask task);
  bool claim(String resourceKey, DispatchLease lease);
  bool updateLease(String resourceKey, DispatchLease lease);
  bool release(String resourceKey, String taskId, String attemptId);
}

/// Checks the invariants every dispatch state must hold, whatever store it
/// lives in: request ids and queue numbers are unique, a task's stage belongs
/// to its own stage template, a task holds its repository exactly when it has
/// an active attempt, every held attempt owns the lease of its repository,
/// and the persisted counters cover every queue number and attempt id.
///
/// Throws [StateError] for any violation; callers must not commit then.
void validateDispatchState({
  required Iterable<DispatchTask> tasks,
  required Map<String, DispatchLease> leases,
  required int sequence,
  required int attempt,
}) {
  final requests = <String>{};
  final sequences = <int>{};
  final attempts = <String>{};
  bool owns(String key, String taskId, String attemptId) {
    final owner = leases[key];
    return owner?.taskId == taskId && owner?.attemptId == attemptId;
  }

  for (final task in tasks) {
    final held = switch (task.runState) {
      DispatchRunState.claimed ||
      DispatchRunState.running ||
      DispatchRunState.waitingUser ||
      DispatchRunState.finalizing ||
      DispatchRunState.unknown => true,
      _ => false,
    };
    final id = task.activeAttemptId;
    if (!requests.add(task.requestId) ||
        !sequences.add(task.enqueueSeq) ||
        task.enqueueSeq <= 0 ||
        task.enqueueSeq > sequence ||
        !task.stages.contains(task.stage) ||
        held != (id != null) ||
        (id != null &&
            (!attempts.add(id) || !owns(task.resourceKey, task.taskId, id)))) {
      throw StateError('Invalid dispatch snapshot: ${task.taskId}');
    }
  }
  if (sequence < 0 ||
      attempt < 0 ||
      attempts.length != leases.length ||
      attempts.any((id) {
        final number = id.startsWith('attempt-')
            ? int.tryParse(id.substring(8))
            : null;
        return number == null || number <= 0 || number > attempt;
      })) {
    throw StateError('Invalid dispatch lease or counter');
  }
}

class _Snapshot implements DispatchTransaction {
  _Snapshot({
    Map<String, DispatchTask>? tasks,
    Map<String, DispatchLease>? leases,
    this.seq = 0,
    this.attempt = 0,
  }) : _tasks = {...?tasks},
       _leases = {...?leases};

  final Map<String, DispatchTask> _tasks;
  final Map<String, DispatchLease> _leases;
  int seq;
  int attempt;
  bool dirty = false;

  _Snapshot copy() =>
      _Snapshot(tasks: _tasks, leases: _leases, seq: seq, attempt: attempt);
  @override
  List<DispatchTask> get tasks => List.unmodifiable(_tasks.values);
  @override
  List<DispatchLease> get leases => List.unmodifiable(_leases.values);
  @override
  DispatchTask? task(String taskId) => _tasks[taskId];
  @override
  DispatchTask? request(String requestId) =>
      _tasks.values.where((t) => t.requestId == requestId).firstOrNull;
  @override
  DispatchLease? lease(String resourceKey) => _leases[resourceKey];
  @override
  int nextSequence() {
    dirty = true;
    return ++seq;
  }

  @override
  String nextAttemptId() {
    dirty = true;
    return 'attempt-${++attempt}';
  }

  @override
  void putTask(DispatchTask task) {
    dirty = true;
    _tasks[task.taskId] = task;
  }

  @override
  bool claim(String resourceKey, DispatchLease lease) {
    if (_leases.containsKey(resourceKey)) return false;
    dirty = true;
    _leases[resourceKey] = lease;
    return true;
  }

  bool _owns(String key, String taskId, String attemptId) {
    final owner = _leases[key];
    return owner?.taskId == taskId && owner?.attemptId == attemptId;
  }

  @override
  bool updateLease(String resourceKey, DispatchLease lease) {
    if (!_owns(resourceKey, lease.taskId, lease.attemptId)) return false;
    dirty = true;
    _leases[resourceKey] = lease;
    return true;
  }

  @override
  bool release(String resourceKey, String taskId, String attemptId) {
    if (!_owns(resourceKey, taskId, attemptId)) return false;
    dirty = true;
    _leases.remove(resourceKey);
    return true;
  }

  void validate() => validateDispatchState(
    tasks: _tasks.values,
    leases: _leases,
    sequence: seq,
    attempt: attempt,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'sequence': seq,
    'attempt': attempt,
    'tasks': tasks.map((t) => t.toJson()).toList(),
    'leases': _leases.map((key, lease) => MapEntry(key, lease.toJson())),
  };

  static _Snapshot decode(String text) {
    final data = jsonDecode(text) as Map<String, dynamic>;
    if (data['version'] != 1) {
      throw StateError('Unsupported dispatch store version');
    }
    final leases = (data['leases'] as Map<String, dynamic>).map(
      (key, value) =>
          MapEntry(key, DispatchLease.fromJson(value as Map<String, dynamic>)),
    );
    final result = _Snapshot(
      leases: leases,
      seq: data['sequence'] as int,
      attempt: data['attempt'] as int,
    );
    for (final value in data['tasks'] as List) {
      final task = DispatchTask.fromJson(value as Map<String, dynamic>);
      if (result.task(task.taskId) != null) {
        throw StateError('Duplicate dispatch task');
      }
      result.putTask(task);
    }
    result.validate();
    return result;
  }
}

/// Phase 3A fixture: one store/scheduler owner in one isolate, not a
/// cross-process replacement for the production SQLite store.
class SerialDispatchStore implements DispatchStore {
  SerialDispatchStore.memory() : this._(_Snapshot(), null);
  SerialDispatchStore._(this._state, this._journal);

  _Snapshot _state;
  final Directory? _journal;
  Future<void> _tail = Future.value();
  int _generation = 0;
  bool _writeFailed = false;

  /// Uses immutable generations (flush temp, rename to an unused name), so a
  /// process interruption never requires removing the last committed snapshot.
  /// Generations are retained for this test/preview backend; no power-loss or
  /// multi-owner durability claim. Ignore only interrupted temporary writes.
  static Future<SerialDispatchStore> openJson(Directory directory) async {
    await directory.create(recursive: true);
    final layout = RegExp(r'^snapshot-(\d+)\.json$');
    File? latest;
    var generation = 0;
    await for (final entry in directory.list(followLinks: false)) {
      final name = entry.uri.pathSegments.last;
      final match = layout.firstMatch(name);
      if (match == null) continue;
      if (entry is! File) throw StateError('Invalid dispatch journal entry');
      final index = int.parse(match[1]!);
      if (index > generation) {
        generation = index;
        latest = entry;
      }
    }
    return SerialDispatchStore._(
      latest == null
          ? _Snapshot()
          : _Snapshot.decode(await latest.readAsString()),
      directory,
    ).._generation = generation;
  }

  @override
  Future<T> transaction<T>(T Function(DispatchTransaction tx) action) {
    final operation = _tail.then((_) async {
      if (_writeFailed) {
        throw StateError('Dispatch persistence failed; reopen and reconcile');
      }
      final working = _state.copy();
      final value = action(working);
      if (value is Future) {
        throw ArgumentError(
          'Dispatch transaction callback must be synchronous',
        );
      }
      if (!working.dirty) return value;
      // Detach from any transaction references captured by the callback.
      final committed = working.copy()..validate();
      if (_journal case final directory?) {
        final name = 'snapshot-${_generation + 1}.json';
        final target = File.fromUri(directory.uri.resolve(name));
        final temp = File.fromUri(directory.uri.resolve('$name.tmp'));
        try {
          if (await target.exists()) {
            throw StateError('Dispatch journal already changed');
          }
          await temp.writeAsString(jsonEncode(committed.toJson()), flush: true);
          await temp.rename(target.path);
          _generation++;
        } catch (_) {
          _writeFailed = true;
          rethrow;
        }
      }
      _state = committed;
      return value;
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }
}
