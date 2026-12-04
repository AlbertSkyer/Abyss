import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:bao_remote/acp.dart' as acp;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../platform/app_edition.dart';
import '../../platform/data_dir.dart';
import 'abyss_agy_runtime.dart';
import 'agy_runtime.dart' as app;

/// What this app tells the official pinned `agy` of itself while signing in or
/// out. It is deliberately not BaoCode's identity.
const abyssAgyPreviewHello = <String, Object?>{
  'protocolVersion': 1,
  'clientCapabilities': {
    'fs': {'readTextFile': false, 'writeTextFile': false},
    'terminal': false,
    'elicitation': {'form': <String, Object?>{}},
  },
  'clientInfo': {'name': 'abyss', 'title': 'Abyss', 'version': '1'},
};

/// Runs one bounded, isolated support command (`models`) for the preview.
typedef AbyssAgyPreviewCommandRunner = Future<ProcessResult> Function(
  AbyssAgyPreviewLaunchSpec spec,
  List<String> arguments,
  Duration timeout,
);

/// Downloads one build into [file]; production is [acp.AgyRelease.download],
/// which verifies the SHA-512 before returning. Injected under test only.
typedef AbyssAgyPreviewDownloader = Future<void> Function(
  acp.AgyBuild build,
  File file, {
  void Function(int received, int total)? onProgress,
});

/// The exact process specification of one independent preview `agy`.
///
/// It is data only. There is no hook, no MCP plugin, no team identity, no warm
/// process and no fallback to a system `agy`.
class AbyssAgyPreviewLaunchSpec {
  const AbyssAgyPreviewLaunchSpec({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
    required this.environment,
    required this.includeParentEnvironment,
    required this.geminiDirectory,
    required this.homeDirectory,
    required this.tempDirectory,
    required this.workspaceDirectory,
    required this.build,
  });

  final String executable;
  final List<String> arguments;
  final String workingDirectory;
  final Map<String, String> environment;
  final bool includeParentEnvironment;
  final String geminiDirectory;
  final String homeDirectory;
  final String tempDirectory;
  final String workspaceDirectory;
  final acp.AgyBuild build;

  Map<String, Object?> toJson() => {
    'executable': executable,
    'arguments': arguments,
    'workingDirectory': workingDirectory,
    'environment': environment,
    'includeParentEnvironment': includeParentEnvironment,
    'geminiDirectory': geminiDirectory,
    'homeDirectory': homeDirectory,
    'tempDirectory': tempDirectory,
    'workspaceDirectory': workspaceDirectory,
    'version': build.version,
    'sha512': build.sha512,
  };
}

/// Starts one prepared preview process. Injected under test only.
abstract interface class AbyssAgyPreviewProcessLauncher {
  Future<acp.AcpTransport> start(AbyssAgyPreviewLaunchSpec spec);
}

/// The production launcher: the verified pinned binary, the clean workspace
/// and the minimal environment. It has no registry, spare or updater.
class AbyssAgyPreviewAcpProcessLauncher
    implements AbyssAgyPreviewProcessLauncher {
  const AbyssAgyPreviewAcpProcessLauncher();

  @override
  Future<acp.AcpTransport> start(AbyssAgyPreviewLaunchSpec spec) async {
    try {
      final process = await Process.start(
        spec.executable,
        spec.arguments,
        workingDirectory: spec.workingDirectory,
        environment: spec.environment,
        includeParentEnvironment: spec.includeParentEnvironment,
        runInShell: false,
      );
      return acp.AcpProcessTransport(process);
    } on ProcessException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.launcherFailed,
        'The preview Antigravity could not start',
        detail: error.message,
      );
    }
  }
}

/// A verified preview launch specification. [start] may be called once.
class AbyssAgyPreviewPrepared {
  AbyssAgyPreviewPrepared._(this.spec);

  final AbyssAgyPreviewLaunchSpec spec;

  bool _started = false;

  Future<acp.AcpTransport> start({AbyssAgyPreviewProcessLauncher? launcher}) {
    if (_started) {
      throw StateError('This preview Antigravity process was already started');
    }
    _started = true;
    return (launcher ?? const AbyssAgyPreviewAcpProcessLauncher()).start(spec);
  }
}

/// The independent, Abyss-only preview profile: the pinned official Windows
/// x64 build, its own home, a dedicated empty workspace and no team files.
///
/// This profile never writes a hook, an MCP plugin, a team identity, a model
/// pool or a user configuration. Account state, once the user explicitly signs
/// in, stays inside [home]; separate data is not an operating-system sandbox.
class AbyssAgyPreviewProfile {
  AbyssAgyPreviewProfile({
    required String root,
    String? projectRoot,
    Map<String, String>? parentEnvironment,
    String? userHomeDirectory,
    acp.AgyBuild? pinnedBuild,
    this.allowUnofficialBuild = false,
    this.allowOfficialUpdates = false,
    bool? isAbyss,
    bool? isWindows,
  }) : root = p.normalize(p.absolute(root)),
       projectRoot = projectRoot == null
           ? null
           : p.normalize(p.absolute(projectRoot)),
       parentEnvironment = Map.unmodifiable(
         parentEnvironment ?? Platform.environment,
       ),
       userHomeDirectory = userHomeDirectory == null
           ? AbyssAgyIsolation.defaultHome(
               parentEnvironment ?? Platform.environment,
             )
           : p.normalize(p.absolute(userHomeDirectory)),
       _activeBuild = pinnedBuild ?? AbyssAgyOfficialBuild.build,
       _isAbyss = isAbyss ?? AppEdition.isAbyss,
       _isWindows = isWindows ?? Platform.isWindows;

  final String root;

  /// The real project folder, when the caller has one. The profile root is
  /// refused inside it; the production singleton has no single project.
  final String? projectRoot;
  final Map<String, String> parentEnvironment;

