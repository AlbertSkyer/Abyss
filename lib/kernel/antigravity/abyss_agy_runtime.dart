import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart'
    show AcpProcessTransport, AcpTransport, AgyBuild;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../platform/app_edition.dart';

/// The official `agy` 1.5.20 Windows x64 build Abyss is pinned to.
///
/// These are the fields of Google's release manifest fixture, copied without
/// the download or any account state. Only [sha512] identifies the binary;
/// nothing here reads a user profile, a credential, or a live model.
abstract final class AbyssAgyOfficialBuild {
  static const version = '1.5.20';
  static const target = 'windows_amd64';
  static const url =
      'https://storage.googleapis.com/antigravity-public/antigravity-cli/'
      '1.5.20-6722198040346624/windows-x64/cli_windows_x64.exe';
  static const sha512 =
      '6211afaf34960ef8b25650297d160362e1cc3fdab13747f84da1c33f32869a44'
      '165666f3fdbf813dc11796fcb9bbe7f7c0eac43d1ccee535bce86b95d0ad3fc5';

  /// The manifest fields without the platform, as the official feed gives it.
  static const manifest = <String, Object?>{
    'version': version,
    'url': url,
    'sha512': sha512,
  };

  static const build = AgyBuild(
    version: version,
    target: target,
    url: url,
    sha512: sha512,
  );

  /// Accepts only the pinned 1.5.20 Windows x64 manifest.
  static void verifyManifest(Map<String, Object?> manifest) {
    final version = manifest['version'];
    final target = manifest['target'] ?? AbyssAgyOfficialBuild.target;
    final url = manifest['url'];
    final sha = manifest['sha512'];
    if (version != AbyssAgyOfficialBuild.version ||
        target != AbyssAgyOfficialBuild.target ||
        url != AbyssAgyOfficialBuild.url ||
        sha is! String ||
        sha.toLowerCase() != AbyssAgyOfficialBuild.sha512) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.manifestMismatch,
        'The manifest is not the pinned Antigravity 1.5.20 Windows x64 build',
      );
    }
  }
}

/// The minimal, parent-free environment every isolated Abyss `agy` runs with.
///
/// The team guard and the independent preview profile share this so neither
/// can drift into inheriting the user's PATH, proxies, API keys or profiles.
abstract final class AbyssAgyIsolation {
  /// The Windows directory used for the minimal PATH and `PowerShell`.
  static String systemRoot(Map<String, String> parentEnvironment) {
    for (final key in const ['SYSTEMROOT', 'SystemRoot', 'WINDIR']) {
      final value = parentEnvironment[key];
      if (value != null && value.trim().isNotEmpty) {
        return p.normalize(value.trim());
      }
    }
    return r'C:\Windows';
  }

  /// The real user home, used only to refuse dangerous roots.
  static String defaultHome(Map<String, String> parentEnvironment) {
    final home =
        parentEnvironment['USERPROFILE'] ?? parentEnvironment['HOME'] ?? '';
    return home.trim().isEmpty ? '' : p.normalize(p.absolute(home.trim()));
  }

  /// The parent's `PATH` (looked up case-insensitively: Windows has `Path`),
  /// with every directory of [required] appended when it is missing.
  ///
  /// Only the practical preview uses it, so stdio MCP servers and terminal
  /// tools (`git`, `node`, `uv`, ...) resolve. The guarded team runtime keeps
  /// the minimal PATH.
  static String mergedPath(
    Map<String, String> parentEnvironment,
    List<String> required,
  ) {
    String? parent;
    for (final entry in parentEnvironment.entries) {
      if (entry.key.toUpperCase() == 'PATH' && entry.value.trim().isNotEmpty) {
        parent = entry.value;
        break;
      }
    }
    final parts = <String>[
      if (parent != null)
        for (final part in parent.split(';'))
          if (part.trim().isNotEmpty) part,
    ];
    String norm(String path) => p.normalize(path).toLowerCase();
    final seen = {for (final part in parts) norm(part)};
    for (final dir in required) {
      if (seen.add(norm(dir))) parts.add(dir);
    }
    return parts.join(';');
  }

  /// The exact environment handed to an isolated `agy` process.
  ///
  /// Every item a child can discover about its user is redirected under the
  /// isolated root. No credential, proxy or key from [parentEnvironment] is
  /// copied, and `includeParentEnvironment` must stay false.
  static Map<String, String> environment({
    required Map<String, String> parentEnvironment,
    required String home,
    required String appDataDirectory,
    required String localAppDataDirectory,
    required String tempPath,
    bool inheritPath = false,
  }) {
    final systemRoot = AbyssAgyIsolation.systemRoot(parentEnvironment);
    final system32 = p.join(systemRoot, 'System32');
    final powerShellDir = p.join(system32, 'WindowsPowerShell', 'v1.0');
    String pick(String key, String fallback) {
      final value = parentEnvironment[key];
      return value == null || value.trim().isEmpty ? fallback : value;
    }

    return {
      'SYSTEMROOT': systemRoot,
      'WINDIR': pick('WINDIR', systemRoot),
      'SYSTEMDRIVE': pick('SYSTEMDRIVE', p.rootPrefix(systemRoot)),
      'COMSPEC': pick('COMSPEC', p.join(system32, 'cmd.exe')),
      'PATHEXT': pick('PATHEXT', '.COM;.EXE;.BAT;.CMD'),
      'OS': 'Windows_NT',
      'PROCESSOR_ARCHITECTURE': pick('PROCESSOR_ARCHITECTURE', 'AMD64'),
      'PATH': inheritPath
          ? mergedPath(parentEnvironment, [system32, powerShellDir])
          : '$system32;$powerShellDir',
      'HOME': home,
      'USERPROFILE': home,
      'APPDATA': appDataDirectory,
      'LOCALAPPDATA': localAppDataDirectory,
      'XDG_CONFIG_HOME': p.join(home, '.config'),
      'XDG_DATA_HOME': p.join(home, '.local', 'share'),
      'TEMP': tempPath,
      'TMP': tempPath,
      'TMPDIR': tempPath,
      // agy 1.5.20 recognizes "true", not "1". It must not replace the
      // pinned executable behind the host's integrity checks.
      'AGY_CLI_DISABLE_AUTO_UPDATE': 'true',
    };
  }
}

