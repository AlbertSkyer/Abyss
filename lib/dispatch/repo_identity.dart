/// Repository resource identity for the Dispatch queue.
///
/// The queue serializes managed tasks per repository. The identity returned by
/// [RepoIdentityResolver] is an opaque, versioned string meant only for equality
/// comparison: the scheduler resolves it when a task is enqueued, re-resolves it
/// before an attempt starts, and compares the two strings itself. This library
/// does not cache, compare, or persist keys.
///
/// The first supported target is a local NTFS Git working tree on Windows. The
/// repository is located through a trusted Git executable, and its identity is
/// taken from the Win32 volume serial number and file ID of the repository's
/// absolute Git common directory. Case aliases, linked worktrees, directory
/// symlinks, junctions and `subst` drives that open the same directory object
/// therefore resolve to the same key. Nothing here is a sandbox or a
/// cross-machine guarantee.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

/// Resolves the resource identity of a project directory.
abstract interface class RepoIdentityResolver {
  /// Returns a stable, versioned identity key for [projectPath].
  ///
  /// Callers must re-resolve before acting on the key and compare the two
  /// values themselves. Throws [RepoIdentityException] when the target is
  /// missing, is not a supported Git working tree, or cannot be identified
  /// without falling back to a path-based key.
  Future<String> resolve(String projectPath);
}

/// Why a repository identity could not be resolved.
///
/// Callers should fail closed on every value: no identity means no execution.
enum RepoIdentityFailure {
  /// The resolver is only implemented for Windows.
  unsupportedPlatform,

  /// The input is relative, a UNC/device path, or the resolved path is not an
  /// absolute local drive path.
  invalidPath,

  /// The path or directory handle could not be read (missing permission,
  /// sharing violation, missing file ID, and similar failures).
  inaccessible,

  /// Windows refused the directory open because of a sharing conflict.
  sharingViolation,

  /// The directory is not inside a Git working tree (including bare repos).
  notGitRepository,

  /// The selected repository is a submodule of another working tree.
  submodule,

  /// The selected repository is an independent repository nested inside the
  /// working tree of another repository.
  nestedRepository,

  /// The volume is not an admitted local fixed volume (for example a network,
  /// removable or unknown volume).
  unsupportedVolume,

  /// The volume is not NTFS.
  unsupportedFileSystem,

  /// The trusted Git executable could not be started.
  gitUnavailable,

  /// Git ran but failed, timed out, or returned an unexpected result.
  gitFailed,
}

/// A repository identity could not be resolved.
class RepoIdentityException implements Exception {
  RepoIdentityException(this.reason, this.message);

  final RepoIdentityFailure reason;
  final String message;

  @override
  String toString() => 'RepoIdentityException(${reason.name}): $message';
}

/// Resolves repository identity on Windows through a trusted Git executable and
/// Win32 directory handles.
///
/// [gitExecutablePath] must be an absolute path to a Git executable the host
/// trusts. Git is never resolved through `PATH` or a shell. All inherited
/// `GIT_*` environment variables are removed so that repository redirection
/// settings cannot change the result.
///
/// Only local, fixed NTFS volumes are admitted. The absolute Git common
/// directory (shared by a repository and all of its linked worktrees) is opened
/// with `CreateFileW`, following reparse points, and its volume serial number
/// plus 64-bit file ID form the key. The key format is
/// `v1:<volume serial>:<file ID high>:<file ID low>`. Reformatting or
/// replacing the volume changes the key; the scheduler compares keys for
/// equality and must not parse them.
class WindowsGitRepoIdentityResolver implements RepoIdentityResolver {
  WindowsGitRepoIdentityResolver({
    required this.gitExecutablePath,
    this.timeout = const Duration(seconds: 20),
  }) {
    if (!p.isAbsolute(gitExecutablePath)) {
      throw ArgumentError.value(
        gitExecutablePath,
        'gitExecutablePath',
        'Must be an absolute path so Git is never resolved through PATH',
      );
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(
        timeout,
        'timeout',
        'Must be greater than zero',
      );
    }
  }