  /// The real user home. The root may live under it (Abyss's own data is
  /// there on Windows), but never be it or its ancestor.
  final String userHomeDirectory;
  acp.AgyBuild _activeBuild;
  acp.AgyBuild get pinnedBuild => _activeBuild;

  /// Under test only: accept a build other than the official 1.5.20 manifest.
  final bool allowUnofficialBuild;

  /// Allow upgrading to newer official Google Antigravity releases verified
  /// against Google's official download prefix and SHA-512 manifest.
  final bool allowOfficialUpdates;
  final bool _isAbyss;
  final bool _isWindows;

  static const _format = 1;
  static const _maxStateBytes = 64 * 1024;
  static const _manifestName = 'preview.json';
  static const _officialDownloadsPrefix =
      'https://storage.googleapis.com/antigravity-public/antigravity-cli/';

  /// The preview's own directory under the app data directory.
  static String defaultRoot(String dataDirectory) =>
      p.join(dataDirectory, 'antigravity', 'abyss-preview');

  String get home => p.join(root, 'home');
  String get geminiDirectory => p.join(home, '.gemini');
  String get appDataDirectory => p.join(home, 'AppData', 'Roaming');
  String get localAppDataDirectory => p.join(home, 'AppData', 'Local');
  String get workspacePath => p.join(root, 'workspace');
  String get tempPath => p.join(root, 'tmp');
  String get executablePath =>
      p.join(root, 'bin', pinnedBuild.version, 'antigravity.exe');
  String get manifestPath => p.join(root, _manifestName);