/// Why an Abyss guarded `agy` process was not prepared.
enum AbyssAgyGuardCode {
  unsupportedEdition,
  unsupportedPlatform,
  invalidIdentity,
  invalidEndpoint,
  invalidRoot,
  hostToolMissing,
  rootNotOwned,
  stateMissing,
  stateModified,
  binaryMissing,
  binaryModified,
  manifestMismatch,
  workspaceNotClean,
  launcherFailed,
}

/// A preparation or launch refusal. These are always fail-closed.
class AbyssAgyGuardException implements Exception {
  const AbyssAgyGuardException(this.code, this.message, {this.detail});

  final AbyssAgyGuardCode code;
  final String message;
  final String? detail;

  @override
  String toString() => detail == null
      ? 'AbyssAgyGuardException(${code.name}): $message'
      : 'AbyssAgyGuardException(${code.name}): $message\n$detail';
}

/// The canonical Antigravity MCP call and the one server the guard allows.
///
/// Audited 1.5.20 transcripts show every MCP call as the ACP tool
/// `call_mcp_tool`, whose args are exactly `ServerName`, `ToolName` and
/// `Arguments`. `ServerName` is `<plugin name>_<mcpServers key>`: the audited
/// plugin `abyss-route1-probe` with key `abyss_probe` produced
/// `abyss-route1-probe_abyss_probe`.
///
/// The hook allows only that canonical structure, that exact server, and the
/// [allowedToolNames]. Anything else is denied rather than widened. The
/// audited transcript never reports other spellings, so no fallback is
/// attempted.
class AbyssAgyProposalIdentity {
  const AbyssAgyProposalIdentity({
    required this.pluginName,
    required this.serverKey,
  });

  /// The canonical ACP tool name for an MCP call in 1.5.20.
  static const toolName = 'call_mcp_tool';

  /// The exact tools of the proposal MCP that may be called.
  static const allowedToolNames = <String>{
    'request_dispatch',
    'task_status',
    'list_members',
  };

  /// The installed plugin's name (`plugin.json`).
  final String pluginName;

  /// The key under `mcpServers` in the plugin's `mcp_config.json`.
  final String serverKey;

  /// The `ServerName` the hook allows: plugin name and key joined by `_`.
  String get serverName => '${pluginName}_$serverKey';

  static final _token = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$');

  void validate() {
    if (!_token.hasMatch(pluginName) ||
        !_token.hasMatch(serverKey) ||
        serverName.length > 128) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidIdentity,
        'The proposal MCP plugin and server key must be plain names',
      );
    }
  }

  Map<String, Object?> toJson() => {
    'pluginName': pluginName,
    'serverKey': serverKey,
    'serverName': serverName,
    'toolName': toolName,
    'allowedToolNames': allowedToolNames.toList()..sort(),
  };

  @override
  String toString() => 'AbyssAgyProposalIdentity($serverName)';
}

/// The host-owned MCP endpoint a predeclared plugin points at.
///
/// Auth is the audited 1.5.20 scheme: a loopback URL whose unguessable path is
/// the bearer secret the local host server checks. The prior evidence used a
/// 24-byte hex path; this guard accepts 32-128 URL-safe characters and rejects
/// any non-loopback host, userinfo, query, or fragment.
class AbyssAgyMcpEndpoint {
  AbyssAgyMcpEndpoint(Uri uri) : uri = _validated(uri);

  final Uri uri;

  static final _secret = RegExp(r'^[A-Za-z0-9_-]{32,128}$');
  static const _loopbackHosts = {'127.0.0.1', '::1', 'localhost'};

  static Uri _validated(Uri uri) {
    if (uri.scheme != 'http' ||
        !_loopbackHosts.contains(uri.host) ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.pathSegments.length != 1 ||
        !_secret.hasMatch(uri.pathSegments.single)) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidEndpoint,
        'The MCP endpoint must be an authenticated loopback http URL',
      );
    }
    return uri;
  }

  /// What is tracked in `guard.json`: no secret path, only a digest.
  Map<String, Object?> toTrackedJson() => {
    'scheme': uri.scheme,
    'host': uri.host,
    'port': uri.port,
    'urlSha256': sha256.convert(utf8.encode(uri.toString())).toString(),
  };

  @override
  String toString() => 'AbyssAgyMcpEndpoint(http://${uri.host}:${uri.port}/…)';
}

/// The predeclared MCP plugin files written under the guard root.
///
/// These are the exact files an audited plugin install consumed: `plugin.json`
/// plus `mcp_config.json` with one `mcpServers` entry whose `url` is the
/// authenticated endpoint. No agents, hooks, headers, or other tooling are
/// written here; the deny hook is separate and host-owned.
class AbyssAgyMcpPluginConfig {
  AbyssAgyMcpPluginConfig({required this.identity, required this.endpoint});

  final AbyssAgyProposalIdentity identity;
  final AbyssAgyMcpEndpoint endpoint;

