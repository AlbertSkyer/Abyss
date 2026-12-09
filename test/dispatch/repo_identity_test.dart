import 'dart:io';

import 'package:baocode/dispatch/repo_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final skip = Platform.isWindows
      ? null
      : 'Repository identity tests are Windows-only';

  late String gitExecutable;
  late Directory scratch;
  late WindowsGitRepoIdentityResolver resolver;

  setUpAll(() {
    if (Platform.isWindows) gitExecutable = _findGitExecutable();
  });

  setUp(() {
    if (!Platform.isWindows) return;
    scratch = Directory.systemTemp.createTempSync('abyss-repo-identity-');
    resolver = WindowsGitRepoIdentityResolver(gitExecutablePath: gitExecutable);
  });

  tearDown(() {
    if (!Platform.isWindows) return;
    if (scratch.existsSync()) scratch.deleteSync(recursive: true);
  });

  group('WindowsGitRepoIdentityResolver', () {
    test('main and linked worktree share a key; other repos do not', () async {
      final main = p.join(scratch.path, 'main repo');
      final linked = p.join(scratch.path, 'linked worktree');
      final other = p.join(scratch.path, 'other repo');
      Directory(main).createSync();
      Directory(other).createSync();
      _git(gitExecutable, main, ['init', '--quiet']);
      _git(gitExecutable, main, [
        '-c',
        'user.name=Dispatch Test',
        '-c',
        'user.email=dispatch@example.invalid',
        'commit',
        '--quiet',
        '--allow-empty',
        '-m',
        'fixture',
      ]);
      _git(gitExecutable, main, [
        'worktree',
        'add',
        '--quiet',
        '--detach',
        linked,
      ]);
      _git(gitExecutable, other, ['init', '--quiet']);

      final mainKey = await resolver.resolve(main);
      expect(
        mainKey,
        matches(
          RegExp(
            '^${WindowsGitRepoIdentityResolver.keyVersion}:\\d+:\\d+:\\d+\$',
          ),
        ),
      );
      expect(
        await resolver.resolve(main),
        mainKey,
        reason: 'Re-resolving must not change the key',
      );
      expect(
        await resolver.resolve(linked),
        mainKey,
        reason: 'Linked worktrees share the Git common directory',
      );
      expect(
        await resolver.resolve(p.join(scratch.path, 'MAIN REPO')),
        mainKey,
        reason: 'A case-only alias opens the same directory object',
      );
      expect(await resolver.resolve(other), isNot(mainKey));

      final subdirectory = p.join(main, 'src', 'feature');
      Directory(subdirectory).createSync(recursive: true);
      expect(
        await resolver.resolve(subdirectory),
        mainKey,
        reason: 'A directory inside the working tree belongs to the repo',
      );
    }, skip: skip);

    test('rejects non-Git, missing and bare paths', () async {
      final plain = p.join(scratch.path, 'plain directory');
      Directory(plain).createSync();

      await _expectFailure(
        resolver.resolve(plain),
        RepoIdentityFailure.notGitRepository,
      );
      await _expectFailure(
        resolver.resolve(p.join(scratch.path, 'missing')),
        RepoIdentityFailure.invalidPath,
      );

      final bare = p.join(scratch.path, 'bare.git');
      _git(gitExecutable, scratch.path, ['init', '--bare', '--quiet', bare]);
      await _expectFailure(
        resolver.resolve(bare),
        RepoIdentityFailure.notGitRepository,
      );
    }, skip: skip);

    test(
      'rejects non-local and relative project paths before Git runs',
      () async {
        await _expectFailure(
          resolver.resolve(p.join('relative', 'repo')),
          RepoIdentityFailure.invalidPath,
        );
        await _expectFailure(
          resolver.resolve(r'\\server\share\repo'),
          RepoIdentityFailure.invalidPath,
        );
      },
      skip: skip,
    );

    test('rejects an initialized submodule', () async {
      final main = p.join(scratch.path, 'main');
      final source = p.join(scratch.path, 'submodule source');
      Directory(main).createSync();
      Directory(source).createSync();
      _git(gitExecutable, main, ['init', '--quiet']);
      _git(gitExecutable, source, ['init', '--quiet']);
      _git(gitExecutable, source, [
        '-c',
        'user.name=Dispatch Test',
        '-c',
        'user.email=dispatch@example.invalid',
        'commit',
        '--quiet',
        '--allow-empty',
        '-m',
        'fixture',
      ]);
      _git(gitExecutable, main, [
        '-c',
        'protocol.file.allow=always',
        'submodule',
        'add',
        '--quiet',
        source,
        'sub',
      ]);

      await _expectFailure(
        resolver.resolve(p.join(main, 'sub')),
        RepoIdentityFailure.submodule,
      );
    }, skip: skip);

    test(
      'rejects an independent repository nested in another working tree',
      () async {
        final outer = p.join(scratch.path, 'outer repo');
        final inner = p.join(outer, 'inner repo');
        Directory(outer).createSync();
        Directory(inner).createSync();
        _git(gitExecutable, outer, ['init', '--quiet']);
        _git(gitExecutable, inner, ['init', '--quiet']);

        await _expectFailure(
          resolver.resolve(inner),
          RepoIdentityFailure.nestedRepository,
        );
        // The outer repository is still a valid target.
        expect(await resolver.resolve(outer), isNotEmpty);
      },
      skip: skip,
    );

    test('uses only the injected trusted Git executable', () async {
      final repo = p.join(scratch.path, 'repo');
      Directory(repo).createSync();
      _git(gitExecutable, repo, ['init', '--quiet']);

      expect(
        () => WindowsGitRepoIdentityResolver(gitExecutablePath: 'git.exe'),
        throwsArgumentError,
        reason: 'PATH lookup is not allowed',
      );

      final missingGit = WindowsGitRepoIdentityResolver(
        gitExecutablePath: p.join(scratch.path, 'no-such-git.exe'),
      );
      await _expectFailure(
        missingGit.resolve(repo),
        RepoIdentityFailure.gitUnavailable,
      );
    }, skip: skip);
  });
}

