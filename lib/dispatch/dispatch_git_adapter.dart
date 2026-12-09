import 'dart:convert';

import 'package:path/path.dart' as p;

import 'commit_push_executor.dart';
import 'dispatch_models.dart';
import 'dispatch_scheduler.dart';
import 'dispatch_store.dart';

/// A durable UI confirmation. The repository path is always taken from the
/// task snapshot (the scheduler revalidates that path before each attempt).
final class DispatchGitConfirmation {
  const DispatchGitConfirmation(this.plan, {this.push = true});

  final CommitPushPlan plan;
  final bool push;

  String encode() => jsonEncode({
    'version': 1,
    'path': plan.repoPath,
    'branch': plan.branch,
    'head': plan.headSha,
    'remote': plan.remoteName,
    'ref': plan.remoteRef,
    'url': plan.remoteUrl,
    'paths': plan.paths,
    'message': plan.message,
    'baseline': ?plan.baselineChangedPaths,
    'push': push,
  });

  factory DispatchGitConfirmation.decode(String text, String projectPath) {
    final json = jsonDecode(text) as Map<String, dynamic>;
    final path = json['path'];
    if (json['version'] != 1 ||
        path is! String ||
        !p.equals(path, projectPath)) {
      throw StateError('Git confirmation does not match this project path');
    }
    // Older confirmations have no baseline; [CommitPushExecutor.execute] then
    // skips only the "newly appeared" check. A strict task contract is applied
    // separately and does not depend on this stored snapshot.
    final baseline = json['baseline'];
    return DispatchGitConfirmation(
      CommitPushPlan(
        repoPath: path,
        branch: json['branch'] as String,
        headSha: json['head'] as String,
        remoteName: json['remote'] as String,
        remoteRef: json['ref'] as String,
        remoteUrl: json['url'] as String,
        paths: (json['paths'] as List).cast<String>(),
        message: json['message'] as String,
        baselineChangedPaths: baseline is List ? baseline.cast<String>() : null,
      ),
      push: json['push'] as bool,
    );
  }
}

/// Opt-in adapter for an executor without its own process-tree ownership.
/// [proveExited] must cover this attempt's entire execution boundary, not just
/// the root Git process. When no proof is available, the attempt stays locked
/// for manual verification, even if Git reported success.
final class DispatchGitAdapter implements DispatchCommitAdapter {
  const DispatchGitAdapter({required this.executor, required this.proveExited});

  final CommitPushExecutor executor;
  final Future<bool> Function(DispatchTask task) proveExited;

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    Future<bool> emit(
      DispatchEventKind kind, {
      DispatchResult? result,
      String? detail,
    }) => report((
      attemptId: task.activeAttemptId,
      kind: kind,
      result: result,
      detail: detail,
    ));
    if (!await emit(DispatchEventKind.started)) return;
    final confirmation = DispatchGitConfirmation.decode(
      task.commitIntent!,
      task.projectPath,
    );
    DispatchResult result;
    try {
      final existing = task.commitHash;
      final done = existing == null
          ? await executor.execute(
              plan: confirmation.plan,
              push: confirmation.push,
              spec: task.spec,
            )
          : await executor.retryPush(
              plan: confirmation.plan,
              commitSha: existing,
            );
      result = (
        outcome: DispatchOutcome.success,
        error: null,
        commitHash: done.commitSha,
      );
    } on CommitPushException catch (error) {
      result = (
        outcome: DispatchOutcome.failure,
        error: error.message,
        commitHash:
            task.commitHash ??
            (error.stage == CommitPushStage.push ||
                    error.stage == CommitPushStage.commit
                ? error.commitSha
                : null),
      );
      if (error.reason == CommitPushFailure.timedOut ||
          error.stage == CommitPushStage.commit ||
          (error.stage == CommitPushStage.push && result.commitHash == null)) {
        await emit(DispatchEventKind.result, result: result);
        await emit(DispatchEventKind.uncertain, detail: error.message);
        return;
      }
    }
    if (!await emit(DispatchEventKind.result, result: result)) return;
    if (await proveExited(task)) {
      await emit(DispatchEventKind.exited);
    } else {
      await emit(DispatchEventKind.uncertain, detail: '未能证明 Git 执行单元已全部退出');
    }
  }
}

/// Production commit adapter for a [CommitPushExecutor] in managed Windows
/// mode. Because every Git invocation (and its helpers) is owned by a Job
/// Object, a normal return or a known [CommitPushException] already implies the
/// whole tree exited, so no separate proof callback is needed or accepted.
///
/// A timeout or an unproven tree exit is reported as `uncertain`, which keeps
/// the attempt's lease for explicit operator verification.
final class ProcessDispatchGitAdapter implements DispatchCommitAdapter {
  ProcessDispatchGitAdapter(this.executor) {
    if (!executor.managedWindows) {
      throw ArgumentError.value(
        executor,
        'executor',
        'ProcessDispatchGitAdapter requires managedWindows: true.',
      );
    }
  }

  final CommitPushExecutor executor;

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    Future<bool> emit(
      DispatchEventKind kind, {
      DispatchResult? result,
      String? detail,
    }) => report((
      attemptId: task.activeAttemptId,
      kind: kind,
      result: result,
      detail: detail,
    ));
    if (!await emit(DispatchEventKind.started)) return;
    final confirmation = DispatchGitConfirmation.decode(
      task.commitIntent!,
      task.projectPath,
    );
    DispatchResult result;
    try {
      final existing = task.commitHash;
      final done = existing == null
          ? await executor.execute(
              plan: confirmation.plan,
              push: confirmation.push,
              spec: task.spec,
            )
          : await executor.retryPush(
              plan: confirmation.plan,
              commitSha: existing,
            );
      result = (
        outcome: DispatchOutcome.success,
        error: null,
        commitHash: done.commitSha,
      );
      if (!await emit(DispatchEventKind.result, result: result)) return;
      // Managed execution proves the whole Git tree exited before returning.
      await emit(DispatchEventKind.exited);
    } on CommitPushException catch (error) {
      result = (
        // A scope violation is detected before any staging, so it is a known
        // rejection (the task stays at its stage) rather than a failure.
        outcome: error.reason == CommitPushFailure.scopeChanged
            ? DispatchOutcome.rejected
            : DispatchOutcome.failure,
        error: error.message,
        commitHash: task.commitHash ??
            (error.stage == CommitPushStage.commit ||
                    error.stage == CommitPushStage.push
                ? error.commitSha
                : null),
      );
      if (!await emit(DispatchEventKind.result, result: result)) return;
      if (error.reason == CommitPushFailure.timedOut ||
          error.reason == CommitPushFailure.treeExitUnproven) {
        await emit(DispatchEventKind.uncertain, detail: error.message);
      } else {
        // The whole tree exited before this known error was raised.
        await emit(DispatchEventKind.exited);
      }
    } on Object catch (error) {
      // An unexpected failure carries no exit proof; retain the lease.
      await emit(DispatchEventKind.uncertain, detail: '$error');
    }
  }
}