  /// Verifies the profile and returns its launch specification. It never
  /// starts a process; [AbyssAgyPreviewPrepared.start] does that explicitly.
  Future<AbyssAgyPreviewPrepared> prepare({
    File? binarySource,
    acp.AgyBuild? upgradeBuild,
    String? workingDirectory,
  }) async {
    if (!_isAbyss) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.unsupportedEdition,
        'The Antigravity preview is only available in Abyss',
      );
    }
    if (!_isWindows) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.unsupportedPlatform,
        'The Antigravity preview is only available on Windows',
      );
    }
    if (upgradeBuild != null) {
      _checkOfficialBuild(upgradeBuild);
    } else if (allowOfficialUpdates) {
      await _loadInstalledOfficialBuild();
    }
    _checkPinnedBuild();
    _checkRoots();
    _checkReparsePath();

    final expected = _expectedManifestText();
    final owned = await _rootIsOwned();
    if (!owned) {
      if (upgradeBuild != null) _activeBuild = upgradeBuild;
      if (binarySource == null) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.binaryMissing,
          'No verified pinned Antigravity build is available. Pass an '
          'explicitly verified binarySource to prepare a new preview.',
        );
      }
      await _checkSourceBinary(binarySource);
      await _createFresh(_expectedManifestText(), binarySource);
    } else if (upgradeBuild != null &&
        upgradeBuild.version != _activeBuild.version) {
      if (binarySource == null) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.binaryMissing,
          'Upgrading the Antigravity build requires a verified binary.',
        );
      }
      await _upgradeBinary(expected, upgradeBuild, binarySource);
      await _verifyExisting(_expectedManifestText());
    } else {
      if (binarySource != null) await _repairBinary(expected, binarySource);
      await _verifyExisting(expected);
    }

    return AbyssAgyPreviewPrepared._(
      AbyssAgyPreviewLaunchSpec(
        executable: executablePath,
        arguments: List.unmodifiable([
          'acp',
          '--stdio',
          '--disable-telemetry',
          '--gemini-dir',
          geminiDirectory,
          '--process-per-session',
          '--include-default-customizations=false',
        ]),
        workingDirectory: workingDirectory ?? workspacePath,
        environment: Map.unmodifiable(_environment()),
        includeParentEnvironment: false,
        geminiDirectory: geminiDirectory,
        homeDirectory: home,
        tempDirectory: tempPath,
        workspaceDirectory: workspacePath,
        build: pinnedBuild,
      ),
    );
  }

  Future<void> _loadInstalledOfficialBuild() async {
    if (FileSystemEntity.typeSync(manifestPath, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    try {
      final raw = jsonDecode(await File(manifestPath).readAsString());
      if (raw is! Map) return;
      final version = raw['version'];
      final target = raw['target'];
      final url = raw['url'];
      final sha512 = raw['sha512'];
      if (version is! String ||
          target is! String ||
          url is! String ||
          sha512 is! String) {
        return;
      }
      final candidate = acp.AgyBuild(
        version: version,
        target: target,
        url: url,
        sha512: sha512,
      );
      _checkOfficialBuild(candidate);
      _activeBuild = candidate;
    } on Object {
      // Keep default activeBuild; _verifyExisting will report tampering.
    }
  }

  Future<void> _upgradeBinary(
    String oldExpected,
    acp.AgyBuild nextBuild,
    File source,
  ) async {
    await _verifyLayout(oldExpected, repairingBinary: true);
    final previousVersionDir = File(executablePath).parent;
    final previousBuild = _activeBuild;
    _activeBuild = nextBuild;
    try {
      await _checkSourceBinary(source);
      final target = File(executablePath);
      await target.parent.create(recursive: true);
      await _verifyDirectory(target.parent.path);
      await _copyVerifiedSource(source, replace: true);
      if (previousVersionDir.existsSync() &&
          !p.equals(previousVersionDir.path, target.parent.path)) {
        await previousVersionDir.delete(recursive: true);
      }
      await File(manifestPath).writeAsString(_expectedManifestText());
    } on Object {
      _activeBuild = previousBuild;
      rethrow;
    }
  }

  void _checkOfficialBuild(acp.AgyBuild build) {
    if (!RegExp(r'^\d+\.\d+\.\d+').hasMatch(build.version) ||
        build.target != AbyssAgyOfficialBuild.target ||
        !build.url.startsWith(_officialDownloadsPrefix) ||
        !RegExp(r'^[a-fA-F0-9]{128}$').hasMatch(build.sha512)) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.manifestMismatch,
        'The preview build is not a valid official Windows x64 manifest',
      );
    }
  }

  void _checkPinnedBuild() {
    if (!allowUnofficialBuild &&
        !allowOfficialUpdates &&
        pinnedBuild != AbyssAgyOfficialBuild.build) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.manifestMismatch,
        'Only the pinned official Antigravity 1.5.20 build may be previewed',
      );
    }
    if (allowOfficialUpdates) {
      _checkOfficialBuild(pinnedBuild);
      return;
    }
    if (pinnedBuild.version != AbyssAgyOfficialBuild.version ||
        pinnedBuild.target != AbyssAgyOfficialBuild.target ||
        !pinnedBuild.url.startsWith(_officialDownloadsPrefix) ||
        !RegExp(r'^[a-fA-F0-9]{128}$').hasMatch(pinnedBuild.sha512)) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.manifestMismatch,
        'The preview build is not the official 1.5.20 Windows x64 manifest',
      );
    }
  }

  void _checkRoots() {
    final r = _realOrSelf(root);
    final project = projectRoot;
    if (project != null) {
      final real = _realOrSelf(project);
      if (p.equals(r, real) || p.isWithin(r, real) || p.isWithin(real, r)) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.invalidRoot,
          'The preview root must be separate from the real project',
        );
      }
    }
    if (userHomeDirectory.isEmpty) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidRoot,
        'The real user home is unknown, so isolation cannot be proven',
      );
    }
    final homePath = _realOrSelf(userHomeDirectory);
    // A root under the user's home is where Abyss keeps its own data
    // (e.g. %APPDATA%\abyss). Only the home itself and its ancestors are
    // refused: an ancestor would make the preview's dedicated home cover
    // the user's real files.
    if (p.equals(r, homePath) || p.isWithin(r, homePath)) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidRoot,
        'The preview root must not be the user home or contain it',
      );
    }
    for (final protected in [
      p.join(homePath, '.gemini'),
      p.join(homePath, '.antigravity'),
      p.join(homePath, '.baocode'),
      p.join(homePath, '.abyss'),
    ]) {
      if (p.equals(r, protected) || p.isWithin(protected, r)) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.invalidRoot,
          'The preview root must not be inside a real Antigravity or app '
          'profile',
        );
      }
    }
  }

  /// Refuses a root reached through a link or junction.
  ///
  /// A reparse point on any existing component could make the lexical path
  /// and the real one differ, so the isolated home would not be where the
  /// profile says. The final root and its children are also checked by
  /// [_ensureWithinRoot] once created.
  void _checkReparsePath() {
    var current = p.normalize(p.absolute(root));
    while (true) {
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw AbyssAgyGuardException(
          AbyssAgyGuardCode.invalidRoot,
          'The preview root is reached through a link or junction',
          detail: current,
        );
      }
      final parent = p.dirname(current);
      if (p.equals(parent, current)) return;
      current = parent;
    }
  }

  Future<bool> _rootIsOwned() async {
    final type = FileSystemEntity.typeSync(root, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.directory) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidRoot,
        'The preview root is not a plain directory',
      );
    }
    final entries = await Directory(root).list(followLinks: false).toList();
    if (entries.isEmpty) return false;
    if (FileSystemEntity.typeSync(manifestPath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.rootNotOwned,
        'The preview root already has contents but no preview.json ownership '
        'file',
      );
    }
    return true;
  }

  String _expectedManifestText() {
    final manifest = <String, Object?>{
      'format': _format,
      'edition': 'Abyss',
      'mode': 'independent-preview',
      'version': pinnedBuild.version,
      'target': pinnedBuild.target,
      'url': pinnedBuild.url,
      'sha512': pinnedBuild.sha512.toLowerCase(),
      'binary': _relative(executablePath),
      'home': _relative(home),
      'geminiDir': _relative(geminiDirectory),
      'workspace': _relative(workspacePath),
      'temp': _relative(tempPath),
    };
    return jsonEncode(manifest);
  }

  Future<void> _createFresh(String expected, File source) async {
    try {
      await Directory(root).create(recursive: true);
      await Directory(p.dirname(executablePath)).create(recursive: true);
      await Directory(home).create(recursive: true);
      await Directory(geminiDirectory).create(recursive: true);
      await Directory(appDataDirectory).create(recursive: true);
      await Directory(localAppDataDirectory).create(recursive: true);
      await Directory(workspacePath).create(recursive: true);
      await Directory(tempPath).create(recursive: true);
      await File(manifestPath).writeAsString(expected, flush: true);
      await _copyVerifiedSource(source);
    } on AbyssAgyGuardException {
      rethrow;
    } on FileSystemException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'The preview directory could not be created',
        detail: error.message,
      );
    }
    await _verifyExisting(expected);
  }

  Future<void> _repairBinary(String expected, File source) async {
    // Repair only the executable of an otherwise intact, owned profile.
    // Never recreate or overwrite its login, workspace, or manifest.
    await _verifyLayout(expected, repairingBinary: true);
    await _checkSourceBinary(source);
    final target = File(executablePath);
    try {
      await target.parent.create(recursive: true);
      await _verifyDirectory(target.parent.path);
      await _retireUpdaterBackup(target.parent);
      // Replace even a valid target if there is interrupted-copy debris.
      // This removes the debris through the same verified staging path.
      await _copyVerifiedSource(source, replace: true);
    } on AbyssAgyGuardException {
      rethrow;
    } on FileSystemException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'The pinned Antigravity binary could not be replaced',
        detail: error.message,
      );
    }
  }

  /// agy 1.5.20's updater renames the running executable to
  /// `antigravity.exe.<process start time>.old`. Move that name aside only
  /// if its bytes match the pinned build, so a repaired profile can pass
  /// the directory shape check. Keep it beside the profile, not in bin.
  static final _updaterBackup = RegExp(r'^antigravity\.exe\.\d+\.old$');

  Future<void> _retireUpdaterBackup(Directory directory) async {
    final old = <File>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File && _updaterBackup.hasMatch(p.basename(entity.path))) {
        old.add(entity);
      }
    }
    if (old.isEmpty) return;
    for (final file in old) {
      await _verifyBinary(file, missing: AbyssAgyGuardCode.binaryModified);
    }
    final retired = await Directory(root).parent
        .createTemp('${p.basename(root)}-updater-backup-');
    for (final file in old) {
      await file.rename(p.join(retired.path, p.basename(file.path)));
    }
  }

  Future<void> _copyVerifiedSource(File source, {bool replace = false}) async {
    final target = File(executablePath);
    final part = File('$executablePath.part');
    final partType = await FileSystemEntity.type(part.path, followLinks: false);
    if (partType == FileSystemEntityType.file && replace) {
      // A previous installation can have left its own incomplete staging file.
      await _ensureWithinRoot(part.path);
      await part.delete();
    }
    await part.create(exclusive: true);
    var installed = false;
    try {
      await source.openRead().pipe(part.openWrite());
      await _verifyBinary(part, missing: AbyssAgyGuardCode.binaryMissing);
      final type = await FileSystemEntity.type(target.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          !(replace && type == FileSystemEntityType.file)) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.stateModified,
          'The Antigravity binary destination is not available',
        );
      }
      // Stage on the same volume and verify before replacing the old binary.
      await part.rename(target.path);
      installed = true;
    } finally {
      if (!installed) await part.delete().catchError((_) => part);
    }
  }

  static Future<String> _fileSha512(String path) => Isolate.run(
    () async =>
        '${await sha512.bind(File(path).openRead()).first}'.toLowerCase(),
  );

  Future<void> _checkSourceBinary(File source) async {
    if (FileSystemEntity.typeSync(source.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.binaryMissing,
        'The Antigravity build to verify is not a regular file',
      );
    }
    final String digest;
    try {
      digest = await _fileSha512(source.path);
    } on FileSystemException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.binaryMissing,
        'The Antigravity build could not be read',
        detail: error.message,
      );
    }
    if (digest != pinnedBuild.sha512.toLowerCase()) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.manifestMismatch,
        'The Antigravity build does not match the pinned 1.5.20 manifest',
      );
    }
  }

  Future<void> _verifyExisting(String expected) async {
    await _verifyLayout(expected);
    await _verifyBinary(
      File(executablePath),
      missing: AbyssAgyGuardCode.stateMissing,
    );
  }

  Future<void> _verifyLayout(
    String expected, {
    bool repairingBinary = false,
  }) async {
    await _verifyTextFile(
      manifestPath,
      expected,
      missing: AbyssAgyGuardCode.stateMissing,
    );
    await _verifyOnlyEntries(
      Directory(root),
      const {'preview.json', 'bin', 'home', 'workspace', 'tmp'},
      missing: AbyssAgyGuardCode.rootNotOwned,
      optional: repairingBinary ? const {'bin'} : const {},
    );
    final bin = Directory(p.join(root, 'bin'));
    final versionDir = File(executablePath).parent;
    if (!repairingBinary || await bin.exists()) {
      await _verifyOnlyEntries(
        bin,
        {pinnedBuild.version},
        missing: AbyssAgyGuardCode.stateMissing,
        optional: repairingBinary ? {pinnedBuild.version} : const {},
      );
    }
    if (!repairingBinary || await versionDir.exists()) {
      await _verifyOnlyEntries(
        versionDir,
        {'antigravity.exe', if (repairingBinary) 'antigravity.exe.part'},
        missing: AbyssAgyGuardCode.stateMissing,
        optional: repairingBinary
            ? const {'antigravity.exe', 'antigravity.exe.part'}
            : const {},
        allowUpdaterBackup: repairingBinary,
      );
    }
    for (final directory in [
      home,
      geminiDirectory,
      appDataDirectory,
      localAppDataDirectory,
      tempPath,
    ]) {
      await _verifyDirectory(directory);
    }
    await _verifyEmptyWorkspace();
  }

  Future<void> _verifyTextFile(
    String path,
    String expected, {
    required AbyssAgyGuardCode missing,
  }) async {
    if (expected.length > _maxStateBytes) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned file is larger than the preview allows',
        detail: path,
      );
    }
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw AbyssAgyGuardException(
        missing,
        'A preview-owned file is missing',
        detail: path,
      );
    }
    if (type != FileSystemEntityType.file) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned file is not a regular file',
        detail: path,
      );
    }
    await _ensureWithinRoot(path);
    final file = File(path);
    if (await file.length() != expected.length) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned file was modified',
        detail: path,
      );
    }
    if (await file.readAsString() != expected) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned file was modified',
        detail: path,
      );
    }
  }

  Future<void> _verifyOnlyEntries(
    Directory directory,
    Set<String> expected, {
    required AbyssAgyGuardCode missing,
    Set<String> optional = const {},
    bool allowUpdaterBackup = false,
  }) async {
    final type = FileSystemEntity.typeSync(directory.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw AbyssAgyGuardException(
        missing,
        'A preview-owned directory is missing',
        detail: directory.path,
      );
    }
    if (type != FileSystemEntityType.directory) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned path is not a plain directory',
        detail: directory.path,
      );
    }
    await _ensureWithinRoot(directory.path);
    final names = <String>{};
    await for (final entity in directory.list(followLinks: false)) {
      if (FileSystemEntity.typeSync(entity.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw AbyssAgyGuardException(
          AbyssAgyGuardCode.stateModified,
          'A preview-owned directory contains a link',
          detail: entity.path,
        );
      }
      final name = p.basename(entity.path);
      if (allowUpdaterBackup &&
          entity is File &&
          _updaterBackup.hasMatch(name)) {
        continue;
      }
      names.add(name);
    }
    if (!expected.containsAll(names)) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned directory has unexpected entries',
        detail: directory.path,
      );
    }
    if (!names.containsAll(expected.difference(optional))) {
      throw AbyssAgyGuardException(
        missing,
        'A preview-owned directory has missing entries',
        detail: directory.path,
      );
    }
  }

  Future<void> _verifyDirectory(String path) async {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateMissing,
        'A preview-owned directory is missing',
        detail: path,
      );
    }
    if (type != FileSystemEntityType.directory) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned path is not a plain directory',
        detail: path,
      );
    }
    await _ensureWithinRoot(path);
  }

  Future<void> _verifyEmptyWorkspace() async {
    final type = FileSystemEntity.typeSync(workspacePath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.stateMissing,
        'The preview workspace is missing',
      );
    }
    if (type != FileSystemEntityType.directory) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'The preview workspace is not a plain directory',
      );
    }
    await _ensureWithinRoot(workspacePath);
    final empty = await Directory(workspacePath)
        .list(followLinks: false)
        .isEmpty;
    if (!empty) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.workspaceNotClean,
        'The preview workspace is not empty; use a fresh preview root',
      );
    }
  }

  Future<void> _verifyBinary(
    File file, {
    required AbyssAgyGuardCode missing,
  }) async {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw AbyssAgyGuardException(
        missing,
        'The pinned Antigravity binary is missing',
        detail: file.path,
      );
    }
    if (type != FileSystemEntityType.file) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'The Antigravity binary is not a regular file',
        detail: file.path,
      );
    }
    await _ensureWithinRoot(file.path);
    final String digest;
    try {
      digest = await _fileSha512(file.path);
    } on FileSystemException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'The Antigravity binary could not be read',
        detail: error.message,
      );
    }
    if (digest != pinnedBuild.sha512.toLowerCase()) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.binaryModified,
        'The Antigravity binary does not match the pinned 1.5.20 manifest',
        detail: file.path,
      );
    }
  }

  Future<void> _ensureWithinRoot(String path) async {
    final String rootReal;
    final String real;
    try {
      rootReal = await Directory(root).resolveSymbolicLinks();
      real =
          FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.directory
          ? await Directory(path).resolveSymbolicLinks()
          : await File(path).resolveSymbolicLinks();
    } on FileSystemException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned path could not be resolved',
        detail: error.message,
      );
    }
    if (!p.equals(real, rootReal) && !p.isWithin(rootReal, real)) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A preview-owned path resolves outside the preview root',
        detail: path,
      );
    }
  }

  Map<String, String> _environment() => AbyssAgyIsolation.environment(
    parentEnvironment: parentEnvironment,
    home: home,
    appDataDirectory: appDataDirectory,
    localAppDataDirectory: localAppDataDirectory,
    tempPath: tempPath,
  );

  String _relative(String path) =>
      p.relative(path, from: root).replaceAll('\\', '/');

  static String _realOrSelf(String path) {
    try {
      return Directory(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return p.normalize(p.absolute(path));
    }
  }
}

