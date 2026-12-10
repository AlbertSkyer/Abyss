import 'dart:async';

import 'dispatch_models.dart';
import 'dispatch_store.dart';
import 'repo_identity.dart';

abstract interface class DispatchWorkerAdapter {
  /// Return after handing off to the Worker; the callback remains valid for
  /// separate result and exit evidence. A throw is ambiguous, not proof of exit.
  Future<void> start(DispatchTask task, DispatchReport report);
}

/// A Worker adapter that can end one bound attempt on request. Cancellation
/// must prove the whole process tree is gone and must never produce a
/// trusted result; the scheduler treats its terminal event as uncertain.
abstract interface class CancellableDispatchWorker
    implements DispatchWorkerAdapter {
  Future<void> cancel(String taskId, String attemptId);
}

/// Separate adapter for a host-confirmed and resource-locked commit operation.
/// It must not start a Worker and must preserve the hash on a known push failure.
abstract interface class DispatchCommitAdapter {
  Future<void> start(DispatchTask task, DispatchReport report);
}

enum DispatchEventKind {
  started,
  waitingUser,
  resumed,
  result,
  exited,
  uncertain,
}

typedef DispatchEvent = ({
  String? attemptId,
  DispatchEventKind kind,
  String? detail,
  DispatchResult? result,
});
typedef DispatchReport = Future<bool> Function(DispatchEvent event);

class DispatchScheduler {
  DispatchScheduler({
    required this.store,
    required this.identity,
    required this.worker,
    this.commit,
    this.onChanged,
    this.maxConcurrent = 2,
  }) {
    if (maxConcurrent < 1) {
      throw ArgumentError.value(maxConcurrent, 'maxConcurrent');
    }
  }

  final DispatchStore store;
  final RepoIdentityResolver identity;
  final DispatchWorkerAdapter worker;
  final DispatchCommitAdapter? commit;

  /// Called after each committed state change, including Worker reports, so a
  /// view can refresh without polling the durable store itself.
  final void Function()? onChanged;
  final int maxConcurrent;
  Future<void>? _opening;
  bool _ready = false;
  bool _pending = false;
  Future<void>? _pump;
  final _preparing = <Future<void>>{};
  Object? _dispatchError;
  Object? get dispatchError => _dispatchError;

  /// Call once for an exclusively owned store at startup. No active attempt is
  /// ever restarted based on missing identity or notification evidence.
  Future<void> start({bool previousOwnerConfirmedExited = false}) =>
      _opening ??= _start(previousOwnerConfirmedExited);

  Future<void> _start(bool previousOwnerConfirmedExited) async {
    await store.transaction((tx) {
      for (final lease in tx.leases) {
        final task = tx.task(lease.taskId)!;
        if (lease.result != null &&
            lease.exited &&
            task.runState != DispatchRunState.unknown) {
          _finish(tx, task, lease);
        } else if (previousOwnerConfirmedExited &&
            !lease.startIntent &&
            task.runState == DispatchRunState.claimed) {
          tx.release(task.resourceKey, task.taskId, lease.attemptId);
          tx.putTask(
            task.copyWith(
              runState: DispatchRunState.queued,
              activeAttemptId: () => null,
              historyEntry: '${lease.attemptId}: 启动前回收，保留队列顺序',
            ),
          );
        } else if (task.runState != DispatchRunState.unknown) {
          _unknown(tx, task, '启动恢复：无法复认原尝试的启动状态、结果或退出');
        }
      }
    });
    _ready = true;
    _wake();
  }

  void _requireReady() {
    if (!_ready) throw StateError('Start dispatch recovery first');
    if (_dispatchError != null) {
      throw StateError('Dispatch paused: $_dispatchError');
    }
  }

  Future<List<DispatchTask>> tasks() =>
      store.transaction((tx) => _ordered(tx.tasks));