Future<void> _expectFailure(
  Future<String> future,
  RepoIdentityFailure expected,
) {
  return expectLater(
    future,
    throwsA(
      isA<RepoIdentityException>().having(
        (error) => error.reason,
        'reason',
        expected,
      ),
    ),
  );
}

String _findGitExecutable() {
  final result = Process.runSync('where.exe', const [
    'git',
  ], includeParentEnvironment: true);
  if (result.exitCode == 0) {
    for (final line in (result.stdout as String).split(RegExp(r'\r?\n'))) {
      final candidate = line.trim();
      if (candidate.isNotEmpty && File(candidate).existsSync()) {
        return candidate;
      }
    }
  }
  final fallback = p.join(
    Platform.environment['ProgramFiles'] ?? r'C:\Program Files',
    'Git',
    'cmd',
    'git.exe',
  );
  if (File(fallback).existsSync()) return fallback;
  throw StateError('git.exe was not found; cannot run repo identity tests');
}

String _git(String executable, String cwd, List<String> arguments) {
  final result = Process.runSync(
    executable,
    ['-C', cwd, ...arguments],
    includeParentEnvironment: false,
    environment: {
      for (final entry in Platform.environment.entries)
        if (!entry.key.toUpperCase().startsWith('GIT_')) entry.key: entry.value,
      'GIT_CONFIG_NOSYSTEM': '1',
      'GIT_CONFIG_GLOBAL': 'NUL',
      'GIT_TERMINAL_PROMPT': '0',
    },
  );
  if (result.exitCode != 0) {
    throw StateError(
      'git ${arguments.join(' ')} failed (${result.exitCode}): '
      '${result.stderr}',
    );
  }
  return (result.stdout as String).replaceFirst(RegExp(r'[\r\n]+$'), '');
}
