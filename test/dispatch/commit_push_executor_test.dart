import 'dart:convert';
import 'dart:io';

import 'package:baocode/dispatch/commit_push_executor.dart';
import 'package:baocode/dispatch/dispatch_git_adapter.dart';
import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_scheduler.dart';
import 'package:baocode/dispatch/dispatch_store.dart';
import 'package:baocode/dispatch/repo_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory sandbox;
  late String work;
  late String bare;
  late CommitPushExecutor executor;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('abyss commit push ');
    work = p.join(sandbox.path, 'work repo');
    bare = p.join(sandbox.path, 'remote.git');

    await Directory(work).create(recursive: true);
    await _git(work, ['init', '--initial-branch=main']);
    await _git(work, ['config', 'user.name', 'Dispatch Test']);
    await _git(work, ['config', 'user.email', 'dispatch@example.com']);
    await _git(work, ['config', 'core.autocrlf', 'false']);
    await _git(work, ['config', 'commit.gpgsign', 'false']);
    await _git(work, ['config', 'push.gpgSign', 'false']);
    await _write(work, 'base.txt', 'base\n');
    await _git(work, ['add', 'base.txt']);
    await _git(work, ['commit', '-m', 'base']);

    await _git(sandbox.path, ['init', '--bare', '--initial-branch=main', bare]);
    await _git(work, ['remote', 'add', 'origin', bare]);
    await _git(work, ['push', '-u', 'origin', 'main']);

    executor = CommitPushExecutor();
  });

  tearDown(() async {
    try {
      await sandbox.delete(recursive: true);
    } on FileSystemException {
      // A Git process may still be releasing a file on Windows.
    }
  });

  test(
    'preflight reads branch, HEAD, upstream and NUL-separated names',
    () async {
      await _write(work, 'file with spaces.txt', 'one\n');
      await _write(work, "quote'file.txt", 'two\n');
      await _write(work, 'unicode-é.txt', 'three\n');

      final preflight = await executor.preflight(repoPath: work);

      expect(preflight.branch, 'main');
      expect(preflight.headSha, await _rev(work, 'HEAD'));
      expect(preflight.remoteName, 'origin');
      expect(preflight.remoteRef, 'refs/heads/main');
      expect(
        p.equals(preflight.remoteUrl, bare),
        isTrue,
        reason: 'remote URL was ${preflight.remoteUrl}',
      );
      expect(preflight.changedPaths, [
        'file with spaces.txt',
        "quote'file.txt",
        'unicode-é.txt',
      ]);
    },
  );

  test('preflight rejects a non-empty index', () async {
    await _write(work, 'staged.txt', 'staged\n');
    await _git(work, ['add', 'staged.txt']);

    await expectLater(
      executor.preflight(repoPath: work),
      throwsA(
        _failure(CommitPushStage.preflight, CommitPushFailure.dirtyIndex),
      ),
    );
  });

  test('preflight rejects a detached HEAD', () async {
    await _git(work, ['checkout', '--detach']);

    await expectLater(
      executor.preflight(repoPath: work),
      throwsA(
        _failure(CommitPushStage.preflight, CommitPushFailure.detachedHead),
      ),
    );
  });

  test(
    'queued Git commits under its lease and hands off only with exit proof',
    () async {
      var proveExit = false;
      final worker = _CompletedWorker();
      final store = SerialDispatchStore.memory();
      final adapter = DispatchGitAdapter(
        executor: executor,
        proveExited: (task) async {
          expect(
            await store.transaction(
              (tx) => tx.lease(task.resourceKey)?.attemptId,
            ),
            task.activeAttemptId,
          );
          return proveExit;
        },
      );
      final queue = DispatchScheduler(
        store: store,
        identity: _FixtureIdentity(),
        worker: worker,
        commit: adapter,
      );
      await queue.start();
      for (var i = 0; i < 2; i++) {
        final task = await queue.enqueue(
          requestId: '$i',
          title: 'task $i',
          prompt: 'worker',
          projectPath: work,
        );
        await queue.settle();
        await queue.approveHumanReview(task.taskId);
        final filename = 'selected-$i.txt';
        await _write(work, filename, 'selected\n');
        final confirmation = DispatchGitConfirmation(
          CommitPushPlan.confirm(
            await executor.preflight(repoPath: work),
            paths: [filename],
            message: 'dispatch $i',
          ),
        );
        await queue.confirmCommit(task.taskId, confirmation.encode());
        await queue.settle();
        final snapshot = (await queue.tasks()).singleWhere(
          (t) => t.taskId == task.taskId,
        );
        if (!proveExit) {
          expect(snapshot.runState, DispatchRunState.unknown);
          final lease = (await store.transaction(
            (tx) => tx.lease(snapshot.resourceKey),
          ))!;
          expect(lease.result?.commitHash, await _rev(work, 'HEAD'));
          expect(lease.exited, isFalse);
          await queue.verifyUnknown(
            task.taskId,
            attemptId: lease.attemptId,
            operator: 'fixture',
            reason: 'verified fixture',
            confirmedExited: true,
            reviewedChanges: true,
            succeeded: true,
          );
          proveExit = true;
        } else {
          expect(snapshot.stage, DispatchStage.delivered);
          expect(snapshot.commitHash, await _rev(bare, 'refs/heads/main'));
          expect(
            await store.transaction((tx) => tx.lease(snapshot.resourceKey)),
            isNull,
          );
        }
      }
    },
  );

  test('execute commits and pushes only the selected literal paths', () async {
    await _write(work, 'selected.txt', 'selected\n');
    await _write(work, 'other.txt', 'other\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['selected.txt'],
      message: 'dispatch: selected only',
    );

    final result = await executor.execute(plan: plan);

    expect(result.pushed, isTrue);
    expect(result.branch, 'main');
    expect(result.remoteName, 'origin');
    expect(result.remoteRef, 'refs/heads/main');
    expect(result.commitSha, await _rev(work, 'HEAD'));
    expect(await _rev(work, 'HEAD^1'), preflight.headSha);
    expect(await _rev(bare, 'refs/heads/main'), result.commitSha);
    expect(
      await _names(work, [
        'diff-tree',
        '--no-commit-id',
        '--name-only',
        '-r',
        '-z',
        '--no-renames',
        result.commitSha,
      ]),
      ['selected.txt'],
    );
    expect(await _names(work, _stagedNames), isEmpty);
    expect(
      (await _git(work, ['log', '-1', '--format=%s'])).stdout.toString().trim(),
      'dispatch: selected only',
    );
    expect(
      (await _git(work, ['status', '--porcelain'])).stdout.toString(),
      contains('?? other.txt'),
    );
  });

  test(
    'execute refuses directories, traversal, magic and duplicates',
    () async {
      await _write(work, 'changed.txt', 'changed\n');
      await Directory(p.join(work, 'folder')).create();
      await _write(work, 'folder/nested.txt', 'nested\n');
      final preflight = await executor.preflight(repoPath: work);

      CommitPushPlan raw(List<String> paths) => CommitPushPlan(
        repoPath: preflight.repoPath,
        branch: preflight.branch,
        headSha: preflight.headSha,
        remoteName: preflight.remoteName,
        remoteRef: preflight.remoteRef,
        remoteUrl: preflight.remoteUrl,
        paths: paths,
        message: 'bad selection',
      );

      for (final paths in <List<String>>[
        ['folder'],
        ['../outside.txt'],
        [':(glob)**'],
        ['changed.txt', 'changed.txt'],
      ]) {
        await expectLater(
          executor.execute(plan: raw(paths)),
          throwsA(
            _failure(
              CommitPushStage.revalidate,
              CommitPushFailure.invalidSelection,
            ),
          ),
          reason: '$paths must be rejected',
        );
      }

      expect(await _rev(work, 'HEAD'), preflight.headSha);
      expect(await _names(work, _stagedNames), isEmpty);
    },
  );

  test('execute revalidates the branch', () async {
    await _write(work, 'change.txt', 'one\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['change.txt'],
      message: 'dispatch: branch check',
    );

    await _git(work, ['switch', '-c', 'feature']);

    await expectLater(
      executor.execute(plan: plan),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.planChanged),
      ),
    );
    expect(await _rev(work, 'HEAD'), preflight.headSha);
    expect(await _names(work, _stagedNames), isEmpty);
  });

  test('execute revalidates HEAD', () async {
    await _write(work, 'change.txt', 'one\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['change.txt'],
      message: 'dispatch: head check',
    );

    await _write(work, 'concurrent.txt', 'concurrent\n');
    await _git(work, ['add', 'concurrent.txt']);
    await _git(work, ['commit', '-m', 'concurrent']);
    final concurrentHead = await _rev(work, 'HEAD');

    await expectLater(
      executor.execute(plan: plan),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.planChanged),
      ),
    );
    expect(await _rev(work, 'HEAD'), concurrentHead);
    expect(await _names(work, _stagedNames), isEmpty);
  });

  test('execute revalidates the upstream URL', () async {
    await _write(work, 'change.txt', 'one\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['change.txt'],
      message: 'dispatch: url check',
    );

    final otherRemote = p.join(sandbox.path, 'other.git');
    await _git(sandbox.path, [
      'init',
      '--bare',
      '--initial-branch=main',
      otherRemote,
    ]);
    await _git(work, ['remote', 'set-url', 'origin', otherRemote]);

    await expectLater(
      executor.execute(plan: plan),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.planChanged),
      ),
    );
    expect(await _rev(work, 'HEAD'), preflight.headSha);
  });

  test('execute revalidates the upstream ref', () async {
    await _write(work, 'change.txt', 'one\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['change.txt'],
      message: 'dispatch: ref check',
    );

    await _git(work, [
      'config',
      'branch.main.merge',
      'refs/heads/somewhere-else',
    ]);

    await expectLater(
      executor.execute(plan: plan),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.planChanged),
      ),
    );
    expect(await _rev(work, 'HEAD'), preflight.headSha);
  });

  test('execute revalidates the index without cleaning it', () async {
    await _write(work, 'change.txt', 'one\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['change.txt'],
      message: 'dispatch: index check',
    );

    await _write(work, 'staged-later.txt', 'staged\n');
    await _git(work, ['add', 'staged-later.txt']);

    await expectLater(
      executor.execute(plan: plan),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.dirtyIndex),
      ),
    );
    expect(await _rev(work, 'HEAD'), preflight.headSha);
    expect(await _names(work, _stagedNames), ['staged-later.txt']);
  });

  test(
    'a failed push keeps the commit and retry pushes the same hash',
    () async {
      await _write(work, 'change.txt', 'after\n');
      final preflight = await executor.preflight(repoPath: work);
      final plan = CommitPushPlan.confirm(
        preflight,
        paths: ['change.txt'],
        message: 'dispatch: retryable',
      );

      // Advance the remote main to a sibling of HEAD. The later local commit is
      // therefore a non-fast-forward, so a force-less push must fail.
      final tree = await _rev(work, 'HEAD^{tree}');
      final remoteOnly = (await _git(work, [
        'commit-tree',
        tree,
        '-p',
        preflight.headSha,
        '-m',
        'remote only',
      ])).stdout.toString().trim();
      await _git(work, ['push', 'origin', '$remoteOnly:refs/heads/main']);
      expect(await _rev(bare, 'refs/heads/main'), remoteOnly);

      late CommitPushException failure;
      try {
        await executor.execute(plan: plan);
        fail('the non-fast-forward push should have failed');
      } on CommitPushException catch (error) {
        failure = error;
      }

      expect(failure.stage, CommitPushStage.push);
      expect(failure.reason, CommitPushFailure.pushFailed);
      final commitSha = failure.commitSha;
      expect(commitSha, isNotNull);
      expect(await _rev(work, 'HEAD'), commitSha);
      expect(await _rev(work, 'HEAD^1'), preflight.headSha);
      expect(await _rev(bare, 'refs/heads/main'), remoteOnly);

      // Make retry's precondition awkward: a dirty work tree and a remote that
      // is back at the confirmed parent. Retry must not create a second commit.
      await _write(work, 'change.txt', 'edited after the failed push\n');
      await _git(bare, ['update-ref', 'refs/heads/main', preflight.headSha]);

      final retried = await executor.retryPush(
        plan: plan,
        commitSha: commitSha!,
      );

      expect(retried.pushed, isTrue);
      expect(retried.commitSha, commitSha);
      expect(await _rev(work, 'HEAD'), commitSha);
      expect(await _rev(work, 'HEAD^1'), preflight.headSha);
      expect(await _rev(bare, 'refs/heads/main'), commitSha);
      expect(
        (await _git(work, [
          'log',
          '--format=%s',
          '-1',
        ])).stdout.toString().trim(),
        'dispatch: retryable',
      );
      expect(
        (await _git(work, ['status', '--porcelain'])).stdout.toString(),
        contains(' M change.txt'),
      );
    },
  );

  test('retryPush refuses a changed destination, branch or HEAD', () async {
    await _write(work, 'change.txt', 'one\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['change.txt'],
      message: 'dispatch: retry checks',
    );

    final localOnly = await executor.execute(plan: plan, push: false);
    expect(localOnly.pushed, isFalse);
    expect(localOnly.commitSha, await _rev(work, 'HEAD'));
    expect(await _rev(bare, 'refs/heads/main'), preflight.headSha);

    final otherRemote = p.join(sandbox.path, 'other.git');
    await _git(sandbox.path, [
      'init',
      '--bare',
      '--initial-branch=main',
      otherRemote,
    ]);
    await _git(work, ['remote', 'set-url', 'origin', otherRemote]);
    await expectLater(
      executor.retryPush(plan: plan, commitSha: localOnly.commitSha),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.planChanged),
      ),
    );

    await _git(work, ['remote', 'set-url', 'origin', bare]);
    await _git(work, ['switch', '-c', 'another-branch']);
    await expectLater(
      executor.retryPush(plan: plan, commitSha: localOnly.commitSha),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.planChanged),
      ),
    );

    await _git(work, ['switch', 'main']);
    await _git(work, ['commit', '--allow-empty', '-m', 'local head moved']);
    final movedHead = await _rev(work, 'HEAD');
    expect(movedHead, isNot(localOnly.commitSha));
    await expectLater(
      executor.retryPush(plan: plan, commitSha: localOnly.commitSha),
      throwsA(
        _failure(CommitPushStage.revalidate, CommitPushFailure.planChanged),
      ),
    );
    expect(await _rev(bare, 'refs/heads/main'), preflight.headSha);
  });

  test('local commit and push hooks are disabled', () async {
    final hooks = Directory(p.join(work, '.custom-hooks'));
    await hooks.create();
    for (final name in [
      'pre-commit',
      'commit-msg',
      'post-commit',
      'pre-push',
    ]) {
      await File(p.join(hooks.path, name)).writeAsString(
        '#!/bin/sh\n'
        'echo ran > hook-ran-$name.txt\n'
        'exit 1\n',
      );
    }
    await _git(work, ['config', 'core.hooksPath', hooks.path]);

    // First prove the configured hook blocks a normal commit.
    final probe = await _gitResult(work, [
      'commit',
      '--allow-empty',
      '-m',
      'hook probe',
    ]);
    expect(probe.exitCode, isNot(0));
    final preCommitSentinel = File(p.join(work, 'hook-ran-pre-commit.txt'));
    expect(await preCommitSentinel.exists(), isTrue);
    await preCommitSentinel.delete();

    await _write(work, 'hooked.txt', 'hooked\n');
    final preflight = await executor.preflight(repoPath: work);
    final plan = CommitPushPlan.confirm(
      preflight,
      paths: ['hooked.txt'],
      message: 'dispatch: hooks disabled',
    );

    final result = await executor.execute(plan: plan);

    expect(result.pushed, isTrue);
    expect(await _rev(bare, 'refs/heads/main'), result.commitSha);
    for (final name in [
      'pre-commit',
      'commit-msg',
      'post-commit',
      'pre-push',
    ]) {
      expect(
        await File(p.join(work, 'hook-ran-$name.txt')).exists(),
        isFalse,
        reason: '$name must not run',
      );
    }
  });
}