  Future<DispatchTask> enqueue({
    required String requestId,
    required String title,
    required String prompt,
    required String projectPath,
    List<DispatchStage> stages = DispatchStage.lightweight,
    DispatchTaskSpec? spec,
  }) async {
    _requireReady();
    if ([requestId, title, prompt, projectPath].any((s) => s.trim().isEmpty)) {
      throw ArgumentError('Dispatch inputs must not be blank');
    }
    final existing = await store.transaction((tx) => tx.request(requestId));
    if (existing != null) return existing;
    final template = List<DispatchStage>.of(stages);
    if (!template.contains(DispatchStage.implement) ||
        !template.contains(DispatchStage.humanReview) ||
        !template.contains(DispatchStage.commitPush) ||
        template.last != DispatchStage.delivered ||
        Iterable<int>.generate(template.length - 1)
            .any((i) => template[i].index >= template[i + 1].index)) {
      throw ArgumentError('Invalid dispatch stage template');
    }
    final key = await identity.resolve(projectPath);
    final task = await store.transaction((tx) {
      final existing = tx.request(requestId);
      if (existing != null) return existing;
      final seq = tx.nextSequence();
      final first = template.first;
      final task = DispatchTask(
        taskId: 'task-$seq',
        requestId: requestId,
        enqueueSeq: seq,
        title: title,
        prompt: prompt,
        projectPath: projectPath,
        resourceKey: key,
        stage: first,
        runState: first == DispatchStage.planReview
            ? DispatchRunState.idle
            : DispatchRunState.queued,
        stages: template,
        spec: spec,
        history: ['已确认任务'],
      );
      tx.putTask(task);
      _refreshWaiting(tx);
      return tx.task(task.taskId)!;
    });
    _wake();
    return task;
  }

  Future<void> queueStage(String taskId) => _change(taskId, (tx, task) {
    _expect(
      task.runState == DispatchRunState.idle ||
          task.runState == DispatchRunState.failed,
    );
    _expect(_isWorkerStage(task.stage));
    return _queue(tx, task, '手动加入队列');
  });

  Future<void> cancelQueue(String taskId) => _change(taskId, (_, task) {
    _expect(task.runState == DispatchRunState.queued);
    return task.copyWith(
      runState: DispatchRunState.idle,
      waitingReason: () => null,
      blockingTaskTitle: () => null,
      historyEntry: '已取消排队',
    );
  });

  /// Abandon the work order, not just its place in the queue. The operator
  /// must handle any remaining workspace changes before releasing it.
  Future<void> cancelTask(String taskId) => _change(taskId, (tx, task) {
    _expect(
      task.stage != DispatchStage.delivered &&
          (task.runState == DispatchRunState.idle ||
              task.runState == DispatchRunState.failed ||
              task.runState == DispatchRunState.queued) &&
          tx.lease(task.resourceKey)?.taskId != task.taskId,
    );
    return task.copyWith(
      runState: DispatchRunState.cancelled,
      waitingReason: () => null,
      blockingTaskTitle: () => null,
      historyEntry: '已取消工单',
    );
  });

  Future<void> approveHumanReview(String taskId) => _change(taskId, (_, task) {
    _expect(
      task.stage == DispatchStage.humanReview &&
          task.runState == DispatchRunState.idle,
    );
    return task.copyWith(stage: task.nextStage, historyEntry: '人工审查通过');
  });

  Future<void> sendBack(String taskId, String feedback) =>
      _change(taskId, (tx, task) {
        _expect(
          task.runState == DispatchRunState.idle &&
              (task.stage == DispatchStage.aiReview ||
                  task.stage == DispatchStage.humanReview),
        );
        final reason = feedback.trim();
        if (reason.isEmpty) {
          throw ArgumentError('Review feedback is required');
        }
        // The retried Worker inherits the frozen contract plus this revision.
        return _queue(
          tx,
          task.copyWith(
            stage: DispatchStage.implement,
            spec: switch (task.spec) {
              final spec? => () => spec.copyWith(
                revisions: [...spec.revisions, reason],
              ),
              null => null,
            },
          ),
          '打回修改：$reason',
        );
      });