/// The independent preview runtime: one pinned process at a time, an explicit
/// official sign-in and catalog, and a bounded stop that proves exit before
/// configuration or logout is changed.
///
/// It never reads a user's credentials, never logs in implicitly, never writes
/// a team hook or MCP server, and never falls back to a system `agy`.
class AbyssAgyPreviewRuntime implements app.AgyRuntime {
  AbyssAgyPreviewRuntime(
    this.profile, {
    this.launcher,
    this.runner,
    this.downloader,
    this.startSettleTimeout = const Duration(seconds: 25),
    this.stopTimeout = const Duration(seconds: 5),
    this.catalogTimeout = const Duration(seconds: 60),
    this.authTimeout = const Duration(minutes: 10),
  });

  /// The production preview: the pinned profile under Abyss's own data
  /// directory, with no single project to stay out of.
  ///
  /// Constructing it writes nothing; the first [install], [models] or [start]
  /// does.
  static AbyssAgyPreviewRuntime get instance =>
      _instance ??= AbyssAgyPreviewRuntime(
        AbyssAgyPreviewProfile(
          root: AbyssAgyPreviewProfile.defaultRoot(DataDirectory.current.path),
          parentEnvironment: Platform.environment,
          allowOfficialUpdates: true,
        ),
      );

  static AbyssAgyPreviewRuntime? _instance;

