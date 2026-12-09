import 'dart:ffi';
import 'dart:io';

// Spike only: use the existing locked versions without changing app dependencies.
// ignore: depend_on_referenced_packages
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:win32/win32.dart';

void main() {
  late Directory scratch;

  setUp(() => scratch = Directory.systemTemp.createTempSync('dispatch-id-'));
  tearDown(() => scratch.deleteSync(recursive: true));

  test('main and linked worktree share an ID; independent repo does not', () {
    final main = p.join(scratch.path, 'main repo');
    final linked = p.join(scratch.path, 'linked worktree');
    final other = p.join(scratch.path, 'other repo');
    Directory(main).createSync();
    Directory(other).createSync();
    _git(main, ['init', '--quiet']);
    _git(main, [
      '-c',
      'user.name=Dispatch Spike',
      '-c',
      'user.email=spike@example.invalid',
      'commit',
      '--quiet',
      '--allow-empty',
      '-m',
      'fixture',
    ]);
    _git(main, ['worktree', 'add', '--quiet', '--detach', linked]);
    _git(other, ['init', '--quiet']);

    final mainKey = _resolve(main);
    final linkedKey = _resolve(linked);
    final otherKey = _resolve(other);
    expect(linkedKey, mainKey);
    expect(otherKey, isNot(mainKey));
    expect(_resolve(p.join(scratch.path, 'MAIN REPO')), mainKey);
    // ignore: avoid_print
    print(
      'Win32 IDs (volume, high, low): main=$mainKey linked=$linkedKey '
      'other=$otherKey; case alias matches',
    );
  }, skip: !Platform.isWindows);

  test('rejects non-Git, missing and submodule paths', () {
    final main = p.join(scratch.path, 'main');
    final other = p.join(scratch.path, 'submodule source');
    Directory(main).createSync();
    Directory(other).createSync();
    _git(main, ['init', '--quiet']);
    _git(other, ['init', '--quiet']);
    _git(other, [
      '-c',
      'user.name=Dispatch Spike',
      '-c',
      'user.email=spike@example.invalid',
      'commit',
      '--quiet',
      '--allow-empty',
      '-m',
      'fixture',
    ]);
    _git(main, [
      '-c',
      'protocol.file.allow=always',
      'submodule',
      'add',
      '--quiet',
      other,
      'sub',
    ]);

    expect(() => _resolve(scratch.path), throwsStateError);
    expect(() => _resolve(p.join(scratch.path, 'missing')), throwsStateError);
    expect(() => _resolve(p.join(main, 'sub')), throwsStateError);
  }, skip: !Platform.isWindows);
}

String _git(String cwd, List<String> args) {
  final result = Process.runSync(
    'git',
    ['-C', cwd, ...args],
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
    throw StateError('git ${args.first}: ${result.exitCode}: ${result.stderr}');
  }
  return (result.stdout as String).replaceFirst(RegExp(r'[\r\n]+$'), '');
}

(int, int, int) _resolve(String worktree) {
  if (_git(worktree, ['rev-parse', '--is-inside-work-tree']) != 'true' ||
      _git(worktree, [
        'rev-parse',
        '--show-superproject-working-tree',
      ]).isNotEmpty) {
    throw StateError('Not a supported Git working tree');
  }
  final commonDir = _git(worktree, [
    'rev-parse',
    '--path-format=absolute',
    '--git-common-dir',
  ]);
  if (!RegExp(r'^[A-Za-z]:[/\\]').hasMatch(commonDir)) {
    throw StateError('Expected an absolute drive path: $commonDir');
  }
  return _directoryId(commonDir);
}

(int, int, int) _directoryId(String path) => using((arena) {
  // Follow the final reparse point; identify the target rather than its alias.
  final opened = CreateFile(
    PCWSTR(path.toNativeUtf16(allocator: arena)),
    FILE_READ_ATTRIBUTES,
    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
    null,
    OPEN_EXISTING,
    FILE_FLAG_BACKUP_SEMANTICS,
    null,
  );
  if (opened.value == INVALID_HANDLE_VALUE) {
    throw StateError('CreateFileW failed: ${opened.error}');
  }
  try {
    final info = arena<BY_HANDLE_FILE_INFORMATION>();
    final result = GetFileInformationByHandle(opened.value, info);
    if (!result.value) {
      throw StateError('GetFileInformationByHandle failed: ${result.error}');
    }
    final data = info.ref;
    if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
        (data.nFileIndexHigh == 0 && data.nFileIndexLow == 0)) {
      throw StateError('Expected a directory with a usable file ID');
    }
    return (data.dwVolumeSerialNumber, data.nFileIndexHigh, data.nFileIndexLow);
  } finally {
    CloseHandle(opened.value);
  }
});