  /// The prefix of every key produced by this resolver format version.
  ///
  /// A key version change means old and new keys must be treated as different
  /// identities; callers re-resolve rather than migrate in place.
  static const String keyVersion = 'v1';

  /// Absolute path to the trusted Git executable.
  final String gitExecutablePath;

  /// Maximum time a single Git invocation may take.
  final Duration timeout;

  @override
  Future<String> resolve(String projectPath) async {
    if (!Platform.isWindows) {
      throw RepoIdentityException(
        RepoIdentityFailure.unsupportedPlatform,
        'Repository identity is only implemented on Windows',
      );
    }
    if (projectPath.isEmpty) {
      throw RepoIdentityException(
        RepoIdentityFailure.invalidPath,
        'The project path is empty',
      );
    }
    if (!p.isAbsolute(projectPath) || _isUncOrDevicePath(projectPath)) {
      throw RepoIdentityException(
        RepoIdentityFailure.invalidPath,
        'The project path must be an absolute local drive path: '
        '"$projectPath"',
      );
    }

    final normalizedProject = p.normalize(projectPath);
    if (!RegExp(r'^[A-Za-z]:\\').hasMatch(normalizedProject)) {
      throw RepoIdentityException(
        RepoIdentityFailure.invalidPath,
        'The project path must be on a local drive: "$projectPath"',
      );
    }
    if (!await _directoryExists(normalizedProject)) {
      throw RepoIdentityException(
        RepoIdentityFailure.invalidPath,
        'The project path does not exist or is not readable: '
        '"$normalizedProject"',
      );
    }

    final insideWorkTree = (await _runGit(normalizedProject, const [
      'rev-parse',
      '--is-inside-work-tree',
    ], RepoIdentityFailure.notGitRepository)).trim();
    if (insideWorkTree != 'true') {
      throw RepoIdentityException(
        RepoIdentityFailure.notGitRepository,
        'The project path is not a Git working tree: "$normalizedProject"',
      );
    }

    // A submodule reports its superproject. An independent nested repository
    // does not, so the parent-directory check below covers that case.
    final superproject = (await _runGit(normalizedProject, const [
      'rev-parse',
      '--show-superproject-working-tree',
    ], RepoIdentityFailure.gitFailed)).trim();
    if (superproject.isNotEmpty) {
      throw RepoIdentityException(
        RepoIdentityFailure.submodule,
        'The selected repository is a submodule of another working tree: '
        '"$normalizedProject"',
      );
    }

    final topLevel = _requireLocalDrivePath(
      await _runGit(normalizedProject, const [
        'rev-parse',
        '--show-toplevel',
      ], RepoIdentityFailure.gitFailed),
      'Git top-level directory',
    );
    _rejectNestedRepository(topLevel);

    final commonDir = _requireLocalDrivePath(
      await _runGit(normalizedProject, const [
        'rev-parse',
        '--path-format=absolute',
        '--git-common-dir',
      ], RepoIdentityFailure.gitFailed),
      'Git common directory',
    );

    final identity = _directoryIdentity(commonDir);
    return '$keyVersion:${identity.volumeSerial}:'
        '${identity.fileIndexHigh}:${identity.fileIndexLow}';
  }

  Future<bool> _directoryExists(String path) async {
    try {
      return await Directory(path).exists();
    } on FileSystemException {
      return false;
    }
  }

  /// Runs the trusted Git executable without a shell and without inherited
  /// `GIT_*` redirection settings.
  Future<String> _runGit(
    String workingDirectory,
    List<String> arguments,
    RepoIdentityFailure failure,
  ) async {
    final Process process;
    try {
      process = await Process.start(
        gitExecutablePath,
        ['-C', workingDirectory, ...arguments],
        runInShell: false,
        includeParentEnvironment: false,
        environment: _gitEnvironment(),
      );
    } on ProcessException catch (error) {
      throw RepoIdentityException(
        RepoIdentityFailure.gitUnavailable,
        'Could not start the trusted Git executable "$gitExecutablePath": '
        '${error.message}',
      );
    }

    final stdoutFuture = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final stderrFuture = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();

    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      process.kill();
      await process.exitCode.timeout(
        const Duration(seconds: 3),
        onTimeout: () => -1,
      );
      stdoutFuture.ignore();
      stderrFuture.ignore();
      throw RepoIdentityException(
        RepoIdentityFailure.gitFailed,
        'Git did not finish within $timeout while resolving '
        '"$workingDirectory"',
      );
    }

