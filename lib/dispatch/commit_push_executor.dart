import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'dispatch_models.dart';
import 'windows_job_process.dart';

/// The point in the confirmed "commit and push" flow at which an error was
/// detected.
enum CommitPushStage { preflight, revalidate, stage, verifyIndex, commit, push }

/// A stable, typed reason a commit/push attempt was rejected or failed.
enum CommitPushFailure {
  notARepository,
  repositoryRootMismatch,
  noCommit,
  detachedHead,
  dirtyIndex,
  missingUpstream,
  unsupportedUpstream,
  invalidSelection,
  planChanged,
  gitFailed,
  timedOut,

  /// The owned process tree could not be proven exited. The attempt must stay
  /// unknown/leased for manual verification, even if Git printed a result.
  treeExitUnproven,

  /// New changes appeared after confirmation (or a strict task contract is
  /// violated). Raised before any staging, so it is a known rejection and not
  /// an uncertain execution.
  scopeChanged,
  pushFailed,
  pushVerificationFailed,
}

/// An error raised by [CommitPushExecutor].
///
/// When [commitSha] is set, the local commit already exists and must be kept:
/// a failed push is retried with [CommitPushExecutor.retryPush], never by
/// recreating the commit.
final class CommitPushException implements Exception {
  const CommitPushException({
    required this.stage,
    required this.reason,
    required this.message,
    this.commitSha,
    this.exitCode,
    this.stderr,
  });

  final CommitPushStage stage;
  final CommitPushFailure reason;
  final String message;
  final String? commitSha;
  final int? exitCode;
  final String? stderr;

  @override
  String toString() {
    final details = <String>[
      'CommitPushException(${stage.name}/${reason.name}): $message',
    ];
    if (commitSha != null) details.add('commit: $commitSha');
    if (exitCode != null) details.add('exit code: $exitCode');
    if (stderr != null && stderr!.trim().isNotEmpty) {
      details.add(stderr!.trim());
    }
    return details.join('\n');
  }
}

/// The repository state captured before the human confirms the one-second
/// commit sheet.
///
/// [changedPaths] is the exact list of files the confirmation UI may offer.
/// It is read from NUL-separated Git output and is repository-root relative
/// with forward slashes.
final class CommitPushPreflight {
  const CommitPushPreflight._({
    required this.repoPath,
    required this.branch,
    required this.headSha,
    required this.remoteName,
    required this.remoteRef,
    required this.remoteUrl,
    required this.changedPaths,
  });

  final String repoPath;
  final String branch;
  final String headSha;
  final String remoteName;

  /// The push destination branch, for example `refs/heads/main`.
  final String remoteRef;
  final String remoteUrl;
  final List<String> changedPaths;
}

/// The immutable plan the human confirmed: the repository identity, the
/// selected literal files and the commit message.
///
/// Prefer [CommitPushPlan.confirm] for UI input; the bare constructor exists
/// for tests and persistence, and every field is revalidated by
/// [CommitPushExecutor.execute] before anything is staged.
final class CommitPushPlan {
  CommitPushPlan({
    required this.repoPath,
    required this.branch,
    required this.headSha,
    required this.remoteName,
    required this.remoteRef,
    required this.remoteUrl,
    required Iterable<String> paths,
    required this.message,
    Iterable<String>? baselineChangedPaths,
  }) : paths = List<String>.unmodifiable(paths),
       baselineChangedPaths = baselineChangedPaths == null
           ? null
           : List<String>.unmodifiable(baselineChangedPaths);

  /// Builds a plan from a [preflight] snapshot and the files the human ticked.
  ///
  /// Throws [ArgumentError] if the selection is empty, unsafe, contains a
  /// directory-like path or a path that was not changed in [preflight].
  factory CommitPushPlan.confirm(
    CommitPushPreflight preflight, {
    required Iterable<String> paths,
    required String message,
  }) {
    final selected = paths.toList();
    if (selected.isEmpty) {
      throw ArgumentError.value(paths, 'paths', 'Select at least one file.');
    }
    if (message.trim().isEmpty) {
      throw ArgumentError.value(message, 'message', 'The message is empty.');
    }
    if (message.contains('\u0000')) {
      throw ArgumentError.value(message, 'message', 'The message has a NUL.');
    }
    final changed = preflight.changedPaths.toSet();
    final seen = <String>{};
    for (final path in selected) {
      final problem = _pathProblem(path);
      if (problem != null) {
        throw ArgumentError.value(path, 'paths', problem);
      }
      if (!seen.add(path)) {
        throw ArgumentError.value(path, 'paths', 'Duplicate path.');
      }
      if (!changed.contains(path)) {
        throw ArgumentError.value(
          path,
          'paths',
          'The path is not one of the changed files.',
        );
      }
    }
    return CommitPushPlan(
      repoPath: preflight.repoPath,
      branch: preflight.branch,
      headSha: preflight.headSha,
      remoteName: preflight.remoteName,
      remoteRef: preflight.remoteRef,
      remoteUrl: preflight.remoteUrl,
      paths: selected,
      message: message,
      baselineChangedPaths: preflight.changedPaths,
    );
  }

  final String repoPath;
  final String branch;
  final String headSha;
  final String remoteName;
  final String remoteRef;
  final String remoteUrl;
  final List<String> paths;
  final String message;

