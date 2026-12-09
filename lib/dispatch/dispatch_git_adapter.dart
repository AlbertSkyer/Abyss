import 'dart:convert';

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
    'push': push,
  });

  factory DispatchGitConfirmation.decode(String text, String projectPath) {
    final json = jsonDecode(text) as Map<String, dynamic>;
    if (json['version'] != 1 || json['path'] != projectPath) {
      throw StateError('Git confirmation does not match this project path');
    }
    return DispatchGitConfirmation(
      CommitPushPlan(
        repoPath: projectPath,
        branch: json['branch'] as String,
        headSha: json['head'] as String,
        remoteName: json['remote'] as String,
        remoteRef: json['ref'] as String,
        remoteUrl: json['url'] as String,
        paths: (json['paths'] as List).cast<String>(),
        message: json['message'] as String,
      ),
      push: json['push'] as bool,
    );
  }
}

/// Opt-in adapter; there is no application wiring in Phase 3A.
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