  static final StreamController<acp.AgyQuota?> _quotaUpdates =
      StreamController<acp.AgyQuota?>.broadcast();

  static Stream<acp.AgyQuota?> get quotaUpdates => _quotaUpdates.stream;

  /// Replaces the production singleton, e.g. with a fake under test.
  static set instance(AbyssAgyPreviewRuntime value) => _instance = value;

  final AbyssAgyPreviewProfile profile;
  final AbyssAgyPreviewProcessLauncher? launcher;
  final AbyssAgyPreviewCommandRunner? runner;
  final AbyssAgyPreviewDownloader? downloader;
  final Duration startSettleTimeout;
  final Duration stopTimeout;
  final Duration catalogTimeout;
  final Duration authTimeout;

  final Set<acp.AcpTransport> _live = {};
  Completer<void>? _starting;
  Future<void> _operation = Future<void>.value();
  int _maintenance = 0;
  bool _closed = false;
  Future<void>? _stopping;

  /// The model ids of the last official catalog this profile listed.
  Set<String> _catalog = const {};

  String? _cacheDirLoaded;
  acp.AgyModelsCache? _accountCache;
  acp.AgyQuota? _quotaCache;
  Future<acp.AgyQuota>? _quotaInFlight;
  static const _quotaMaxAge = Duration(seconds: 60);