  /// Every path Git reported as changed when the human confirmed. [execute]
  /// rejects any changed path that appears afterwards but is not selected, so
  /// new work cannot be committed by a stale confirmation. Null for plans
  /// built without a preflight snapshot (for example older persisted plans or
  /// tests); the "newly appeared" guard is then skipped, but a strict
  /// [DispatchTaskSpec] still applies.
  final List<String>? baselineChangedPaths;
}

/// A read-only, bounded view of the pending changes in a work tree.
///
/// [changedPaths] is every changed, untracked or otherwise pending path Git
/// reported (repository-wide); callers must not assume the task owns any of
/// them. [patch] is a unified diff capped near the requested size (bytes in
/// managed mode); [truncated] says whether more output was dropped.
final class CommitPushDiffPreview {
  const CommitPushDiffPreview({
    required this.repoPath,
    required this.headSha,
    required this.changedPaths,
    required this.patch,
    required this.truncated,
  });

  final String repoPath;
  final String headSha;
  final List<String> changedPaths;
  final String patch;
  final bool truncated;
}

/// The result of a successful commit, and optionally push.
final class CommitPushResult {
  const CommitPushResult({
    required this.commitSha,
    required this.pushed,
    required this.branch,
    required this.remoteName,
    required this.remoteRef,
  });

  final String commitSha;
  final bool pushed;
  final String branch;
  final String remoteName;
  final String remoteRef;
}

/// Runs the confirmed `git add -> commit -> push` sequence without any UI or
/// host wiring.
///
/// The caller must hold the current dispatch attempt's repository lock for the
/// whole [execute] and [retryPush] call. This class does not acquire, prove or
/// release that lock, and it does not touch the dispatch database.
///
/// Local client-side hooks are suppressed for commit and push by pointing
/// `core.hooksPath` at a fresh empty directory and passing `--no-verify`.
/// Server-side hooks, clean/smudge filters, credential helpers, signing
/// programs and transport helpers can still start processes; Git exit status
/// alone is not proof that such a process tree has exited.
///
/// With [managedWindows] every Git invocation, including its helpers, runs in
/// an owned Windows Job Object. [execute], [retryPush] and [preflight] then
/// return, or raise a known [CommitPushException], only after the whole tree
/// exited. A timeout raises [CommitPushFailure.timedOut]; a tree that cannot be
/// proven empty raises [CommitPushFailure.treeExitUnproven]. Callers must treat
/// both as unknown and retain their lease.
final class CommitPushExecutor {
  factory CommitPushExecutor({
    String gitExecutable = 'git',
    Duration timeout = const Duration(minutes: 2),
    bool managedWindows = false,
  }) {
    if (managedWindows) {
      if (!Platform.isWindows) {
        throw UnsupportedError('managedWindows requires Windows');
      }
      if (!p.windows.isAbsolute(gitExecutable) ||
          !gitExecutable.toLowerCase().endsWith('.exe')) {
        throw ArgumentError.value(
          gitExecutable,
          'gitExecutable',
          'Managed mode requires an absolute native git .exe path.',
        );
      }
    }
    return CommitPushExecutor._(gitExecutable, timeout, managedWindows);
  }

  CommitPushExecutor._(
    this._gitExecutable,
    this._timeout,
    this._managedWindows,
  );

  /// The supported hook-suppression boundary, for callers that need to show
  /// the limitation in the confirmation UI or scheduler diagnostics.
  static const String hookLimitations =
      'Only local client-side hooks are disabled. Server-side hooks, '
      'clean/smudge filters, credential helpers, signing programs and '
      'transport helpers are outside the executor boundary.';

  static const Set<String> _redirectingGitVariables = <String>{
    'GIT_DIR',
    'GIT_WORK_TREE',
    'GIT_INDEX_FILE',
    'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_COMMON_DIR',
    'GIT_NAMESPACE',
    'GIT_PREFIX',
    'GIT_CEILING_DIRECTORIES',
    'GIT_DISCOVERY_ACROSS_FILESYSTEM',
  };

  static final RegExp _shaPattern = RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$');

  static const Duration _terminateTimeout = Duration(seconds: 10);

  final String _gitExecutable;
  final Duration _timeout;
  final bool _managedWindows;

  /// Whether each Git invocation is owned by a Job Object whose whole-tree
  /// exit is proven before a result or known error is reported.
  bool get managedWindows => _managedWindows;

  /// Captures the branch, HEAD, upstream destination and changed files.
  ///
  /// Rejects detached HEAD, a missing upstream, an unsupported upstream and a
  /// non-empty index. [repoPath] must be the absolute root of the work tree.
  Future<CommitPushPreflight> preflight({required String repoPath}) async {
    final root = await _repoRoot(repoPath, CommitPushStage.preflight);
    final branch = await _currentBranch(root, CommitPushStage.preflight);
    if (branch == null) {
      throw const CommitPushException(
        stage: CommitPushStage.preflight,
        reason: CommitPushFailure.detachedHead,
        message: 'HEAD is detached; check out a branch before committing.',
      );
    }
    final head = await _tryHead(root, CommitPushStage.preflight);
    if (head == null) {
      throw const CommitPushException(
        stage: CommitPushStage.preflight,
        reason: CommitPushFailure.noCommit,
        message: 'The repository has no commit at HEAD.',
      );
    }
    final upstream = await _readUpstream(
      root,
      branch,
      CommitPushStage.preflight,
    );
    await _requireCleanIndex(root, CommitPushStage.preflight);
    final changed = await _changedPaths(root, CommitPushStage.preflight);
    return CommitPushPreflight._(
      repoPath: root,
      branch: branch,
      headSha: head,
      remoteName: upstream.remoteName,
      remoteRef: upstream.remoteRef,
      remoteUrl: upstream.remoteUrl,
      changedPaths: List<String>.unmodifiable(changed),
    );
  }