  String get pluginJson =>
      jsonEncode({'name': identity.pluginName, 'version': '1.0.0'});

  String get mcpConfigJson => jsonEncode({
    'mcpServers': {
      identity.serverKey: {'url': endpoint.uri.toString()},
    },
  });
}

/// The exact, host-side `agy plugin` preparation steps for a predeclared MCP
/// plugin. Nothing here runs a process; a caller may execute these with the
/// isolated launch environment.
class AbyssAgyMcpInstallSteps {
  const AbyssAgyMcpInstallSteps({
    required this.executable,
    required this.pluginDirectory,
    required this.environment,
    required this.workingDirectory,
    required this.identity,
  });

  final String executable;
  final String pluginDirectory;
  final Map<String, String> environment;
  final String workingDirectory;
  final AbyssAgyProposalIdentity identity;

  List<String> get validateArguments => [
    'plugin',
    'validate',
    '--strict',
    pluginDirectory,
  ];
  List<String> get installArguments => ['plugin', 'install', pluginDirectory];
  List<String> get listArguments => ['plugin', 'list', '--json'];
  List<String> get uninstallArguments => [
    'plugin',
    'uninstall',
    identity.pluginName,
  ];

  /// The identity the hook allows once this plugin is installed.
  String get serverName => identity.serverName;

  Map<String, Object?> toJson() => {
    'executable': executable,
    'pluginDirectory': pluginDirectory,
    'workingDirectory': workingDirectory,
    'environment': environment,
    'validateArguments': validateArguments,
    'installArguments': installArguments,
    'listArguments': listArguments,
    'uninstallArguments': uninstallArguments,
    'serverName': serverName,
    'allowedToolNames': AbyssAgyProposalIdentity.allowedToolNames.toList()
      ..sort(),
  };
}

/// What the host-owned `PreToolUse` hook decided.
///
/// [reason] is a short local classification for tests and diagnostics; the
/// serialized hook answer always uses the one stable denial marker so an
/// attacker cannot probe which check failed.
class AbyssAgyHookResult {
  const AbyssAgyHookResult.allow() : allowed = true, reason = null;

  const AbyssAgyHookResult.deny(this.reason) : allowed = false;

  final bool allowed;
  final String? reason;

  Map<String, Object?> toJson() => allowed
      ? const {'decision': 'allow'}
      : const {'decision': 'deny', 'reason': AbyssAgyHookPolicy.denyReason};
}

/// A small, closed decision function mirroring the generated PowerShell hook.
///
/// It understands the audited 1.5.20 MCP shape exactly:
/// `{"toolCall": {"name": "call_mcp_tool", "args": {"ServerName": ...,
/// "ToolName": ..., "Arguments": {...}}}}`. It allows only that tool, exactly
/// those three args, the configured server name, and the three proposal tools.
/// Every other shape, tool, server, native dispatch tool, or parse failure is
/// denied. It does not read files, run commands, or call the network.
abstract final class AbyssAgyHookPolicy {
  static const maxInputBytes = 1024 * 1024;
  static const denyReason = 'ABYSS_AGY_GUARD_DENIED';
  static const allowJson = '{"decision":"allow"}';
  static const denyJson =
      '{"decision":"deny","reason":"ABYSS_AGY_GUARD_DENIED"}';