  String get _cacheDir => Directory(profile.root).parent.path;

  void _ensureCacheLoaded() {
    final dir = _cacheDir;
    if (_cacheDirLoaded == dir) return;
    _cacheDirLoaded = dir;
    _accountCache = acp.AgyAccountCache(dir).readSync();
    _quotaCache = acp.AgyQuotaCache(dir).readSync();
  }

  /// Whether [id] was in the verified official catalog of this profile.
  ///
  /// Only [models] fills it, only with a non-empty official answer; [signOut]
  /// and [install] clear it because the account or build may have changed.
  bool hasModel(String id) => _catalog.contains(id);

  /// The verified catalog this profile last listed (ids only).
  Set<String> get catalog => Set.unmodifiable(_catalog);

  String get workspace => profile.workspacePath;
  String get geminiDir => profile.geminiDirectory;

  // `agy models` can return a public catalog before login. Keep a separate
  // host receipt for an explicit, successful ACP authenticate in this profile.
  // This is not a credential or proof that the remote session has not expired.
  File get _loginReceipt => File('${profile.root}.signed-in');
  String get _loginValue =>
      'abyss-preview-oauth:${profile.pinnedBuild.version}\n';

  Future<bool> _hasLoginReceipt() async {
    final file = _loginReceipt;
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    final text = await file.readAsString();
    return text == _loginValue ||
        (profile.allowOfficialUpdates &&
            text.startsWith('abyss-preview-oauth:'));
  }

