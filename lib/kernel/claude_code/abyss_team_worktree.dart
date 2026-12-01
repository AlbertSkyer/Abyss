import 'dart:io';

import 'package:path/path.dart' as p;

/// A git worktree prepared for one persistent Abyss team member.
///
/// [path] is the worktree root, [cwd] is the directory the worker runs in
/// (the project's relative location inside the worktree), and [branch] is
/// the member's own branch.
typedef AbyssTeamWorktree = ({String path, String branch, String cwd});

/// Name of the folder (under Abyss's data directory) that holds the isolated
/// homes of team workers. Worktrees are only ever cleaned up inside it.
const abyssTeamWorkersDirName = 'team-workers';

/// Name of a member's worktree folder inside its worker home.
const abyssTeamWorktreeDirName = 'worktree';

Future<ProcessResult> _git(List<String> args, {String? workingDirectory}) =>
    Process.run(
      'git',
      args,
      workingDirectory: workingDirectory,
      runInShell: false,
    );

String _safeDirName(String id) =>
    id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');

/// The branch used by a member's worktree: `abyss-team/<short-member-id>`.
String abyssTeamWorktreeBranch(String memberId) {
  final safe = memberId.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
  final short = safe.isEmpty
      ? 'member'
      : safe.substring(0, safe.length < 8 ? safe.length : 8).toLowerCase();
  return 'abyss-team/$short';
}

/// The worktree root of [memberId] inside [workersRoot].
String abyssTeamWorktreePath(String workersRoot, String memberId) =>
    p.join(workersRoot, _safeDirName(memberId), abyssTeamWorktreeDirName);

String _clean(String path) => p.normalize(p.absolute(path.trim()));

/// Creates, or reuses, the git worktree of [memberId] for [project].
///
/// Throws a [StateError] with a clear message when [project] is not inside a
/// git repository or the worktree cannot be created. Never touches the main
/// project working tree.
Future<AbyssTeamWorktree> prepareAbyssTeamWorktree({
  required String workersRoot,
  required String project,
  required String memberId,
}) async {
  const git = _git;
  final top = await git(['rev-parse', '--show-toplevel'],
      workingDirectory: project);
  if (top.exitCode != 0 || '${top.stdout}'.trim().isEmpty) {
    throw StateError(
      'Worktree isolation requires a git repository, but $project is not '
      'inside one. Dispatch with workspace "inherit" instead.',
    );
  }
  final toplevel = _clean('${top.stdout}');
  final relative = p.isWithin(toplevel, _clean(project))
      ? p.relative(_clean(project), from: toplevel)
      : '.';
  final path = _clean(abyssTeamWorktreePath(workersRoot, memberId));
  final branch = abyssTeamWorktreeBranch(memberId);
  AbyssTeamWorktree result() => (
    path: path,
    branch: branch,
    cwd: relative == '.' ? path : p.join(path, relative),
  );

  if (p.equals(path, toplevel) || p.isWithin(path, toplevel)) {
    throw StateError('The worker worktree must not contain the project.');
  }

  if (await Directory(path).exists()) {
    final existing = await git(['rev-parse', '--show-toplevel'],
        workingDirectory: path);
    if (existing.exitCode == 0 &&
        p.equals(_clean('${existing.stdout}'), path) &&
        await File(p.join(path, '.git')).exists()) {
      return result();
    }
    // A stale registration may remain after a manual deletion.
    await git(['worktree', 'prune'], workingDirectory: toplevel);
    final dir = Directory(path);
    if (await dir.exists()) {
      if (await dir.list().isEmpty) {
        await dir.delete();
      } else {
        throw StateError(
          'The worker worktree folder $path exists but is not a git worktree.',
        );
      }
    }
  } else {
    await git(['worktree', 'prune'], workingDirectory: toplevel);
  }

  await Directory(p.dirname(path)).create(recursive: true);
  final hasBranch = await git([
    'rev-parse',
    '--verify',
    '--quiet',
    'refs/heads/$branch',
  ], workingDirectory: toplevel);
  final added = await git(
    hasBranch.exitCode == 0
        ? ['worktree', 'add', path, branch]
        : ['worktree', 'add', '-b', branch, path],
    workingDirectory: toplevel,
  );
  if (added.exitCode != 0) {
    final detail = '${added.stderr}'.trim();
    throw StateError(
      'Could not create the worker worktree on $branch'
      '${detail.isEmpty ? '' : ': $detail'}',
    );
  }
  return result();
}

/// Best-effort removal of a member's worktree. Only a linked worktree whose
/// folder is named [abyssTeamWorktreeDirName] under a [abyssTeamWorkersDirName]
/// folder is removed; a main working tree is never touched. The member's
/// branch is kept so its commits are not lost.
Future<bool> removeAbyssTeamWorktree(String worktreePath) async {
  const git = _git;
  try {
    final path = _clean(worktreePath);
    final parts = p.split(path);
    if (p.basename(path) != abyssTeamWorktreeDirName ||
        parts.length < 4 ||
        parts[parts.length - 3] != abyssTeamWorkersDirName) {
      return false;
    }
    // A linked worktree has a `.git` file; a main working tree has a folder.
    if (!await File(p.join(path, '.git')).exists()) return false;
    final common = await git(['rev-parse', '--git-common-dir'],
        workingDirectory: path);
    if (common.exitCode != 0) return false;
    var commonDir = '${common.stdout}'.trim();
    if (!p.isAbsolute(commonDir)) commonDir = p.join(path, commonDir);
    commonDir = _clean(commonDir);
    final main = p.basename(commonDir) == '.git'
        ? p.dirname(commonDir)
        : commonDir;
    if (p.equals(main, path) || p.isWithin(path, main)) return false;
    final removed = await git(['worktree', 'remove', '--force', path],
        workingDirectory: main);
    await git(['worktree', 'prune'], workingDirectory: main);
    return removed.exitCode == 0;
  } on Object {
    return false;
  }
}