  /// Alias of [preflight] for callers that name this confirmation step.
  Future<CommitPushPreflight> prepare({required String repoPath}) =>
      preflight(repoPath: repoPath);

  /// Returns the pending changes and a size-capped diff without writing
  /// anything. Textconv and external diff drivers are disabled. In managed
  /// mode the Git process (and any helper) is Job-Object owned and must exit
  /// before the preview resolves.
  Future<CommitPushDiffPreview> previewDiff({
    required String repoPath,
    int maxBytes = 64 * 1024,
  }) async {
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'Must be positive.');
    }
    final root = await _repoRoot(repoPath, CommitPushStage.preflight);
    final head = await _tryHead(root, CommitPushStage.preflight);
    if (head == null) {
      throw const CommitPushException(
        stage: CommitPushStage.preflight,
        reason: CommitPushFailure.noCommit,
        message: 'The repository has no commit at HEAD to diff against.',
      );
    }
    final changed = await _changedPaths(root, CommitPushStage.preflight);
    final patch = await _runGit(
      root,
      <String>[
        'diff',
        '--no-ext-diff',
        '--no-textconv',
        '--no-color',
        '--no-renames',
        'HEAD',
        '--',
      ],
      stage: CommitPushStage.preflight,
      maxBytes: maxBytes,
    );
    return CommitPushDiffPreview(
      repoPath: root,
      headSha: head,
      changedPaths: List<String>.unmodifiable(changed),
      patch: patch.stdout,
      truncated: patch.truncated,
    );
  }

  /// Revalidates [plan], stages exactly [CommitPushPlan.paths], verifies the
  /// index, commits, and (when [push] is true) pushes the exact commit hash to
  /// the confirmed destination.
  ///
  /// Before any write, a changed path that appeared after [plan]'s confirmed
  /// baseline and is not selected, or (with a strict [spec]) any changed path
  /// outside the task contract, rejects with [CommitPushFailure.scopeChanged].
  /// That rejection means nothing was staged or committed.
  ///
  /// A push failure leaves the local commit and branch unchanged and reports
  /// its hash in [CommitPushException.commitSha].
  Future<CommitPushResult> execute({
    required CommitPushPlan plan,
    bool push = true,
    DispatchTaskSpec? spec,
  }) async {
    final root = await _repoRoot(plan.repoPath, CommitPushStage.revalidate);
    await _revalidatePlan(root, plan, spec);

    final hooks = await Directory.systemTemp.createTemp(
      'abyss-dispatch-hooks-',
    );
    try {
      final hooksPath = _configPath(hooks.path);
      await _runGit(root, <String>[
        '--literal-pathspecs',
        'add',
        '--',
        ...plan.paths,
      ], stage: CommitPushStage.stage);

      await _verifyStaged(root, plan, CommitPushStage.verifyIndex);

      final commit = await _runGit(
        root,
        <String>[
          '-c',
          'core.hooksPath=$hooksPath',
          'commit',
          '--no-verify',
          '-m',
          plan.message,
        ],
        stage: CommitPushStage.commit,
        allowFailure: true,
      );
      if (commit.exitCode != 0) {
        final headNow = await _tryHead(root, CommitPushStage.commit);
        final created = headNow != null && !_sameSha(headNow, plan.headSha)
            ? headNow
            : null;
        throw CommitPushException(
          stage: CommitPushStage.commit,
          reason: CommitPushFailure.gitFailed,
          message: 'git commit failed.',
          commitSha: created,
          exitCode: commit.exitCode,
          stderr: _clean(commit.stderr),
        );
      }

      final commitSha = await _tryHead(root, CommitPushStage.commit);
      if (commitSha == null) {
        throw const CommitPushException(
          stage: CommitPushStage.commit,
          reason: CommitPushFailure.gitFailed,
          message: 'git commit did not leave a readable HEAD.',
        );
      }
      await _verifyCommit(root, commitSha, plan, CommitPushStage.commit);

      if (!push) {
        return CommitPushResult(
          commitSha: commitSha,
          pushed: false,
          branch: plan.branch,
          remoteName: plan.remoteName,
          remoteRef: plan.remoteRef,
        );
      }

      try {
        await _push(root, plan, commitSha, hooksPath);
      } on CommitPushException catch (error) {
        throw CommitPushException(
          stage: CommitPushStage.push,
          reason: error.reason,
          message: error.message,
          commitSha: commitSha,
          exitCode: error.exitCode,
          stderr: error.stderr,
        );
      }
      return CommitPushResult(
        commitSha: commitSha,
        pushed: true,
        branch: plan.branch,
        remoteName: plan.remoteName,
        remoteRef: plan.remoteRef,
      );
    } finally {
      try {
        await hooks.delete(recursive: true);
      } on FileSystemException {
        // The hook directory is outside the repository; a leftover empty
        // directory is harmless.
      }
    }
  }

  /// Pushes an already-created [commitSha] again after a failed push.
  ///
  /// Verifies the same branch, HEAD, upstream remote and destination, and the
  /// commit's confirmed parent. It never stages, amends or creates a commit,
  /// never forces and never rebases.
  Future<CommitPushResult> retryPush({
    required CommitPushPlan plan,
    required String commitSha,
  }) async {
    final root = await _repoRoot(plan.repoPath, CommitPushStage.revalidate);
    final branch = await _currentBranch(root, CommitPushStage.revalidate);
    if (branch == null || branch != plan.branch) {
      throw const CommitPushException(
        stage: CommitPushStage.revalidate,
        reason: CommitPushFailure.planChanged,
        message: 'The current branch changed after confirmation.',
      );
    }
    final head = await _tryHead(root, CommitPushStage.revalidate);
    if (head == null || !_sameSha(head, commitSha)) {
      throw CommitPushException(
        stage: CommitPushStage.revalidate,
        reason: CommitPushFailure.planChanged,
        message: 'HEAD is not the commit that failed to push.',
        commitSha: head,
      );
    }
    if (_sameSha(head, plan.headSha)) {
      throw const CommitPushException(
        stage: CommitPushStage.revalidate,
        reason: CommitPushFailure.planChanged,
        message: 'The failed commit is missing from the local branch.',
      );
    }
    final upstream = await _readUpstream(
      root,
      plan.branch,
      CommitPushStage.revalidate,
    );
    _requireSameUpstream(
      upstream,
      plan,
      CommitPushStage.revalidate,
      commitSha: head,
    );
    await _verifyCommitParent(
      root,
      head,
      plan.headSha,
      CommitPushStage.revalidate,
    );
    await _verifyCommitPaths(root, head, plan, CommitPushStage.revalidate);

    final hooks = await Directory.systemTemp.createTemp(
      'abyss-dispatch-hooks-',
    );
    try {
      await _push(root, plan, head, _configPath(hooks.path));
      return CommitPushResult(
        commitSha: head,
        pushed: true,
        branch: plan.branch,
        remoteName: plan.remoteName,
        remoteRef: plan.remoteRef,
      );
    } finally {
      try {
        await hooks.delete(recursive: true);
      } on FileSystemException {
        // See execute().
      }
    }
  }

  Future<String> _repoRoot(String repoPath, CommitPushStage stage) async {
    if (repoPath.trim().isEmpty || !p.isAbsolute(repoPath)) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.notARepository,
        message: 'The repository path must be absolute: $repoPath',
      );
    }
    if (!await Directory(repoPath).exists()) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.notARepository,
        message: 'The repository path does not exist: $repoPath',
      );
    }
    final result = await _runGit(
      repoPath,
      const <String>['rev-parse', '--show-toplevel'],
      stage: stage,
      allowFailure: true,
    );
    final top = result.stdout.trim();
    if (result.exitCode != 0 || top.isEmpty) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.notARepository,
        message: 'Not a Git work tree: $repoPath',
        exitCode: result.exitCode,
        stderr: _clean(result.stderr),
      );
    }
    final requestedRoot = _canonicalPath(repoPath);
    final actualRoot = _canonicalPath(top);
    if (!p.equals(requestedRoot, actualRoot)) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.repositoryRootMismatch,
        message: 'The path is not the work tree root (root is $actualRoot).',
      );
    }
    return actualRoot;
  }

  Future<void> _revalidatePlan(
    String root,
    CommitPushPlan plan,
    DispatchTaskSpec? spec,
  ) async {
    if (plan.message.trim().isEmpty || plan.message.contains('\u0000')) {
      throw const CommitPushException(
        stage: CommitPushStage.revalidate,
        reason: CommitPushFailure.invalidSelection,
        message: 'The commit message is empty or invalid.',
      );
    }
    if (plan.paths.isEmpty) {
      throw const CommitPushException(
        stage: CommitPushStage.revalidate,
        reason: CommitPushFailure.invalidSelection,
        message: 'No files were selected.',
      );
    }

    final branch = await _currentBranch(root, CommitPushStage.revalidate);
    if (branch == null || branch != plan.branch) {
      throw const CommitPushException(
        stage: CommitPushStage.revalidate,
        reason: CommitPushFailure.planChanged,
        message: 'The current branch changed after confirmation.',
      );
    }
    final head = await _tryHead(root, CommitPushStage.revalidate);
    if (head == null || !_sameSha(head, plan.headSha)) {
      throw CommitPushException(
        stage: CommitPushStage.revalidate,
        reason: CommitPushFailure.planChanged,
        message: 'HEAD changed after confirmation.',
        commitSha: head,
      );
    }
    final upstream = await _readUpstream(
      root,
      plan.branch,
      CommitPushStage.revalidate,
    );
    _requireSameUpstream(upstream, plan, CommitPushStage.revalidate);
    await _requireCleanIndex(root, CommitPushStage.revalidate);

    final changed = await _changedPaths(root, CommitPushStage.revalidate);
    final changedSet = changed.toSet();
    final seen = <String>{};
    for (final path in plan.paths) {
      final problem = _pathProblem(path);
      if (problem != null) {
        throw CommitPushException(
          stage: CommitPushStage.revalidate,
          reason: CommitPushFailure.invalidSelection,
          message: 'Unsafe selected path ($problem): $path',
        );
      }
      if (!seen.add(path)) {
        throw CommitPushException(
          stage: CommitPushStage.revalidate,
          reason: CommitPushFailure.invalidSelection,
          message: 'Duplicate selected path: $path',
        );
      }
      final type = await FileSystemEntity.type(
        p.join(root, path),
        followLinks: false,
      );
      if (type == FileSystemEntityType.directory) {
        throw CommitPushException(
          stage: CommitPushStage.revalidate,
          reason: CommitPushFailure.invalidSelection,
          message: 'Directories cannot be committed: $path',
        );
      }
      if (!changedSet.contains(path)) {
        throw CommitPushException(
          stage: CommitPushStage.revalidate,
          reason: CommitPushFailure.planChanged,
          message: 'The selected file is no longer changed: $path',
        );
      }
    }
    _guardScope(changed, plan, spec, CommitPushStage.revalidate);
  }

  /// Rejects, before any write, changes that appeared after the human
  /// confirmed and, with a strict contract, any changed path outside it.
  ///
  /// This is a known rejection: no file was staged or committed, so a caller
  /// may report a normal failure result and exit evidence.
  void _guardScope(
    List<String> changed,
    CommitPushPlan plan,
    DispatchTaskSpec? spec,
    CommitPushStage stage,
  ) {
    final selected = {for (final path in plan.paths) _scopeKey(path)};
    final baseline = plan.baselineChangedPaths;
    final newPaths = <String>[];
    if (baseline != null) {
      final known = {for (final path in baseline) _scopeKey(path)};
      for (final path in changed) {
        final key = _scopeKey(path);
        if (!selected.contains(key) && !known.contains(key)) {
          newPaths.add(path);
        }
      }
    }
    if (newPaths.isNotEmpty) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.scopeChanged,
        message:
            'Changes appeared after confirmation outside the selected files: '
            '${newPaths.join(', ')}',
      );
    }

    if (spec != null && spec.scopeMode == DispatchScopeMode.strict) {
      final outside = <String>{
        ...spec.checkScope(changed).outOfScope,
        ...spec.checkScope(plan.paths).outOfScope,
      };
      if (outside.isNotEmpty) {
        throw CommitPushException(
          stage: stage,
          reason: CommitPushFailure.scopeChanged,
          message:
              'Changed files violate the strict task contract: '
              '${outside.join(', ')}',
        );
      }
    }
  }

  Future<void> _verifyStaged(
    String root,
    CommitPushPlan plan,
    CommitPushStage stage,
  ) async {
    final unmerged = await _runGit(root, const <String>[
      'ls-files',
      '--unmerged',
      '-z',
    ], stage: stage);
    if (unmerged.stdout.isNotEmpty) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.planChanged,
        message: 'The index has unmerged entries.',
      );
    }
    final staged = await _runGit(root, const <String>[
      '--literal-pathspecs',
      'diff',
      '--no-ext-diff',
      '--cached',
      '--name-only',
      '-z',
      '--no-renames',
    ], stage: stage);
    final actual = _splitNul(staged.stdout)..sort();
    final expected = plan.paths.toList()..sort();
    if (!_sameStrings(actual, expected)) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.planChanged,
        message: 'The staged files do not match the confirmed selection.',
      );
    }
  }

  Future<void> _verifyCommit(
    String root,
    String commitSha,
    CommitPushPlan plan,
    CommitPushStage stage,
  ) async {
    final branch = await _currentBranch(root, stage);
    if (branch == null || branch != plan.branch) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.planChanged,
        message: 'The branch changed while committing.',
        commitSha: commitSha,
      );
    }
    await _verifyCommitParent(root, commitSha, plan.headSha, stage);
    await _verifyCommitPaths(root, commitSha, plan, stage);
  }

  Future<void> _verifyCommitPaths(
    String root,
    String commitSha,
    CommitPushPlan plan,
    CommitPushStage stage,
  ) async {
    final tree = await _runGit(root, <String>[
      'diff-tree',
      '--no-commit-id',
      '--no-ext-diff',
      '--name-only',
      '-r',
      '-z',
      '--no-renames',
      commitSha,
    ], stage: stage);
    final actual = _splitNul(tree.stdout)..sort();
    final expected = plan.paths.toList()..sort();
    if (!_sameStrings(actual, expected)) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.planChanged,
        message: 'The commit does not contain exactly the selected files.',
        commitSha: commitSha,
      );
    }
  }

  Future<void> _verifyCommitParent(
    String root,
    String commitSha,
    String expectedParent,
    CommitPushStage stage,
  ) async {
    final result = await _runGit(root, <String>[
      'rev-list',
      '--parents',
      '-n',
      '1',
      commitSha,
    ], stage: stage);
    final parts = result.stdout.trim().split(RegExp(r'\s+'));
    if (parts.length != 2 || !_sameSha(parts[1], expectedParent)) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.planChanged,
        message: 'The commit is not a child of the confirmed HEAD.',
        commitSha: commitSha,
      );
    }
  }

  Future<void> _push(
    String root,
    CommitPushPlan plan,
    String commitSha,
    String hooksPath,
  ) async {
    final branch = await _currentBranch(root, CommitPushStage.push);
    final head = await _tryHead(root, CommitPushStage.push);
    if (branch == null ||
        branch != plan.branch ||
        head == null ||
        !_sameSha(head, commitSha)) {
      throw CommitPushException(
        stage: CommitPushStage.push,
        reason: CommitPushFailure.planChanged,
        message: 'The branch or HEAD changed before the push.',
        commitSha: head ?? commitSha,
      );
    }
    final upstream = await _readUpstream(
      root,
      plan.branch,
      CommitPushStage.push,
    );
    _requireSameUpstream(
      upstream,
      plan,
      CommitPushStage.push,
      commitSha: commitSha,
    );

    final result = await _runGit(
      root,
      <String>[
        '-c',
        'core.hooksPath=$hooksPath',
        '-c',
        'remote.${plan.remoteName}.mirror=false',
        'push',
        '--no-verify',
        '--porcelain',
        '--no-follow-tags',
        '--recurse-submodules=no',
        '--',
        plan.remoteName,
        '$commitSha:${plan.remoteRef}',
      ],
      stage: CommitPushStage.push,
      allowFailure: true,
    );
    if (result.exitCode != 0) {
      throw CommitPushException(
        stage: CommitPushStage.push,
        reason: CommitPushFailure.pushFailed,
        message: 'git push failed; the local commit was kept.',
        commitSha: commitSha,
        exitCode: result.exitCode,
        stderr: _clean(result.stderr),
      );
    }
    await _verifyRemoteRef(root, plan, commitSha);
  }

  Future<void> _verifyRemoteRef(
    String root,
    CommitPushPlan plan,
    String commitSha,
  ) async {
    final result = await _runGit(
      root,
      <String>[
        'ls-remote',
        '--exit-code',
        '--refs',
        '--',
        plan.remoteUrl,
        plan.remoteRef,
      ],
      stage: CommitPushStage.push,
      allowFailure: true,
    );
    if (result.exitCode != 0) {
      throw CommitPushException(
        stage: CommitPushStage.push,
        reason: CommitPushFailure.pushVerificationFailed,
        message: 'The pushed ref could not be read back from the remote.',
        commitSha: commitSha,
        exitCode: result.exitCode,
        stderr: _clean(result.stderr),
      );
    }
    String? found;
    for (final line in _lines(result.stdout)) {
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length >= 2 && parts[1] == plan.remoteRef) {
        found = parts.first;
        break;
      }
    }
    if (found == null || !_sameSha(found, commitSha)) {
      throw CommitPushException(
        stage: CommitPushStage.push,
        reason: CommitPushFailure.pushVerificationFailed,
        message: 'The remote ref does not point at the pushed commit.',
        commitSha: commitSha,
      );
    }
  }

  Future<void> _requireCleanIndex(String root, CommitPushStage stage) async {
    final unmerged = await _runGit(root, const <String>[
      'ls-files',
      '--unmerged',
      '-z',
    ], stage: stage);
    if (unmerged.stdout.isNotEmpty) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.dirtyIndex,
        message: 'The index has unmerged entries.',
      );
    }
    final staged = await _runGit(root, const <String>[
      'diff',
      '--no-ext-diff',
      '--cached',
      '--name-only',
      '-z',
      '--no-renames',
    ], stage: stage);
    if (_splitNul(staged.stdout).isNotEmpty) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.dirtyIndex,
        message:
            'The index already has staged changes; commit or unstage them '
            'first.',
      );
    }
  }

  Future<List<String>> _changedPaths(String root, CommitPushStage stage) async {
    final tracked = await _runGit(root, const <String>[
      'diff',
      '--no-ext-diff',
      '--name-only',
      '-z',
      '--no-renames',
      'HEAD',
      '--',
    ], stage: stage);
    final untracked = await _runGit(root, const <String>[
      'ls-files',
      '--others',
      '--exclude-standard',
      '-z',
    ], stage: stage);
    final changed = <String>{
      ..._splitNul(tracked.stdout),
      ..._splitNul(untracked.stdout),
    }.toList()..sort();
    return changed;
  }

  Future<_Upstream> _readUpstream(
    String root,
    String branch,
    CommitPushStage stage,
  ) async {
    final remotes = await _configValues(root, 'branch.$branch.remote', stage);
    if (remotes.isEmpty) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.missingUpstream,
        message: 'Branch $branch has no upstream remote.',
      );
    }
    if (remotes.length != 1 ||
        remotes.single.isEmpty ||
        remotes.single == '.') {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.unsupportedUpstream,
        message: 'Branch $branch has an unsupported upstream remote.',
      );
    }
    final remoteName = remotes.single;

    final merges = await _configValues(root, 'branch.$branch.merge', stage);
    if (merges.length != 1) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.unsupportedUpstream,
        message: 'Branch $branch has no single upstream branch.',
      );
    }
    final remoteRef = merges.single;
    if (!remoteRef.startsWith('refs/heads/') ||
        remoteRef.length <= 'refs/heads/'.length) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.unsupportedUpstream,
        message: 'Only branch destinations are supported: $remoteRef',
      );
    }

    final urls = await _runGit(
      root,
      <String>['remote', 'get-url', '--push', '--all', '--', remoteName],
      stage: stage,
      allowFailure: true,
    );
    if (urls.exitCode != 0) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.missingUpstream,
        message: 'Could not read the upstream URL for $remoteName.',
        exitCode: urls.exitCode,
        stderr: _clean(urls.stderr),
      );
    }
    final pushUrls = _lines(urls.stdout);
    if (pushUrls.length != 1 || pushUrls.single.contains('\u0000')) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.unsupportedUpstream,
        message:
            'Only one push URL is supported for $remoteName; found '
            '${pushUrls.length}.',
      );
    }
    return _Upstream(
      remoteName: remoteName,
      remoteRef: remoteRef,
      remoteUrl: pushUrls.single,
    );
  }

  Future<List<String>> _configValues(
    String root,
    String key,
    CommitPushStage stage,
  ) async {
    final result = await _runGit(
      root,
      <String>['config', '--get-all', key],
      stage: stage,
      allowFailure: true,
    );
    if (result.exitCode == 1) return const <String>[];
    if (result.exitCode != 0) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.gitFailed,
        message: 'Could not read Git config $key.',
        exitCode: result.exitCode,
        stderr: _clean(result.stderr),
      );
    }
    return _lines(result.stdout);
  }

  Future<String?> _currentBranch(String root, CommitPushStage stage) async {
    final result = await _runGit(
      root,
      const <String>['symbolic-ref', '--quiet', '--short', 'HEAD'],
      stage: stage,
      allowFailure: true,
    );
    if (result.exitCode != 0) return null;
    final branch = result.stdout.trim();
    return branch.isEmpty ? null : branch;
  }

  Future<String?> _tryHead(String root, CommitPushStage stage) async {
    final result = await _runGit(
      root,
      const <String>['rev-parse', '--verify', 'HEAD^{commit}'],
      stage: stage,
      allowFailure: true,
    );
    if (result.exitCode != 0) return null;
    final sha = result.stdout.trim();
    return _shaPattern.hasMatch(sha) ? sha : null;
  }

  Future<_RunResult> _runGit(
    String root,
    List<String> args, {
    required CommitPushStage stage,
    bool allowFailure = false,
    int? maxBytes,
  }) async {
    final run = _managedWindows
        ? await _runManagedGit(root, args, stage: stage, maxBytes: maxBytes)
        : await _runDirectGit(root, args, stage: stage, maxBytes: maxBytes);
    if (!allowFailure && run.exitCode != 0) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.gitFailed,
        message: 'Git command failed: git ${args.join(' ')}',
        exitCode: run.exitCode,
        stderr: _clean(run.stderr),
      );
    }
    return run;
  }

  Future<_RunResult> _runDirectGit(
    String root,
    List<String> args, {
    required CommitPushStage stage,
    int? maxBytes,
  }) async {
    final ProcessResult result;
    try {
      result = await Process.run(
        _gitExecutable,
        args,
        workingDirectory: root,
        environment: _gitEnvironment(),
        includeParentEnvironment: false,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(_timeout);
    } on ProcessException catch (error) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.gitFailed,
        message: 'Could not run Git: ${error.message}',
      );
    } on TimeoutException {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.timedOut,
        message: 'Git did not finish within $_timeout.',
      );
    } on FormatException catch (error) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.gitFailed,
        message: 'Could not decode Git output: ${error.message}',
      );
    }

    final stdout = result.stdout as String? ?? '';
    final truncated = maxBytes != null && stdout.runes.length > maxBytes;
    return _RunResult(
      result.exitCode,
      truncated ? _truncateCharacters(stdout, maxBytes) : stdout,
      result.stderr as String? ?? '',
      truncated: truncated,
    );
  }

  /// Runs one Git command in an owned Job Object. Success means the root and
  /// every descendant were observed gone before the result is returned; a
  /// timeout or unproven exit is always an error, never a fabricated result.
  Future<_RunResult> _runManagedGit(
    String root,
    List<String> args, {
    required CommitPushStage stage,
    int? maxBytes,
  }) async {
    final WindowsJobProcess process;
    try {
      process = WindowsJobProcess.start(
        executable: _gitExecutable,
        arguments: args,
        workingDirectory: root,
        environment: _gitEnvironment(),
        captureStandardIo: true,
      );
    } on Object catch (error) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.gitFailed,
        message: 'Could not start managed Git: $error',
      );
    }

    final stdoutBytes = _BoundedCapture(maxBytes);
    final stderrBytes = _BoundedCapture(maxBytes);
    var drainFailed = false;
    final drained = () async {
      try {
        await Future.wait<void>([
          process.standardOutput.forEach(stdoutBytes.add),
          process.standardError.forEach(stderrBytes.add),
        ]);
      } on Object {
        drainFailed = true;
      }
    }();

    var timedOut = false;
    var unproven = false;
    _RunResult? run;
    try {
      try {
        // Git is never given input; EOF prevents a helper from waiting on it.
        await process.closeStandardInput();
      } on Object {
        // Closing stdin is best effort and does not affect exit evidence.
      }
      try {
        await process.waitForTreeExit(timeout: _timeout);
      } on TimeoutException {
        timedOut = true;
      } on Object {
        unproven = true;
      }
      if (timedOut) {
        try {
          await process.terminateTree(timeout: _terminateTimeout);
        } on Object {
          unproven = true;
        }
      } else if (!unproven) {
        try {
          // The tree is empty, so the pipe must break; never wait forever.
          await drained.timeout(_terminateTimeout);
        } on TimeoutException {
          unproven = true;
        }
        if (!unproven && drainFailed) {
          unproven = true;
        } else if (!unproven) {
          int? code;
          try {
            code = process.rootExitCode;
          } on Object {
            unproven = true;
          }
          if (!unproven && code != null) {
            try {
              run = _RunResult(
                code,
                utf8.decode(
                  stdoutBytes.bytes,
                  allowMalformed: stdoutBytes.truncated,
                ),
                utf8.decode(
                  stderrBytes.bytes,
                  allowMalformed: stderrBytes.truncated,
                ),
                truncated: stdoutBytes.truncated,
              );
            } on FormatException catch (error) {
              throw CommitPushException(
                stage: stage,
                reason: CommitPushFailure.gitFailed,
                message: 'Could not decode Git output: ${error.message}',
              );
            }
          }
        }
      }
    } finally {
      try {
        await process.dispose();
      } on Object {
        // Dispose retains handles when the tree is not confirmed empty; the
        // attempt must remain unproven rather than reported as exited.
        if (!timedOut) unproven = true;
      }
    }

    if (timedOut) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.timedOut,
        message: 'Git did not finish within $_timeout.',
      );
    }
    if (unproven || run == null) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.treeExitUnproven,
        message: 'Could not prove the managed Git process tree exited.',
      );
    }
    return run;
  }

  Map<String, String> _gitEnvironment() {
    final environment = <String, String>{};
    for (final entry in Platform.environment.entries) {
      final upper = entry.key.toUpperCase();
      if (_redirectingGitVariables.contains(upper)) continue;
      // Windows exposes per-drive hidden entries such as `=C:`; an explicit
      // environment block cannot carry a name containing `=`.
      if (entry.key.isEmpty || entry.key.contains('=')) continue;
      environment[entry.key] = entry.value;
    }
    _put(environment, 'GIT_TERMINAL_PROMPT', '0');
    _put(environment, 'GIT_LITERAL_PATHSPECS', '1');
    return environment;
  }

  void _put(Map<String, String> environment, String key, String value) {
    environment.removeWhere(
      (existing, _) => existing.toUpperCase() == key.toUpperCase(),
    );
    environment[key] = value;
  }

  void _requireSameUpstream(
    _Upstream current,
    CommitPushPlan plan,
    CommitPushStage stage, {
    String? commitSha,
  }) {
    if (current.remoteName != plan.remoteName ||
        current.remoteRef != plan.remoteRef ||
        current.remoteUrl != plan.remoteUrl) {
      throw CommitPushException(
        stage: stage,
        reason: CommitPushFailure.planChanged,
        message: 'The upstream remote, ref or URL changed after confirmation.',
        commitSha: commitSha,
      );
    }
  }
}