  Future<void> skip(String taskId) => _change(taskId, (tx, task) {
    _expect(
      task.runState == DispatchRunState.idle &&
          (task.stage == DispatchStage.planReview ||
              task.stage == DispatchStage.aiReview),
    );
    final next = task.copyWith(
      stage: task.nextStage,
      historyEntry: '跳过${task.stage.label}',
    );
    return next.stage == DispatchStage.implement
        ? _queue(tx, next, '实施入队')
        : next;
  });

  Future<void> confirmCommit(String taskId, String serializedConfirmation) =>
      _change(taskId, (tx, task) {
        _expect(
          commit != null &&
              task.stage == DispatchStage.commitPush &&
              task.commitHash == null &&
              (task.runState == DispatchRunState.idle ||
                  task.runState == DispatchRunState.failed),
        );
        if (serializedConfirmation.isEmpty) {
          throw ArgumentError('Commit confirmation is required');
        }
        return _queue(
          tx,
          task.copyWith(commitIntent: () => serializedConfirmation),
          '确认提交',
        );
      });

  Future<void> retryPush(String taskId) => _change(taskId, (tx, task) {
    _expect(
      commit != null &&
          task.stage == DispatchStage.commitPush &&
          task.commitHash != null &&
          task.commitIntent != null &&
          (task.runState == DispatchRunState.failed ||
              task.runState == DispatchRunState.idle),
    );
    return _queue(tx, task, '重试推送已记录提交');
  });

  /// Only an explicit operator attestation can release an unknown attempt.
  /// It never queues a new attempt. A failed commit is not marked delivered.
  Future<void> verifyUnknown(
    String taskId, {
    required String attemptId,
    required String operator,
    required String reason,
    required bool confirmedExited,
    required bool reviewedChanges,
    required bool succeeded,
    String? commitHash,
  }) => _change(taskId, (tx, task) {
    _expect(
      task.runState == DispatchRunState.unknown &&
          task.activeAttemptId == attemptId &&
          confirmedExited &&
          reviewedChanges &&
          operator.trim().isNotEmpty &&
          reason.trim().isNotEmpty,
    );
    final lease = tx.lease(task.resourceKey)!;
    final hash = commitHash ?? lease.result?.commitHash ?? task.commitHash;
    _expect(
      !succeeded || task.stage != DispatchStage.commitPush || hash != null,
    );
    _expect(tx.release(task.resourceKey, task.taskId, attemptId));
    return _terminal(task, attemptId, (
      outcome: succeeded ? DispatchOutcome.success : DispatchOutcome.failure,
      error: succeeded ? null : reason,
      commitHash: hash,
    )).copyWith(historyEntry: '$operator 核验 $attemptId：$reason');
  });

  Future<void> _change(
    String id,
    DispatchTask Function(DispatchTransaction, DispatchTask) change,
  ) async {
    _requireReady();
    await store.transaction((tx) {
      final task = tx.task(id);
      if (task == null) throw StateError('Unknown task: $id');
      tx.putTask(change(tx, task));
      _refreshWaiting(tx);
    });
    _wake();
  }

  static void _expect(bool allowed) {
    if (!allowed) throw StateError('Dispatch transition not allowed');
  }

  static bool _isWorkerStage(DispatchStage stage) =>
      stage == DispatchStage.planReview ||
      stage == DispatchStage.implement ||
      stage == DispatchStage.aiReview;

  static DispatchTask _queue(
    DispatchTransaction tx,
    DispatchTask task,
    String history,
  ) => task.copyWith(
    enqueueSeq: tx.nextSequence(),
    runState: DispatchRunState.queued,
    waitingReason: () => null,
    blockingTaskTitle: () => null,
    lastError: () => null,
    workerSessionId: () => null,
    historyEntry: history,
  );

  static List<DispatchTask> _ordered(Iterable<DispatchTask> tasks) =>
      tasks.toList()..sort((a, b) => a.enqueueSeq.compareTo(b.enqueueSeq));

  static const _externalBlockHistory = '外部占用，保留原序号';
  static final _terminalAttempt = RegExp(
    r'^attempt-\d+：(success|failure|rejected)(?:$| — )',
  );

  static bool _externallyBlocked(DispatchTask task) =>
      task.runState == DispatchRunState.queued &&
      (task.waitingReason == dispatchExternalBlockedReason ||
          (task.history.lastOrNull?.endsWith('：$_externalBlockHistory') ??
              false));