  Future<void> _clearLoginReceipt() async {
    final file = _loginReceipt;
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file) {
      throw const acp.AgyUnavailable('The preview sign-in receipt is invalid');
    }
    await file.delete();
  }

  @override
  Future<String?> version() async {
    try {
      await profile.prepare();
      return profile.pinnedBuild.version;
    } on AbyssAgyGuardException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<String> latestVersion() async {
    if (profile.allowOfficialUpdates && downloader == null) {
      try {
        return (await acp.AgyRelease().latest(
          acp.AgyRelease.currentTarget(),
        )).version;
      } on Object {
        // Offline or feed unavailable: keep current version.
      }
    }
    return profile.pinnedBuild.version;
  }

  /// Downloads the official build (Google's feed, SHA-512 verified by
  /// [acp.AgyRelease]) and prepares this profile with it.
  @override
  Future<void> install({void Function(double progress)? onProgress}) =>
      _exclusive(() async {
        await _drainForMaintenance();
        final current = await version();
        final acp.AgyBuild targetBuild;
        if (profile.allowOfficialUpdates && downloader == null) {
          targetBuild = await acp.AgyRelease().latest(
            acp.AgyRelease.currentTarget(),
          );
          if (current == targetBuild.version) return;
        } else {
          if (current != null) return;
          targetBuild = profile.pinnedBuild;
        }
        final staging = await Directory.systemTemp.createTemp(
          'abyss-preview-download-',
        );
        try {
          final part = File(p.join(staging.path, 'antigravity.exe'));
          final report = onProgress == null
              ? null
              : (int received, int total) {
                  if (total > 0) onProgress(received / total);
                };
          try {
            final injected = downloader;
            if (injected != null) {
              await injected(targetBuild, part, onProgress: report);
            } else {
              await acp.AgyRelease().download(
                targetBuild,
                part,
                onProgress: report,
              );
            }
          } on acp.AgyUnavailable catch (error) {
            throw acp.AgyUnavailable(
              'The pinned Antigravity build could not be downloaded',
              detail: error.message,
            );
          }
          try {
            await profile.prepare(
              binarySource: part,
              upgradeBuild: profile.allowOfficialUpdates ? targetBuild : null,
            );
          } on AbyssAgyGuardException catch (error) {
            throw acp.AgyUnavailable(
              'The preview profile could not be installed',
              detail: error.message,
            );
          }
          _catalog = const {};
        } finally {
          if (staging.existsSync()) {
            await staging.delete(recursive: true).catchError((_) => staging);
          }
        }
      });

  @override
  void warm() {}

  @override
  Future<acp.AcpTransport> start(String cwd) async {
    while (_starting != null) {
      await _starting!.future;
    }
    final reason = _closed
        ? 'runtime closed'
        : _stopping != null
        ? 'previous preview is still stopping'
        : _maintenance > 0
        ? 'maintenance operation in progress'
        : null;
    if (reason != null) {
      throw acp.AgyUnavailable(
        'The Antigravity preview process is unavailable',
        detail: reason,
      );
    }
    final starting = _starting = Completer<void>();
    try {
      final prepared = await _prepare(workingDirectory: cwd);
      if (!Directory(cwd).existsSync()) {
        throw const acp.AgyUnavailable(
          'The Antigravity preview process is unavailable',
          detail: 'working directory does not exist',
        );
      }
      if (_closed || _stopping != null) {
        throw const acp.AgyUnavailable(
          'The Antigravity preview runtime has ended',
        );
      }
      final process = await prepared.start(launcher: launcher);
      _live.add(process);
      process.exited.then<void>((_) => _live.remove(process)).ignore();
      if (_closed || _stopping != null) {
        process.close();
        throw const acp.AgyUnavailable(
          'The Antigravity preview runtime has ended',
        );
      }
      return process;
    } finally {
      _starting = null;
      starting.complete();
    }
  }

  @override
  Future<List<acp.AgyModel>> models({bool refresh = false}) => _exclusive(() async {
    // A catalog refresh is observational, not authorization to stop a chat.
    if (_live.isNotEmpty || _starting != null) {
      throw const acp.AgyUnavailable(
        'Close the active preview before refreshing models',
      );
    }
    _catalog = const {};
    final spec = (await _prepare()).spec;
    if (runner == null && !await _hasLoginReceipt()) {
      throw const acp.AgyUnavailable('Sign in to Antigravity', signIn: true);
    }
    if (runner == null) {
      try {
        final fetched = await acp.runAgyModels(
          executable: spec.executable,
          environment: spec.environment,
          geminiDir: spec.geminiDirectory,
          timeout: catalogTimeout,
        );
        if (fetched.models.isNotEmpty) {
          _catalog = {for (final model in fetched.models) model.id};
          final updated = acp.AgyModelsCache(
            models: fetched.models,
            account: fetched.account,
          );
          _cacheDirLoaded = _cacheDir;
          _accountCache = updated;
          await acp.AgyAccountCache(_cacheDir).write(updated);
          return fetched.models;
        }
        throw const acp.AgyUnavailable('Antigravity listed no models');
      } on acp.AgyUnavailable catch (error) {
        if (error.signIn) {
          _cacheDirLoaded = _cacheDir;
          _accountCache = null;
          _quotaCache = null;
          await acp.AgyAccountCache(_cacheDir).clear();
          await acp.AgyQuotaCache(_cacheDir).clear();
          _quotaUpdates.add(null);
        }
        rethrow;
      }
    }
    final ProcessResult result;
    try {
      result = await runner!.call(spec, const ['models'], catalogTimeout);
    } on TimeoutException {
      throw const acp.AgyUnavailable('Antigravity did not list its models');
    } on ProcessException {
      throw const acp.AgyUnavailable('Antigravity could not start');
    }
    final output = '${result.stdout}';
    final models = acp.parseAgyModels(output);
    if (models.isNotEmpty) {
      _catalog = {for (final model in models) model.id};
      return models;
    }
    final said = '$output\n${result.stderr}';
    if (RegExp(
      r'log ?in|sign ?in|logged',
      caseSensitive: false,
    ).hasMatch(said)) {
      throw const acp.AgyUnavailable('Sign in to Antigravity', signIn: true);
    }
    throw const acp.AgyUnavailable('Antigravity listed no models');
  });

  @override
  List<acp.AgyModel>? get cachedModels {
    _ensureCacheLoaded();
    final models = _accountCache?.models;
    return models == null || models.isEmpty ? null : models;
  }

  @override
  String? get signedInAccount {
    _ensureCacheLoaded();
    return _accountCache?.account;
  }

  @override
  acp.AgyQuota? get cachedQuota {
    _ensureCacheLoaded();
    return _quotaCache;
  }

  @override
  Future<acp.AgyQuota> quota({bool refresh = false}) async {
    _ensureCacheLoaded();
    if (!refresh) {
      final cached = _quotaCache;
      if (cached != null &&
          cached.isNotEmpty &&
          DateTime.now().difference(cached.fetchedAt) < _quotaMaxAge) {
        return cached;
      }
    }
    return _quotaInFlight ??= _fetchQuota().whenComplete(
      () => _quotaInFlight = null,
    );
  }

  Future<acp.AgyQuota> _fetchQuota() async {
    if (_closed) {
      throw const acp.AgyUnavailable(
        'The Antigravity preview runtime has ended',
      );
    }
    final spec = (await _prepare()).spec;
    if (runner == null && !await _hasLoginReceipt()) {
      throw const acp.AgyUnavailable('Sign in to Antigravity', signIn: true);
    }
    try {
      final fetched = await acp.runAgyQuota(
        executable: spec.executable,
        environment: spec.environment,
        geminiDir: spec.geminiDirectory,
        timeout: catalogTimeout,
      );
      _cacheDirLoaded = _cacheDir;
      _quotaCache = fetched;
      await acp.AgyQuotaCache(_cacheDir).write(fetched);
      _quotaUpdates.add(fetched);
      return fetched;
    } on acp.AgyUnavailable catch (error) {
      if (error.signIn) {
        _cacheDirLoaded = _cacheDir;
        _quotaCache = null;
        await acp.AgyQuotaCache(_cacheDir).clear();
        _quotaUpdates.add(null);
      }
      rethrow;
    }
  }

  @override
  Future<void> signIn({Future<void>? cancel}) => _exclusive(() async {
    await _drainForMaintenance();
    await _prepare();
    _catalog = const {};
    await _clearLoginReceipt();
    var givenUp = false;
    await _withSession((connection) async {
      unawaited(
        cancel?.then((_) {
          givenUp = true;
          connection.close();
        }),
      );
      try {
        await connection
            .request('authenticate', const {'methodId': 'oauth-personal'})
            .timeout(authTimeout);
      } on TimeoutException {
        throw const acp.AgyUnavailable('Signing in to Antigravity timed out');
      } on acp.AcpError {
        if (givenUp) {
          throw const acp.AgyUnavailable(
            'Signing in to Antigravity was cancelled',
          );
        }
        throw const acp.AgyUnavailable(
          'Signing in to Antigravity did not finish',
        );
      }
    });
    if (givenUp) {
      throw const acp.AgyUnavailable('Signing in to Antigravity was cancelled');
    }
    await writeFileAtomically(_loginReceipt, _loginValue);
  });

  @override
  Future<void> signOut() => _exclusive(() async {
    await _drainForMaintenance();
    await _prepare();
    _catalog = const {};
    _accountCache = null;
    _quotaCache = null;
    _cacheDirLoaded = _cacheDir;
    await _clearLoginReceipt();
    await acp.AgyAccountCache(_cacheDir).clear();
    await acp.AgyQuotaCache(_cacheDir).clear();
    _quotaUpdates.add(null);
    await _withSession((connection) async {
      try {
        await connection
            .request('logout', const {})
            .timeout(startSettleTimeout);
      } on TimeoutException {
        throw const acp.AgyUnavailable('Signing out of Antigravity timed out');
      } on acp.AcpError {
        throw const acp.AgyUnavailable(
          'Signing out of Antigravity did not finish',
        );
      }
    });
  });

  @override
  Future<void> deleteSession(String sessionId) async {
    if (sessionId.length < 8 || sessionId.contains(RegExp(r'[/\\.]'))) return;
    final data = Directory(p.join(profile.geminiDirectory, 'antigravity-cli'));
    if (!data.existsSync()) return;
    await for (final entity in data.list(recursive: true, followLinks: false)) {
      if (!p.basename(entity.path).startsWith(sessionId)) continue;
      try {
        await entity.delete(recursive: true);
      } on FileSystemException {
        // Gone already or held.
      }
    }
  }

  /// Ends the lease's preview process and waits for it to exit.
  ///
  /// Reusable: after it returns the runtime accepts the next lease. It is
  /// terminal only when exit cannot be proven (or a start does not settle)
  /// within the timeouts, after which every call is refused.
  @override
  Future<void> stopAll() {
    if (_stopping case final ongoing?) return ongoing;
    if (_closed) {
      return Future.error(
        const acp.AgyUnavailable(
          'The previous Antigravity preview could not be confirmed stopped',
        ),
      );
    }
    final run = _stop().whenComplete(() => _stopping = null);
    _stopping = run;
    return run;
  }

  Future<void> _stop() async {
    final starting = _starting;
    if (starting != null) {
      try {
        await starting.future.timeout(startSettleTimeout);
      } on TimeoutException {
        _closed = true;
        throw const acp.AgyUnavailable(
          'The preview Antigravity process did not finish starting',
        );
      }
    }
    await _closeLive();
  }

  Future<T> _exclusive<T>(Future<T> Function() action) {
    final previous = _operation;
    final gate = Completer<void>();
    _operation = gate.future;
    return () async {
      await previous;
      _maintenance++;
      try {
        if (_closed) {
          throw const acp.AgyUnavailable(
            'The Antigravity preview runtime has ended',
          );
        }
        return await action();
      } finally {
        _maintenance--;
        gate.complete();
      }
    }();
  }

  /// Verifies the profile, reporting app-level errors to the host.
  ///
  /// The guard's own exception stays internal: the host sees [AgyUnavailable],
  /// with `notInstalled` when that is what it takes.
  Future<AbyssAgyPreviewPrepared> _prepare({String? workingDirectory}) async {
    try {
      return await profile.prepare(workingDirectory: workingDirectory);
    } on AbyssAgyGuardException catch (error) {
      final notInstalled = switch (error.code) {
        AbyssAgyGuardCode.binaryMissing ||
        AbyssAgyGuardCode.stateMissing => true,
        _ => false,
      };
      throw acp.AgyUnavailable(
        notInstalled
            ? 'Antigravity is not installed for the preview'
            : 'The Antigravity preview profile is unavailable',
        notInstalled: notInstalled,
        detail: error.message,
      );
    }
  }

  Future<void> _drainForMaintenance() async {
    final starting = _starting;
    if (starting != null) {
      try {
        await starting.future.timeout(startSettleTimeout);
      } on TimeoutException {
        _closed = true;
        throw const acp.AgyUnavailable(
          'The preview Antigravity process did not finish starting',
        );
      }
    }
    await _closeLive();
  }

  /// Closes every live process and waits for its exit.
  ///
  /// A process whose exit cannot be proven is not forgotten, and the runtime
  /// ends: continuing would risk a second process on one profile.
  Future<void> _closeLive() async {
    final processes = _live.toList(growable: false);
    if (processes.isEmpty) return;
    for (final process in processes) {
      process.close();
    }
    try {
      await Future.wait(processes.map((process) => process.exited))
          .timeout(stopTimeout);
    } on TimeoutException {
      _closed = true;
      throw const acp.AgyUnavailable(
        'The preview Antigravity process did not exit; configuration and '
        'sign-out are refused',
      );
    }
    _live.removeAll(processes);
  }

  Future<void> _withSession(
    Future<void> Function(acp.AcpConnection connection) use,
  ) async {
    final process = await _startForMaintenance();
    final connection = acp.AcpConnection(
      process,
      onRequest: (method, _) async =>
          throw acp.AcpError(-32601, 'Method not found: $method'),
      onNotification: (_, _) {},
    );
    Object? failure;
    StackTrace? stack;
    try {
      await connection
          .request('initialize', abyssAgyPreviewHello)
          .timeout(startSettleTimeout);
      await use(connection);
    } on Object catch (error, trace) {
      failure = error;
      stack = trace;
    }
    connection.close();
    try {
      await process.exited.timeout(stopTimeout);
    } on TimeoutException {
      _closed = true;
      throw const acp.AgyUnavailable(
        'The preview Antigravity process did not exit after sign-in',
      );
    }
    _live.remove(process);
    if (failure != null) {
      Error.throwWithStackTrace(failure, stack!);
    }
  }

  Future<acp.AcpTransport> _startForMaintenance() async {
    final prepared = await _prepare();
    if (_closed) {
      throw const acp.AgyUnavailable(
        'The Antigravity preview runtime has ended',
      );
    }
    final process = await prepared.start(launcher: launcher);
    _live.add(process);
    process.exited.then<void>((_) => _live.remove(process)).ignore();
    return process;
  }
}