  static AbyssAgyHookResult evaluate(
    String rawInput, {
    required String allowedServerName,
  }) {
    if (allowedServerName.isEmpty || allowedServerName.length > 128) {
      return const AbyssAgyHookResult.deny('no allowed server');
    }
    if (rawInput.length > maxInputBytes) {
      return const AbyssAgyHookResult.deny('input too large');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rawInput);
    } on FormatException {
      return const AbyssAgyHookResult.deny('invalid json');
    }
    if (decoded is! Map) {
      return const AbyssAgyHookResult.deny('not an object');
    }
    final call = decoded['toolCall'];
    if (call is! Map) {
      return const AbyssAgyHookResult.deny('missing toolCall');
    }
    if (call['name'] != AbyssAgyProposalIdentity.toolName) {
      return const AbyssAgyHookResult.deny('not a canonical MCP call');
    }
    final args = call['args'];
    if (args is! Map || args.length != 3) {
      return const AbyssAgyHookResult.deny('unexpected MCP arguments');
    }
    for (final key in const ['ServerName', 'ToolName', 'Arguments']) {
      if (!args.containsKey(key)) {
        return const AbyssAgyHookResult.deny('missing MCP argument');
      }
    }
    if (args['ServerName'] != allowedServerName) {
      return const AbyssAgyHookResult.deny('server denied');
    }
    final tool = args['ToolName'];
    if (tool is! String ||
        !AbyssAgyProposalIdentity.allowedToolNames.contains(tool)) {
      return const AbyssAgyHookResult.deny('tool denied');
    }
    if (args['Arguments'] is! Map) {
      return const AbyssAgyHookResult.deny('arguments denied');
    }
    return const AbyssAgyHookResult.allow();
  }

  /// The exact, host-owned PowerShell hook written under the isolated home.
  ///
  /// Keep it free of external inputs other than the hook payload: it allows
  /// one literal canonical call shape and denies everything else, including
  /// errors. It fails closed if PowerShell parses the payload differently.
  static String scriptFor(String allowedServerName) {
    if (allowedServerName.isEmpty ||
        allowedServerName.length > 128 ||
        allowedServerName.contains("'") ||
        allowedServerName.contains('\n') ||
        allowedServerName.contains('\r')) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidIdentity,
        'The allowed server name is not a safe literal',
      );
    }
    final allowedTools =
        (AbyssAgyProposalIdentity.allowedToolNames.toList()..sort())
            .map((tool) => "'$tool'")
            .join(', ');
    return '''
\$ErrorActionPreference = 'Stop'
try {
  [Console]::InputEncoding = [System.Text.Encoding]::UTF8
  \$raw = [Console]::In.ReadToEnd()
  if (\$raw.Length -gt $maxInputBytes) { throw 'input too large' }
  \$message = \$raw | ConvertFrom-Json
  \$call = \$message.toolCall
  if (\$null -eq \$call) { throw 'missing toolCall' }
  if ([string]\$call.name -cne '${AbyssAgyProposalIdentity.toolName}') { throw 'not a canonical MCP call' }
  \$a = \$call.args
  if (\$null -eq \$a) { throw 'missing args' }
  \$keys = @(\$a.PSObject.Properties.Name)
  if (\$keys.Count -ne 3) { throw 'unexpected args' }
  foreach (\$k in @('ServerName', 'ToolName', 'Arguments')) {
    if (-not (\$keys -ccontains \$k)) { throw 'missing arg' }
  }
  if ([string]\$a.ServerName -cne '$allowedServerName') { throw 'server denied' }
  \$allowed = @($allowedTools)
  if (-not (\$allowed -ccontains [string]\$a.ToolName)) { throw 'tool denied' }
  if (\$a.Arguments -isnot [System.Management.Automation.PSCustomObject]) { throw 'arguments denied' }
  [Console]::Out.WriteLine('$allowJson')
} catch {
  [Console]::Out.WriteLine('$denyJson')
}
''';
  }

  /// The bounded official `hooks.json` entry for the generated script.
  static Map<String, Object?> hookConfig({
    required String powershellPath,
    required String scriptPath,
  }) {
    for (final path in [powershellPath, scriptPath]) {
      if (path.isEmpty || path.contains('"')) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.invalidRoot,
          'Hook paths must be plain absolute Windows paths',
        );
      }
    }
    return {
      'abyss-guard': {
        'PreToolUse': [
          {
            'matcher': '.*',
            'hooks': [
              {
                'type': 'command',
                'command':
                    '"$powershellPath" -NoLogo -NoProfile -NonInteractive '
                    '-File "$scriptPath"',
                'timeout': 5,
              },
            ],
          },
        ],
      },
    };
  }
}

/// The exact process specification produced by [AbyssAgyGuard.prepare].
///
/// It is data only: no process has been started, no model has run, and nothing
/// outside the host-owned root is touched. A caller that wires this passes
/// [workingDirectory] to `session/new` as well, so the real project is never
/// the process's or the session's working directory.
class AbyssAgyLaunchSpec {
  const AbyssAgyLaunchSpec({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
    required this.environment,
    required this.includeParentEnvironment,
    required this.geminiDirectory,
    required this.homeDirectory,
    required this.tempDirectory,
    required this.workspaceDirectory,
    required this.hooksConfigPath,
    required this.hookScriptPath,
    required this.proposalIdentity,
    required this.build,
    this.mcpPluginDirectory,
    this.mcpConfigPath,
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
  final String hooksConfigPath;
  final String hookScriptPath;
  final AbyssAgyProposalIdentity proposalIdentity;
  final AgyBuild build;

  /// Where the predeclared MCP plugin files are written, or null when this
  /// guard is prepared without an MCP endpoint.
  final String? mcpPluginDirectory;
  final String? mcpConfigPath;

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
    'hooksConfigPath': hooksConfigPath,
    'hookScriptPath': hookScriptPath,
    'proposal': proposalIdentity.toJson(),
    'mcpPluginDirectory': ?mcpPluginDirectory,
    'mcpConfigPath': ?mcpConfigPath,
    'version': build.version,
    'sha512': build.sha512,
  };
}

/// Starts a prepared guarded process once.
abstract interface class AbyssAgyProcessLauncher {
  Future<AcpTransport> start(AbyssAgyLaunchSpec spec);
}

/// The only launcher used in production: `agy acp` with the prepared clean
/// environment and isolated working directory.
///
/// It deliberately has no spare/warm process, no registry, no system-binary
/// lookup, and no updater.
class AbyssAgyAcpProcessLauncher implements AbyssAgyProcessLauncher {
  const AbyssAgyAcpProcessLauncher();

  @override
  Future<AcpTransport> start(AbyssAgyLaunchSpec spec) async {
    try {
      final process = await Process.start(
        spec.executable,
        spec.arguments,
        workingDirectory: spec.workingDirectory,
        environment: spec.environment,
        includeParentEnvironment: spec.includeParentEnvironment,
        runInShell: false,
      );
      return AcpProcessTransport(process);
    } on ProcessException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.launcherFailed,
        'Guarded Antigravity could not start',
        detail: error.message,
      );
    }
  }
}

/// A verified launch specification. [start] may be called once.
class AbyssAgyPrepared {
  AbyssAgyPrepared._(this.spec, this.mcpInstallSteps);

  final AbyssAgyLaunchSpec spec;

  /// Exact `agy plugin` steps for a predeclared MCP endpoint, or null when the
  /// guard was prepared without one. These are data; callers decide whether to
  /// execute them with [spec.environment] and [spec.workingDirectory].
  final AbyssAgyMcpInstallSteps? mcpInstallSteps;

  bool _started = false;

  Future<AcpTransport> start({AbyssAgyProcessLauncher? launcher}) {
    if (_started) {
      throw StateError('This guarded Antigravity process was already started');
    }
    _started = true;
    return (launcher ?? const AbyssAgyAcpProcessLauncher()).start(spec);
  }
}