  static bool _occupiesWorkspace(DispatchTask task) {
    if (task.runState == DispatchRunState.cancelled) return false;
    return switch (task.stage) {
      DispatchStage.planReview || DispatchStage.delivered => false,
      DispatchStage.aiReview ||
      DispatchStage.humanReview ||
      DispatchStage.commitPush => true,
      DispatchStage.implement =>
        task.activeAttemptId != null ||
            (task.runState != DispatchRunState.queued &&
                task.runState != DispatchRunState.idle) ||
            _hasImplementationHistory(task),
    };
  }

  static bool _hasImplementationHistory(DispatchTask task) {
    // Existing journals record both plan and implementation attempts. Ignore
    // plan history so a first implementation can still join the normal FIFO.
    var inPlan = task.stages.first == DispatchStage.planReview;
    for (final entry in task.history) {
      final outcome = _terminalAttempt.firstMatch(entry)?.group(1);
      if (inPlan) {
        if (entry == '跳过${DispatchStage.planReview.label}' ||
            outcome == 'success') {
          inPlan = false;
        }
      } else if (outcome != null || entry.startsWith('打回修改：')) {
        return true;
      }
    }
    return false;
  }

  static Map<String, DispatchTask> _workspaceOwners(
    Iterable<DispatchTask> tasks,
  ) {
    final owners = <String, DispatchTask>{};
    for (final task in tasks) {
      if (!_occupiesWorkspace(task)) continue;
      final owner = owners[task.resourceKey];
      // Older builds could leave multiple unfinished tasks on the same repo.
      // Prefer the oldest work order, independent of later requeue sequences.
      if (owner == null || _originalOrder(task) < _originalOrder(owner)) {
        owners[task.resourceKey] = task;
      }
    }
    return owners;
  }

  static int _originalOrder(DispatchTask task) =>
      (task.taskId.startsWith('task-')
          ? int.tryParse(task.taskId.substring(5))
          : null) ??
      task.enqueueSeq;

  Future<void> retryCheck(String taskId) => _change(taskId, (_, task) {
    _expect(_externallyBlocked(task));
    return task.copyWith(
      waitingReason: () => null,
      lastError: () => null,
      historyEntry: '重新检查外部占用',
    );
  });

  void _refreshWaiting(DispatchTransaction tx) {
    final capacity =
        tx.leases.where((lease) => !lease.exited).length >= maxConcurrent;
    final owners = _workspaceOwners(tx.tasks);
    final heads = <String, DispatchTask>{};
    for (final task in _ordered(
      tx.tasks.where((task) => task.runState == DispatchRunState.queued),
    )) {
      final key = task.resourceKey;
      final lease = tx.lease(key);
      final owner = owners[key];
      final blocker =
          (lease == null ? null : tx.task(lease.taskId)) ?? owner ?? heads[key];
      final other = blocker?.taskId == task.taskId ? null : blocker;
      final reason = other != null
          ? '等待「${other.title}」释放仓库'
          : _externallyBlocked(task)
          ? dispatchExternalBlockedReason
          : capacity
          ? '等待执行名额'
          : '等待调度';
      if (reason != task.waitingReason ||
          other?.title != task.blockingTaskTitle) {
        tx.putTask(
          task.copyWith(
            waitingReason: () => reason,
            blockingTaskTitle: () => other?.title,
          ),
        );
      }
      heads.putIfAbsent(key, () => task);
    }
  }

  void stop() {
    _ready = false;
    _pending = false;
  }

  void _wake() {
    onChanged?.call();
    if (!_ready || _dispatchError != null) return;
    _pending = true;
    if (_pump != null) return;
    _pump = Future<void>.microtask(() async {
      try {
        while (_pending && _dispatchError == null) {
          _pending = false;
          await _scan();
        }
      } catch (error) {
        _dispatchError = error;
        onChanged?.call();
      } finally {
        _pump = null;
      }
    });
  }