class _FixtureIdentity implements RepoIdentityResolver {
  @override
  Future<String> resolve(String projectPath) async => projectPath;
}

class _CompletedWorker implements DispatchWorkerAdapter {
  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    await report((
      attemptId: task.activeAttemptId,
      kind: DispatchEventKind.result,
      detail: null,
      result: (outcome: DispatchOutcome.success, error: null, commitHash: null),
    ));
    await report((
      attemptId: task.activeAttemptId,
      kind: DispatchEventKind.exited,
      detail: null,
      result: null,
    ));
  }
}

const List<String> _stagedNames = <String>[
  'diff',
  '--cached',
  '--name-only',
  '-z',
  '--no-renames',
];

Matcher _failure(CommitPushStage stage, CommitPushFailure reason) =>
    isA<CommitPushException>()
        .having((error) => error.stage, 'stage', stage)
        .having((error) => error.reason, 'reason', reason);

Future<void> _write(String root, String relative, String text) async {
  final file = File(p.join(root, relative));
  await file.parent.create(recursive: true);
  await file.writeAsString(text);
}

Future<String> _rev(String directory, String revision) async {
  final result = await _git(directory, ['rev-parse', revision]);
  return result.stdout.toString().trim();
}

Future<List<String>> _names(String directory, List<String> arguments) async {
  final result = await _git(directory, arguments);
  final parts = (result.stdout as String).split('\u0000');
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  parts.sort();
  return parts;
}

Future<ProcessResult> _gitResult(String directory, List<String> arguments) {
  return Process.run(
    'git',
    arguments,
    workingDirectory: directory,
    environment: <String, String>{
      ...Platform.environment,
      'GIT_TERMINAL_PROMPT': '0',
    },
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
}

Future<ProcessResult> _git(String directory, List<String> arguments) async {
  final result = await _gitResult(directory, arguments);
  if (result.exitCode != 0) {
    throw StateError(
      'git ${arguments.join(' ')} failed (${result.exitCode}):\n'
      '${result.stderr}\n${result.stdout}',
    );
  }
  return result;
}