/// Prepares one Abyss-only, Windows-only, guarded `agy` process.
///
/// The class is intentionally not wired to the product. `AppEdition.isAbyss`
/// and `Platform.isWindows` are required, and nothing here opens a product
/// provider or changes the default gate.
///
/// Preparation:
/// - creates a host-owned root (owned by `guard.json`) and an isolated home;
/// - verifies the staged `antigravity.exe` against the pinned official 1.5.20
///   SHA-512, or copies an explicitly supplied local build once;
/// - writes a bounded host-owned `PreToolUse` hook that allows only the exact
///   canonical `call_mcp_tool` shape for the configured server and its three
///   proposal tools, and denies everything else;
/// - optionally writes a predeclared MCP plugin (`plugin.json` and
///   `mcp_config.json`) pointing at a host-owned authenticated loopback
///   endpoint, and returns the exact `agy plugin` install steps;
/// - uses an empty host-owned workspace as the process's actual working
///   directory, never the real project;
/// - passes a minimal environment with `includeParentEnvironment: false`;
/// - has no system fallback, no warm process, no download, and no update.
class AbyssAgyGuard {
  AbyssAgyGuard({
    required String root,
    required String projectRoot,
    required this.proposalIdentity,
    this.mcpEndpoint,
    Map<String, String>? parentEnvironment,
    String? homeDirectory,
    String? powershellPath,
    AgyBuild? pinnedBuild,
    this.allowUnofficialBuild = false,
    bool? isAbyss,
    bool? isWindows,
  }) : root = p.normalize(p.absolute(root)),
       projectRoot = p.normalize(p.absolute(projectRoot)),
       parentEnvironment = Map.unmodifiable(
         parentEnvironment ?? Platform.environment,
       ),
       homeDirectory = homeDirectory == null
           ? _defaultHome(parentEnvironment ?? Platform.environment)
           : p.normalize(p.absolute(homeDirectory)),
       pinnedBuild = pinnedBuild ?? AbyssAgyOfficialBuild.build,
       _powershellOverride = powershellPath,
       _isAbyss = isAbyss ?? AppEdition.isAbyss,
       _isWindows = isWindows ?? Platform.isWindows;

  final String root;
  final String projectRoot;
  final AbyssAgyProposalIdentity proposalIdentity;

  /// The authenticated loopback endpoint of the predeclared MCP plugin, or
  /// null to prepare without MCP. The secret path is only written into the
  /// plugin config; `guard.json` tracks its digest, host and port.
  final AbyssAgyMcpEndpoint? mcpEndpoint;
  final Map<String, String> parentEnvironment;
  final String homeDirectory;
  final AgyBuild pinnedBuild;

  /// Under test only: accept a pinnedBuild other than the official 1.5.20
  /// manifest. Production leaves this false.
  final bool allowUnofficialBuild;
  final String? _powershellOverride;
  final bool _isAbyss;
  final bool _isWindows;

  static const _format = 1;
  static const _maxStateBytes = 64 * 1024;
  static const _hookScriptName = 'abyss-agy-guard-hook.ps1';
  static const _hooksConfigName = 'hooks.json';
  static const _guardManifestName = 'guard.json';
  static const _officialDownloadsPrefix =
      'https://storage.googleapis.com/antigravity-public/antigravity-cli/';

  /// The host-owned directory Abyss should use under [dataDirectory].
  static String defaultRoot(String dataDirectory) =>
      p.join(dataDirectory, 'antigravity', 'abyss-guard');

  String get home => p.join(root, 'home');
  String get geminiDirectory => p.join(home, '.gemini');
  String get configDirectory => p.join(geminiDirectory, 'config');
  String get hooksConfigPath => p.join(configDirectory, _hooksConfigName);
  String get hookScriptPath => p.join(configDirectory, _hookScriptName);
  String get appDataDirectory => p.join(home, 'AppData', 'Roaming');
  String get localAppDataDirectory => p.join(home, 'AppData', 'Local');
  String get workspacePath => p.join(root, 'workspace');
  String get tempPath => p.join(root, 'tmp');
  String get pluginDirectory => p.join(root, 'plugin');
  String get pluginJsonPath => p.join(pluginDirectory, 'plugin.json');
  String get mcpConfigPath => p.join(pluginDirectory, 'mcp_config.json');
  String get executablePath =>
      p.join(root, 'bin', pinnedBuild.version, 'antigravity.exe');
  String get guardManifestPath => p.join(root, _guardManifestName);

  String get powershellPath =>
      _powershellOverride ??
      p.join(
        _systemRoot,
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      );

  String get _systemRoot => AbyssAgyIsolation.systemRoot(parentEnvironment);