  /// Waits for scheduling and startup handoffs, not for running Workers.
  Future<void> settle() async {
    while (_pump != null || _preparing.isNotEmpty) {
      await _pump;
      await Future.wait(_preparing.toList());
    }
    if (_dispatchError case final error?) {
      throw StateError('Dispatch paused: $error');
    }
  }

  Future<void> _scan() async {
    final ready = await store.transaction((tx) {
      var capacity =
          maxConcurrent - tx.leases.where((lease) => !lease.exited).length;
      final claims = <DispatchTask>[];
      final owners = _workspaceOwners(tx.tasks);
      final seen = <String>{};
      for (final task in _ordered(
        tx.tasks.where((task) => task.runState == DispatchRunState.queued),
      )) {
        if (capacity <= 0) break;
        final owner = owners[task.resourceKey];
        if ((owner != null && owner.taskId != task.taskId) ||
            !seen.add(task.resourceKey) ||
            tx.lease(task.resourceKey) != null ||
            _externallyBlocked(task)) {
          continue;
        }
        final attempt = tx.nextAttemptId();
        _expect(
          tx.claim(
            task.resourceKey,
            DispatchLease(taskId: task.taskId, attemptId: attempt),
          ),
        );
        final claimed = task.copyWith(
          runState: DispatchRunState.claimed,
          activeAttemptId: () => attempt,
          waitingReason: () => null,
          blockingTaskTitle: () => null,
          historyEntry: '$attempt：已领取',
        );
        tx.putTask(claimed);
        claims.add(claimed);
        capacity--;
      }
      _refreshWaiting(tx);
      return claims;
    });
    if (ready.isNotEmpty) onChanged?.call();
    for (final task in ready) {
      late Future<void> handoff;
      handoff = _launch(task)
          .catchError((Object error) {
            _dispatchError = error;
            onChanged?.call();
          })
          .whenComplete(() => _preparing.remove(handoff));
      _preparing.add(handoff);
    }
  }

  Future<void> _launch(DispatchTask task) async {
    final attempt = task.activeAttemptId!;
    Future<bool> reporter(DispatchEvent event) => _report(task, event);
    try {
      final key = await identity.resolve(task.projectPath);
      if (key != task.resourceKey) throw StateError('确认后仓库资源身份已变更');
    } catch (error) {
      await store.transaction((tx) {
        final lease = _current(tx, task, attempt);
        if (lease == null || lease.startIntent) return;
        // Only a known sharing conflict proves preparation did not start a
        // Worker. Everything else fails closed: identity drift is never queued
        // again under a guessed key.
        if (error is RepoIdentityException &&
            error.reason == RepoIdentityFailure.sharingViolation) {
          tx.release(task.resourceKey, task.taskId, attempt);
          tx.putTask(
            tx
                .task(task.taskId)!
                .copyWith(
                  runState: DispatchRunState.queued,
                  activeAttemptId: () => null,
                  lastError: () => '$error',
                  waitingReason: () => dispatchExternalBlockedReason,
                  historyEntry: '$attempt：$_externalBlockHistory',
                ),
          );
        } else {
          _finish(
            tx,
            tx.task(task.taskId)!,
            lease.copyWith(
              exited: true,
              result: (
                outcome: DispatchOutcome.failure,
                error: '$error',
                commitHash: null,
              ),
            ),
          );
        }
        _refreshWaiting(tx);
      });
      _wake();
      return;
    }
    final launch = await store.transaction((tx) {
      final lease = _current(tx, task, attempt);
      if (lease == null ||
          tx.task(task.taskId)!.runState != DispatchRunState.claimed ||
          lease.startIntent) {
        return false;
      }
      return tx.updateLease(
        task.resourceKey,
        lease.copyWith(startIntent: true),
      );
    });
    if (!launch || _dispatchError != null) return;
    try {
      if (task.stage == DispatchStage.commitPush) {
        final executor = commit;
        if (executor == null) throw StateError('Commit adapter unavailable');
        await executor.start(task, reporter);
      } else {
        await worker.start(task, reporter);
      }
    } catch (error) {
      await reporter((
        attemptId: attempt,
        kind: DispatchEventKind.uncertain,
        detail: '$error',
        result: null,
      ));
    }
  }