    final stdoutText = await stdoutFuture;
    final stderrText = await stderrFuture;
    if (exitCode != 0) {
      throw RepoIdentityException(
        failure,
        'git ${arguments.join(' ')} failed in "$workingDirectory" '
        '(exit $exitCode): ${_brief(stderrText)}',
      );
    }
    return stdoutText;
  }

  Map<String, String> _gitEnvironment() {
    final environment = <String, String>{};
    for (final entry in Platform.environment.entries) {
      if (entry.key.toUpperCase().startsWith('GIT_')) continue;
      environment[entry.key] = entry.value;
    }
    environment
      ..['GIT_CONFIG_NOSYSTEM'] = '1'
      ..['GIT_CONFIG_GLOBAL'] = 'NUL'
      ..['GIT_TERMINAL_PROMPT'] = '0'
      ..['GIT_OPTIONAL_LOCKS'] = '0'
      ..['GIT_PAGER'] = 'cat';
    return environment;
  }

  String _requireLocalDrivePath(String gitOutput, String label) {
    final path = gitOutput.replaceFirst(RegExp(r'[\r\n]+$'), '');
    if (path.isEmpty || !p.isAbsolute(path) || _isUncOrDevicePath(path)) {
      throw RepoIdentityException(
        RepoIdentityFailure.invalidPath,
        '$label is not an absolute local drive path: "$path"',
      );
    }
    final normalized = p.normalize(path);
    if (!RegExp(r'^[A-Za-z]:\\').hasMatch(normalized)) {
      throw RepoIdentityException(
        RepoIdentityFailure.invalidPath,
        '$label is not on a local drive: "$path"',
      );
    }
    return normalized;
  }

  /// Rejects a repository whose working tree sits inside another repository's
  /// working tree, even when it is an independent repository rather than a
  /// registered submodule.
  void _rejectNestedRepository(String topLevel) {
    var current = p.dirname(topLevel);
    while (true) {
      final marker = p.join(current, '.git');
      final type = FileSystemEntity.typeSync(marker, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        throw RepoIdentityException(
          RepoIdentityFailure.nestedRepository,
          'The selected repository is nested inside another Git working '
          'tree: "$current"',
        );
      }
      final parent = p.dirname(current);
      if (parent == current) return;
      current = parent;
    }
  }

  _DirectoryIdentity _directoryIdentity(String path) => using((arena) {
    final opened = CreateFile(
      PCWSTR(_nativePath(path).toNativeUtf16(allocator: arena)),
      FILE_READ_ATTRIBUTES,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      null,
      OPEN_EXISTING,
      FILE_FLAG_BACKUP_SEMANTICS,
      null,
    );
    if (!opened.value.isValid) {
      throw RepoIdentityException(
        opened.error == ERROR_SHARING_VIOLATION
            ? RepoIdentityFailure.sharingViolation
            : RepoIdentityFailure.inaccessible,
        'Could not open the Git common directory "$path" '
        '(Win32 error ${opened.error})',
      );
    }
    try {
      final info = arena<BY_HANDLE_FILE_INFORMATION>();
      final infoResult = GetFileInformationByHandle(opened.value, info);
      if (!infoResult.value) {
        throw RepoIdentityException(
          RepoIdentityFailure.inaccessible,
          'Could not read the Git common directory identity of "$path" '
          '(Win32 error ${infoResult.error})',
        );
      }
      final data = info.ref;
      if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        throw RepoIdentityException(
          RepoIdentityFailure.inaccessible,
          'The Git common directory is not a directory: "$path"',
        );
      }
      if (data.nFileIndexHigh == 0 && data.nFileIndexLow == 0) {
        throw RepoIdentityException(
          RepoIdentityFailure.inaccessible,
          'The Git common directory has no usable file ID: "$path"',
        );
      }
      _requireLocalNtfs(opened.value, path, arena);
      return _DirectoryIdentity(
        data.dwVolumeSerialNumber,
        data.nFileIndexHigh,
        data.nFileIndexLow,
      );
    } finally {
      CloseHandle(opened.value);
    }
  });

  /// Confirms through the directory handle that the volume is a local fixed
  /// NTFS volume, not a network or otherwise unadmitted target.
  void _requireLocalNtfs(HANDLE handle, String path, Arena arena) {
    final fileSystemName = arena<Uint16>(64);
    final volumeSerial = arena<Uint32>();
    final maximumComponentLength = arena<Uint32>();
    final fileSystemFlags = arena<Uint32>();
    final volumeResult = GetVolumeInformationByHandle(
      handle,
      null,
      0,
      volumeSerial,
      maximumComponentLength,
      fileSystemFlags,
      PWSTR(fileSystemName.cast<Utf16>()),
      64,
    );
    if (!volumeResult.value) {
      throw RepoIdentityException(
        RepoIdentityFailure.inaccessible,
        'Could not read volume information for "$path" '
        '(Win32 error ${volumeResult.error})',
      );
    }
    final fileSystem = fileSystemName.cast<Utf16>().toDartString();
    if (fileSystem.toUpperCase() != 'NTFS') {
      throw RepoIdentityException(
        RepoIdentityFailure.unsupportedFileSystem,
        'Only local NTFS volumes are supported; "$path" is on '
        '"$fileSystem"',
      );
    }

    // A mapped network drive follows to a UNC path when the handle is
    // canonicalized, even though its drive letter looks local.
    final finalPath = arena<Uint16>(32768).cast<Utf16>();
    final finalPathResult = GetFinalPathNameByHandle(
      handle,
      PWSTR(finalPath),
      32768,
      VOLUME_NAME_DOS,
    );
    if (finalPathResult.value <= 0) {
      throw RepoIdentityException(
        RepoIdentityFailure.inaccessible,
        'Could not canonicalize "$path" through its handle '
        '(Win32 error ${finalPathResult.error})',
      );
    }
    final canonical = finalPath.toDartString().toLowerCase();
    if (canonical.startsWith(r'\\?\unc\') ||
        (canonical.startsWith(r'\\') && !canonical.startsWith(r'\\?\'))) {
      throw RepoIdentityException(
        RepoIdentityFailure.unsupportedVolume,
        'Network paths are not supported: "$path" resolves to '
        '"${finalPath.toDartString()}"',
      );
    }

    final root = p.rootPrefix(path);
    if (RegExp(r'^[A-Za-z]:[\\/]$').hasMatch(root)) {
      final driveType = GetDriveType(
        PCWSTR(root.replaceAll('/', r'\').toNativeUtf16(allocator: arena)),
      );
      if (driveType != DRIVE_FIXED) {
        throw RepoIdentityException(
          RepoIdentityFailure.unsupportedVolume,
          'Only fixed local volumes are supported (drive type $driveType): '
          '"$path"',
        );
      }
    }
  }

  static bool _isUncOrDevicePath(String path) =>
      path.replaceAll('/', r'\').startsWith(r'\\');

  /// Supplies a long-path-capable form to `CreateFileW`. Short paths stay in
  /// their normal form so error messages remain familiar.
  static String _nativePath(String path) {
    final native = p.normalize(path).replaceAll('/', r'\');
    if (native.startsWith(r'\\')) return native;
    return native.length >= 240 ? '\\\\?\\$native' : native;
  }

  static String _brief(String text) {
    final singleLine = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (singleLine.length <= 300) return singleLine;
    return '${singleLine.substring(0, 300)}...';
  }
}

class _DirectoryIdentity {
  const _DirectoryIdentity(
    this.volumeSerial,
    this.fileIndexHigh,
    this.fileIndexLow,
  );

  final int volumeSerial;
  final int fileIndexHigh;
  final int fileIndexLow;
}