  /// Verifies the guard-owned state and returns a specification. It never
  /// starts `agy`; [AbyssAgyPrepared.start] does that explicitly.
  Future<AbyssAgyPrepared> prepare({File? binarySource}) async {
    if (!_isAbyss) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.unsupportedEdition,
        'Guarded Antigravity is only available in Abyss',
      );
    }
    if (!_isWindows) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.unsupportedPlatform,
        'Guarded Antigravity is only available on Windows',
      );
    }
    proposalIdentity.validate();
    _checkPinnedBuild();
    _checkRoots();
    _checkHostTool();

    final expected = _expectedState();
    final owned = await _rootIsOwned();
    if (!owned) {
      if (binarySource == null) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.binaryMissing,
          'No verified Antigravity 1.5.20 Windows build is available. '
          'Pass an explicitly verified binarySource to prepare a new root.',
        );
      }
      await _checkSourceBinary(binarySource);
      await _createFresh(expected, binarySource);
    } else {
      if (binarySource != null) {
        throw const AbyssAgyGuardException(
          AbyssAgyGuardCode.stateModified,
          'binarySource is only accepted while creating a new guard root',
        );
      }
      await _verifyExisting(expected);
    }

    final spec = AbyssAgyLaunchSpec(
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
      workingDirectory: workspacePath,
      environment: Map.unmodifiable(_environment()),
      includeParentEnvironment: false,
      geminiDirectory: geminiDirectory,
      homeDirectory: home,
      tempDirectory: tempPath,
      workspaceDirectory: workspacePath,
      hooksConfigPath: hooksConfigPath,
      hookScriptPath: hookScriptPath,
      proposalIdentity: proposalIdentity,
      build: pinnedBuild,
      mcpPluginDirectory: mcpEndpoint == null ? null : pluginDirectory,
      mcpConfigPath: mcpEndpoint == null ? null : mcpConfigPath,
    );
    return AbyssAgyPrepared._(
      spec,
      mcpEndpoint == null
          ? null
          : AbyssAgyMcpInstallSteps(
              executable: spec.executable,
              pluginDirectory: pluginDirectory,
              environment: spec.environment,
              workingDirectory: spec.workspaceDirectory,
              identity: proposalIdentity,
            ),
    );
  }

  void _checkPinnedBuild() {
    if (!allowUnofficialBuild && pinnedBuild != AbyssAgyOfficialBuild.build) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.manifestMismatch,
        'Only the pinned official Antigravity 1.5.20 build may be prepared',
      );
    }
    if (pinnedBuild.version != AbyssAgyOfficialBuild.version ||
        pinnedBuild.target != AbyssAgyOfficialBuild.target ||
        !pinnedBuild.url.startsWith(_officialDownloadsPrefix) ||
        !RegExp(r'^[a-fA-F0-9]{128}$').hasMatch(pinnedBuild.sha512)) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.manifestMismatch,
        'The pinned Antigravity build is not the official 1.5.20 Windows x64 '
        'manifest',
      );
    }
  }

  void _checkRoots() {
    final r = _realOrSelf(root);
    final project = _realOrSelf(projectRoot);
    if (p.equals(r, project) ||
        p.isWithin(r, project) ||
        p.isWithin(project, r)) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidRoot,
        'The guard root must be separate from the real project',
      );
    }
    if (homeDirectory.isEmpty) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidRoot,
        'The real user home is unknown, so isolation cannot be proven',
      );
    }
    final homePath = _realOrSelf(homeDirectory);
    if (p.equals(r, homePath) || p.isWithin(r, homePath)) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidRoot,
        'The guard root must not be the user home or contain it',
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
          'The guard root must not be inside a real Antigravity or app profile',
        );
      }
    }
  }

  void _checkHostTool() {
    if (FileSystemEntity.typeSync(powershellPath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.hostToolMissing,
        'The host PowerShell needed by the PreToolUse hook is missing',
        detail: powershellPath,
      );
    }
  }

  Future<bool> _rootIsOwned() async {
    final type = FileSystemEntity.typeSync(root, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.directory) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.invalidRoot,
        'The guard root is not a plain directory',
      );
    }
    final entries = await Directory(root).list(followLinks: false).toList();
    if (entries.isEmpty) return false;
    if (FileSystemEntity.typeSync(guardManifestPath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.rootNotOwned,
        'The guard root already has contents but no guard.json ownership file',
      );
    }
    return true;
  }

  _GuardState _expectedState() {
    final script = AbyssAgyHookPolicy.scriptFor(proposalIdentity.serverName);
    final config = AbyssAgyHookPolicy.hookConfig(
      powershellPath: powershellPath,
      scriptPath: hookScriptPath,
    );
    final configText = jsonEncode(config);
    final endpoint = mcpEndpoint;
    final plugin = endpoint == null
        ? null
        : AbyssAgyMcpPluginConfig(
            identity: proposalIdentity,
            endpoint: endpoint,
          );
    final manifest = <String, Object?>{
      'format': _format,
      'edition': 'Abyss',
      'version': pinnedBuild.version,
      'target': pinnedBuild.target,
      'url': pinnedBuild.url,
      'sha512': pinnedBuild.sha512.toLowerCase(),
      'binary': _relative(executablePath),
      'home': _relative(home),
      'geminiDir': _relative(geminiDirectory),
      'workspace': _relative(workspacePath),
      'temp': _relative(tempPath),
      'hooks': {
        'path': _relative(hooksConfigPath),
        'sha256': _sha256(configText),
      },
      'hookScript': {
        'path': _relative(hookScriptPath),
        'sha256': _sha256(script),
      },
      'proposal': proposalIdentity.toJson(),
      if (plugin != null)
        'mcp': {
          'plugin': _relative(pluginDirectory),
          'pluginJsonSha256': _sha256(plugin.pluginJson),
          'configSha256': _sha256(plugin.mcpConfigJson),
          'endpoint': endpoint!.toTrackedJson(),
        },
    };
    return _GuardState(
      script: script,
      configText: configText,
      manifestText: jsonEncode(manifest),
      pluginJsonText: plugin?.pluginJson,
      mcpConfigText: plugin?.mcpConfigJson,
    );
  }

  Future<void> _createFresh(_GuardState expected, File source) async {
    try {
      await Directory(root).create(recursive: true);
      await Directory(p.dirname(executablePath)).create(recursive: true);
      await Directory(configDirectory).create(recursive: true);
      await Directory(workspacePath).create(recursive: true);
      await Directory(tempPath).create(recursive: true);
      await Directory(appDataDirectory).create(recursive: true);
      await Directory(localAppDataDirectory).create(recursive: true);
      await File(hookScriptPath).writeAsString(expected.script, flush: true);
      await File(hooksConfigPath)
          .writeAsString(expected.configText, flush: true);
      if (expected.pluginJsonText case final pluginJson?) {
        await Directory(pluginDirectory).create(recursive: true);
        await File(pluginJsonPath).writeAsString(pluginJson, flush: true);
        await File(mcpConfigPath)
            .writeAsString(expected.mcpConfigText!, flush: true);
      }
      await File(guardManifestPath)
          .writeAsString(expected.manifestText, flush: true);
      await _copyVerifiedSource(source);
    } on AbyssAgyGuardException {
      rethrow;
    } on FileSystemException catch (error) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'The guarded Antigravity directory could not be created',
        detail: error.message,
      );
    }
    await _verifyExisting(expected);
  }

  Future<void> _copyVerifiedSource(File source) async {
    final target = File(executablePath);
    if (target.existsSync()) {
      await _verifyBinary(target, missing: AbyssAgyGuardCode.stateMissing);
      return;
    }
    final part = File('$executablePath.part');
    if (part.existsSync()) await part.delete();
    try {
      await source.copy(part.path);
      await _verifyBinary(part, missing: AbyssAgyGuardCode.binaryMissing);
      await part.rename(executablePath);
    } on Object {
      if (part.existsSync()) {
        await part.delete().catchError((_) => part);
      }
      rethrow;
    }
  }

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
      digest = '${await sha512.bind(source.openRead()).first}'.toLowerCase();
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

  Future<void> _verifyExisting(_GuardState expected) async {
    await _verifyTextFile(
      guardManifestPath,
      expected.manifestText,
      missing: AbyssAgyGuardCode.stateMissing,
    );
    await _verifyTextFile(
      hooksConfigPath,
      expected.configText,
      missing: AbyssAgyGuardCode.stateMissing,
    );
    await _verifyTextFile(
      hookScriptPath,
      expected.script,
      missing: AbyssAgyGuardCode.stateMissing,
    );
    await _verifyOnlyEntries(Directory(root), {
      'guard.json',
      'bin',
      'home',
      'workspace',
      'tmp',
      if (expected.pluginJsonText != null) 'plugin',
    }, missing: AbyssAgyGuardCode.rootNotOwned);
    await _verifyBinary(
      File(executablePath),
      missing: AbyssAgyGuardCode.stateMissing,
    );
    await _verifyOnlyEntries(Directory(p.dirname(executablePath)), const {
      'antigravity.exe',
    }, missing: AbyssAgyGuardCode.stateMissing);
    await _verifyOnlyEntries(
      Directory(configDirectory),
      const {_hooksConfigName, _hookScriptName},
      missing: AbyssAgyGuardCode.stateMissing,
      optional: expected.pluginJsonText == null
          ? const {}
          : const {
              'import_manifest.json',
              'plugins',
              '.migrated',
              'config.json',
              'mcp_config.json',
              'projects',
            },
    );
    if (expected.pluginJsonText case final pluginJson?) {
      await _verifyGeneratedConfig();
      final installed = p.join(configDirectory, 'plugins');
      if (await FileSystemEntity.type(installed, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await _verifyOnlyEntries(Directory(installed), {
          proposalIdentity.pluginName,
        }, missing: AbyssAgyGuardCode.stateMissing);
        final copy = p.join(installed, proposalIdentity.pluginName);
        await _verifyOnlyEntries(Directory(copy), const {
          'plugin.json',
          'mcp_config.json',
        }, missing: AbyssAgyGuardCode.stateMissing);
        await _verifyTextFile(
          p.join(copy, 'plugin.json'),
          pluginJson,
          missing: AbyssAgyGuardCode.stateMissing,
        );
        await _verifyTextFile(
          p.join(copy, 'mcp_config.json'),
          expected.mcpConfigText!,
          missing: AbyssAgyGuardCode.stateMissing,
        );
      }
      await _verifyOnlyEntries(Directory(pluginDirectory), const {
        'plugin.json',
        'mcp_config.json',
      }, missing: AbyssAgyGuardCode.stateMissing);
      await _verifyTextFile(
        pluginJsonPath,
        pluginJson,
        missing: AbyssAgyGuardCode.stateMissing,
      );
      await _verifyTextFile(
        mcpConfigPath,
        expected.mcpConfigText!,
        missing: AbyssAgyGuardCode.stateMissing,
      );
    } else if (FileSystemEntity.typeSync(pluginDirectory, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A predeclared MCP plugin exists but this guard was prepared without '
        'an endpoint',
      );
    }
    await _verifyCustomizationRoots();
    await _verifyEmptyWorkspace();
  }

  Future<void> _verifyCustomizationRoots() async {
    // Only inspect layout and path types. Account state stays opaque to Abyss.
    await _verifyOnlyEntries(Directory(home), const {
      '.gemini',
      'AppData',
    }, missing: AbyssAgyGuardCode.stateMissing);
    await _verifyOnlyEntries(
      Directory(geminiDirectory),
      const {'config'},
      missing: AbyssAgyGuardCode.stateMissing,
      optional: const {'antigravity-cli'},
    );
    await _verifyOnlyEntries(Directory(p.join(home, 'AppData')), const {
      'Roaming',
      'Local',
    }, missing: AbyssAgyGuardCode.stateMissing);
    final cli = Directory(p.join(geminiDirectory, 'antigravity-cli'));
    if (await FileSystemEntity.type(cli.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      await _verifyOnlyEntries(
        cli,
        const {},
        missing: AbyssAgyGuardCode.stateMissing,
        optional: const {
          'annotations',
          'brain',
          'builtin',
          'cache',
          'conversation_summaries.db',
          'conversation_summaries.db-shm',
          'conversation_summaries.db-wal',
          'conversations',
          'crashes',
          'implicit',
          'installation_id',
          'jetbox_summaries_proto.pb',
          'jetski_state.pbtxt',
          'log',
          'mcp',
          'plugin_data',
        },
      );
    }
    final projects = Directory(p.join(configDirectory, 'projects'));
    if (await FileSystemEntity.type(projects.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      await _verifyOnlyEntries(
        projects,
        const {},
        missing: AbyssAgyGuardCode.stateMissing,
      );
    }
  }

  // agy 1.5.20 creates these global config entries on its first ACP start.
  // Permit only the observed empty files and the known plugin registry shape;
  // this is not a general allowance for arbitrary agy settings or servers.
  Future<void> _verifyGeneratedConfig() async {
    const invalid = AbyssAgyGuardException(
      AbyssAgyGuardCode.stateModified,
      'Unexpected generated ACP configuration',
    );
    for (final name in ['.migrated', 'mcp_config.json']) {
      final path = p.join(configDirectory, name);
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.file || await File(path).length() != 0) {
        throw invalid;
      }
      await _ensureWithinRoot(path);
    }
    final path = p.join(configDirectory, 'config.json');
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file ||
        await File(path).length() > _maxStateBytes) {
      throw invalid;
    }
    await _ensureWithinRoot(path);
    final Object? data;
    try {
      data = jsonDecode(await File(path).readAsString());
    } on FormatException {
      throw invalid;
    }
    if (data is! Map || data.length != 1 || data['plugins'] is! Map) {
      throw invalid;
    }
    final plugins = data['plugins'] as Map;
    if (plugins[proposalIdentity.pluginName] case {'enabled': true}) {
      for (final entry in plugins.entries) {
        // This default is registered by the pinned agy build. Its action
        // remains blocked by the primary host transport and deny hook.
        if (entry.key != proposalIdentity.pluginName && entry.key != 'swarm' ||
            entry.value is! Map ||
            (entry.value as Map).length != 1 ||
            (entry.value as Map)['enabled'] is! bool) {
          throw invalid;
        }
      }
      return;
    }
    throw invalid;
  }

  Future<void> _verifyTextFile(
    String path,
    String expected, {
    required AbyssAgyGuardCode missing,
  }) async {
    if (expected.length > _maxStateBytes) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A guard-owned file is larger than the guard allows',
        detail: path,
      );
    }
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw AbyssAgyGuardException(
        missing,
        'A guard-owned file is missing',
        detail: path,
      );
    }
    if (type != FileSystemEntityType.file) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A guard-owned file is not a regular file',
        detail: path,
      );
    }
    await _ensureWithinRoot(path);
    final file = File(path);
    if (await file.length() != expected.length) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A guard-owned file was modified',
        detail: path,
      );
    }
    if (await file.readAsString() != expected) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A guard-owned file was modified',
        detail: path,
      );
    }
  }

  Future<void> _verifyOnlyEntries(
    Directory directory,
    Set<String> allowed, {
    required AbyssAgyGuardCode missing,
    Set<String> optional = const {},
  }) async {
    final type = FileSystemEntity.typeSync(directory.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw AbyssAgyGuardException(
        missing,
        'A guard-owned directory is missing',
        detail: directory.path,
      );
    }
    if (type != FileSystemEntityType.directory) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A guard-owned path is not a plain directory',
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
          'A guard-owned directory contains a link',
          detail: entity.path,
        );
      }
      names.add(p.basename(entity.path));
    }
    if (!allowed.every(names.contains) ||
        names.any(
          (name) => !allowed.contains(name) && !optional.contains(name),
        )) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A guard-owned directory has unexpected or missing entries',
        detail: directory.path,
      );
    }
  }

  Future<void> _verifyEmptyWorkspace() async {
    final type = FileSystemEntity.typeSync(workspacePath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.stateMissing,
        'The isolated workspace is missing',
      );
    }
    if (type != FileSystemEntityType.directory) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'The isolated workspace is not a plain directory',
      );
    }
    await _ensureWithinRoot(workspacePath);
    final entries = await Directory(workspacePath)
        .list(followLinks: false)
        .isEmpty;
    if (!entries) {
      throw const AbyssAgyGuardException(
        AbyssAgyGuardCode.workspaceNotClean,
        'The isolated workspace is not empty; use a fresh guard root',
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
      digest = '${await sha512.bind(file.openRead()).first}'.toLowerCase();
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
        'A guard-owned path could not be resolved',
        detail: error.message,
      );
    }
    if (!p.equals(real, rootReal) && !p.isWithin(rootReal, real)) {
      throw AbyssAgyGuardException(
        AbyssAgyGuardCode.stateModified,
        'A guard-owned path resolves outside the guard root',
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

  static String _sha256(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  static String _realOrSelf(String path) {
    try {
      return Directory(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return p.normalize(p.absolute(path));
    }
  }

  static String _defaultHome(Map<String, String> environment) =>
      AbyssAgyIsolation.defaultHome(environment);
}

class _GuardState {
  const _GuardState({
    required this.script,
    required this.configText,
    required this.manifestText,
    this.pluginJsonText,
    this.mcpConfigText,
  });

  final String script;
  final String configText;
  final String manifestText;
  final String? pluginJsonText;
  final String? mcpConfigText;
}