final class _Upstream {
  const _Upstream({
    required this.remoteName,
    required this.remoteRef,
    required this.remoteUrl,
  });

  final String remoteName;
  final String remoteRef;
  final String remoteUrl;
}

final class _RunResult {
  const _RunResult(
    this.exitCode,
    this.stdout,
    this.stderr, {
    this.truncated = false,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final bool truncated;
}

/// Collects at most [limit] bytes and keeps draining the pipe so the child is
/// never blocked on a full buffer.
final class _BoundedCapture {
  _BoundedCapture(this.limit);

  final int? limit;
  final List<int> _bytes = [];
  bool truncated = false;

  List<int> get bytes => _bytes;

  void add(List<int> chunk) {
    final limit = this.limit;
    if (limit == null) {
      _bytes.addAll(chunk);
      return;
    }
    final room = limit - _bytes.length;
    if (room <= 0) {
      truncated = true;
      return;
    }
    if (chunk.length > room) {
      _bytes.addAll(chunk.take(room));
      truncated = true;
    } else {
      _bytes.addAll(chunk);
    }
  }
}

String _truncateCharacters(String text, int count) {
  if (text.length <= count) return text;
  final runes = text.runes;
  if (runes.length <= count) return text;
  return String.fromCharCodes(runes.take(count));
}

String _canonicalPath(String path) {
  try {
    return Directory(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return p.canonicalize(path);
  }
}

String _configPath(String path) => path.replaceAll('\\', '/');

/// Case-insensitive, separator-normalized key for comparing changed paths.
String _scopeKey(String path) =>
    DispatchTaskSpec.normalizePath(path).toLowerCase();

String? _pathProblem(String path) {
  if (path.isEmpty) return 'the path is empty';
  if (path.contains('\u0000')) return 'the path contains NUL';
  if (p.isAbsolute(path)) return 'absolute paths are not allowed';
  if (path.startsWith('/') || path.startsWith('\\')) {
    return 'absolute paths are not allowed';
  }
  if (RegExp(r'^[A-Za-z]:').hasMatch(path)) {
    return 'drive-qualified paths are not allowed';
  }
  if (path.startsWith(':')) {
    return 'pathspec magic prefixes are not allowed';
  }
  if (path.endsWith('/') || path.endsWith('\\')) {
    return 'directory paths are not allowed';
  }
  for (final segment in path.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      return 'unsafe path segment';
    }
  }
  if (path == '.git' || path.startsWith('.git/')) {
    return 'Git metadata paths are not allowed';
  }
  return null;
}

List<String> _splitNul(String text) {
  if (text.isEmpty) return <String>[];
  final parts = text.split('\u0000');
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  return parts;
}

List<String> _lines(String text) {
  return text
      .split('\n')
      .map(
        (line) =>
            line.endsWith('\r') ? line.substring(0, line.length - 1) : line,
      )
      .where((line) => line.isNotEmpty)
      .toList(growable: false);
}

String? _clean(String text) {
  final trimmed = text.trim();
  return trimmed.isEmpty ? null : trimmed;
}

bool _sameSha(String a, String b) => a.toLowerCase() == b.toLowerCase();

bool _sameStrings(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