  static DispatchLease? _current(
    DispatchTransaction tx,
    DispatchTask bound,
    String attempt,
  ) {
    final lease = tx.lease(bound.resourceKey);
    if (lease?.taskId != bound.taskId ||
        lease?.attemptId != attempt ||
        tx.task(bound.taskId)?.activeAttemptId != attempt) {
      return null;
    }
    return lease;
  }

  Future<bool> _report(DispatchTask bound, DispatchEvent event) async {
    if (event.attemptId == null || event.attemptId != bound.activeAttemptId) {
      return false;
    }
    final accepted = await store.transaction((tx) {
      final current = _current(tx, bound, event.attemptId!);
      if (current == null || !current.startIntent) return false;
      final task = tx.task(bound.taskId)!;
      if (task.runState == DispatchRunState.unknown) return false;
      var lease = current;
      switch (event.kind) {
        case DispatchEventKind.started:
          if (task.runState != DispatchRunState.claimed) return false;
          tx.putTask(
            task.copyWith(
              runState: DispatchRunState.running,
              workerSessionId: () => event.detail,
            ),
          );
        case DispatchEventKind.waitingUser:
          if (task.runState != DispatchRunState.running) return false;
          tx.putTask(
            task.copyWith(
              runState: DispatchRunState.waitingUser,
              waitingReason: () => event.detail,
            ),
          );
        case DispatchEventKind.resumed:
          if (task.runState != DispatchRunState.waitingUser) return false;
          tx.putTask(
            task.copyWith(
              runState: DispatchRunState.running,
              waitingReason: () => null,
            ),
          );
        case DispatchEventKind.result:
          if (event.result == null || lease.result != null) return false;
          if (task.stage == DispatchStage.commitPush &&
              event.result!.outcome == DispatchOutcome.success &&
              event.result!.commitHash == null) {
            return false;
          }
          lease = lease.copyWith(result: event.result);
        case DispatchEventKind.exited:
          if (lease.exited) return false;
          lease = lease.copyWith(exited: true);
        case DispatchEventKind.uncertain:
          _unknown(tx, task, event.detail ?? '执行结果或退出未知');
      }
      if (lease != current) {
        if (lease.exited && lease.result != null) {
          _finish(tx, task, lease);
        } else {
          _expect(tx.updateLease(task.resourceKey, lease));
          tx.putTask(
            task.copyWith(
              runState: DispatchRunState.finalizing,
              waitingReason: () => null,
            ),
          );
        }
      }
      _refreshWaiting(tx);
      return true;
    });
    if (accepted) _wake();
    return accepted;
  }

  static void _unknown(
    DispatchTransaction tx,
    DispatchTask task,
    String reason,
  ) => tx.putTask(
    task.copyWith(
      runState: DispatchRunState.unknown,
      waitingReason: () => null,
      lastError: () => reason,
      historyEntry: '${task.activeAttemptId}：需人工核验 — $reason',
    ),
  );

  static void _finish(
    DispatchTransaction tx,
    DispatchTask task,
    DispatchLease lease,
  ) {
    _expect(lease.exited && lease.result != null);
    _expect(tx.release(task.resourceKey, task.taskId, lease.attemptId));
    tx.putTask(_terminal(task, lease.attemptId, lease.result!));
  }

  static DispatchTask _terminal(
    DispatchTask task,
    String attempt,
    DispatchResult result,
  ) {
    final succeeded = result.outcome == DispatchOutcome.success;
    final rejected = result.outcome == DispatchOutcome.rejected;
    return task.copyWith(
      stage: succeeded ? task.nextStage : task.stage,
      runState: succeeded || rejected
          ? DispatchRunState.idle
          : DispatchRunState.failed,
      activeAttemptId: () => null,
      waitingReason: () => null,
      blockingTaskTitle: () => null,
      lastError: () => result.error,
      commitHash: () => result.commitHash ?? task.commitHash,
      historyEntry:
          '$attempt：${result.outcome.name}${result.error == null ? '' : ' — ${result.error}'}',
    );
  }
}
