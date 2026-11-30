// Standalone Abyss developer login/provision harness.
//
// Scope, deliberately narrow:
// - provisions one dedicated AbyssAgyGuard root and one tracked, deny-only
//   team MCP endpoint (the host approval bridge is implemented elsewhere);
// - `login` is explicit opt-in (`--oauth`), calls only the official ACP
//   `authenticate` method and prints a browser notice first; the harness
//   never opens a browser itself;
// - `prompt` is refused: model prompts are a separate action, not part of
//   this harness;
// - nothing here reads, copies, prints or exports an account credential.
//
// Flutter libraries are imported through AbyssPreparedAgyRuntime, so the CLI
// runs under the Flutter test runner:
//
//   $env:ABYSS_HARNESS_ARGS='provision --root <DIR> --project <DIR> --agy <EXE>'
//   flutter test tool/abyss_developer_harness.dart --dart-define=APP_EDITION=Abyss
//
// The same command string may be passed as
// `--dart-define=ABYSS_HARNESS_ARGS=...`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_guarded_acp_transport.dart';
import 'package:baocode/platform/data_dir.dart' show writeFileAtomically;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The predeclared plugin identity this harness provisions.
const abyssHarnessPluginName = 'abyss-dev-harness';
const abyssHarnessServerKey = 'team';
const abyssHarnessIdentity = AbyssAgyProposalIdentity(
  pluginName: abyssHarnessPluginName,
  serverKey: abyssHarnessServerKey,
);

/// This harness never sends model prompts. A future prompt action must be a
/// separate, explicitly requested command.
const abyssHarnessSupportsModelPrompts = false;

typedef AbyssHarnessGuardFactory = AbyssAgyGuard Function({
  required String root,
  required String projectRoot,
  required AbyssAgyProposalIdentity proposalIdentity,
  required AbyssAgyMcpEndpoint mcpEndpoint,
});

typedef AbyssHarnessRuntimeFactory = AbyssPreparedAgyRuntime Function(
  AbyssAgyGuard guard,
);

typedef AbyssHarnessEndpointStarter = Future<acp.McpEndpoint> Function(
  acp.McpHandler handle, {
  Uri? retainedEndpoint,
});

typedef AbyssHarnessPluginResult = ({
  int exitCode,
  String stdout,
  String stderr,
});

typedef AbyssHarnessPluginRunner = Future<AbyssHarnessPluginResult> Function({
  required String executable,
  required List<String> arguments,
  required Map<String, String> environment,
  required String workingDirectory,
  required Duration timeout,
});

final class AbyssHarnessDependencies {
  const AbyssHarnessDependencies({
    this.guardFactory,
    this.runtimeFactory,
    this.endpointStarter,
    this.pluginRunner,
    this.initializeTimeout = const Duration(seconds: 60),
    this.oauthTimeout = const Duration(minutes: 10),
    this.pluginStepTimeout = const Duration(seconds: 30),
  });

  final AbyssHarnessGuardFactory? guardFactory;
  final AbyssHarnessRuntimeFactory? runtimeFactory;
  final AbyssHarnessEndpointStarter? endpointStarter;
  final AbyssHarnessPluginRunner? pluginRunner;
  final Duration initializeTimeout;
  final Duration oauthTimeout;
  final Duration pluginStepTimeout;
}

class AbyssHarnessException implements Exception {
  const AbyssHarnessException(this.message, {this.exitCode = 1, this.detail});

  final String message;
  final int exitCode;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message\n$detail';
}

/// The endpoint this harness tracks for the guarded runtime.
///
/// [endpointUrl] is a loopback capability, not an account credential. Only
/// [endpointTracked] (host, port and URL digest) is written to guard.json by
/// AbyssAgyGuard; the full URL stays in this harness's own state file.
final class AbyssHarnessState {
  const AbyssHarnessState({
    required this.root,
    required this.project,
    required this.endpointUrl,
    required this.agyVersion,
    required this.phase,
    required this.provisionedAt,
    required this.updatedAt,
  });

  static const format = 1;

  final String root;
  final String project;
  final String endpointUrl;
  final String agyVersion;

  /// `provisioned` or `authenticated`. Never inferred from a credential file.
  final String phase;
  final String provisionedAt;
  final String updatedAt;

  AbyssAgyProposalIdentity get identity => abyssHarnessIdentity;
  String get serverName => abyssHarnessIdentity.serverName;
  AbyssAgyMcpEndpoint get endpoint =>
      AbyssAgyMcpEndpoint(Uri.parse(endpointUrl));

  AbyssHarnessState copyWith({String? phase, String? updatedAt}) =>
      AbyssHarnessState(
        root: root,
        project: project,
        endpointUrl: endpointUrl,
        agyVersion: agyVersion,
        phase: phase ?? this.phase,
        provisionedAt: provisionedAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toJson() => {
    'format': format,
    'edition': 'Abyss',
    'root': root,
    'project': project,
    'pluginName': identity.pluginName,
    'serverKey': identity.serverKey,
    'serverName': serverName,
    'endpointUrl': endpointUrl,
    'endpointTracked': endpoint.toTrackedJson(),
    'agyVersion': agyVersion,
    'phase': phase,
    'provisionedAt': provisionedAt,
    'updatedAt': updatedAt,
  };

  static AbyssHarnessState fromJson(Map<String, Object?> json) {
    if (json['format'] != format || json['edition'] != 'Abyss') {
      throw const AbyssHarnessException('This is not an Abyss harness state');
    }
    final root = json['root'];
    final project = json['project'];
    final endpointUrl = json['endpointUrl'];
    final agyVersion = json['agyVersion'];
    final phase = json['phase'];
    final provisionedAt = json['provisionedAt'];
    final updatedAt = json['updatedAt'];
    if (json['pluginName'] != abyssHarnessPluginName ||
        json['serverKey'] != abyssHarnessServerKey ||
        json['serverName'] != abyssHarnessIdentity.serverName) {
      throw const AbyssHarnessException(
        'The harness state names a different plugin identity',
      );
    }
    if (root is! String ||
        project is! String ||
        endpointUrl is! String ||
        agyVersion is! String ||
        phase is! String ||
        provisionedAt is! String ||
        updatedAt is! String ||
        (phase != 'provisioned' && phase != 'authenticated')) {
      throw const AbyssHarnessException('The harness state is incomplete');
    }
    final state = AbyssHarnessState(
      root: root,
      project: project,
      endpointUrl: endpointUrl,
      agyVersion: agyVersion,
      phase: phase,
      provisionedAt: provisionedAt,
      updatedAt: updatedAt,
    );
    final tracked = state.endpoint.toTrackedJson();
    final saved = json['endpointTracked'];
    if (saved is! Map ||
        saved['scheme'] != tracked['scheme'] ||
        saved['host'] != tracked['host'] ||
        saved['port'] != tracked['port'] ||
        saved['urlSha256'] != tracked['urlSha256']) {
      throw const AbyssHarnessException(
        'The tracked MCP endpoint digest does not match its URL',
      );
    }
    return state;
  }
}

final class AbyssHarnessProvisionResult {
  const AbyssHarnessProvisionResult({
    required this.state,
    required this.statePath,
    required this.pluginCommands,
  });

  final AbyssHarnessState state;
  final String statePath;
  final List<String> pluginCommands;
}

final class AbyssHarnessStatus {
  const AbyssHarnessStatus({
    required this.state,
    required this.guardManifestPath,
    required this.guardHome,
    required this.workspace,
    required this.verified,
  });

  final AbyssHarnessState state;
  final String guardManifestPath;
  final String guardHome;
  final String workspace;
  final bool verified;
}

final class AbyssHarnessLoginResult {
  const AbyssHarnessLoginResult({
    required this.state,
    required this.authenticated,
    required this.browserNoticePrinted,
    required this.browserOpenedByHarness,
    required this.modelPromptSent,
  });

  final AbyssHarnessState state;
  final bool authenticated;
  final bool browserNoticePrinted;
  final bool browserOpenedByHarness;
  final bool modelPromptSent;
}

String abyssHarnessDefaultStatePath(String root) {
  final absolute = p.normalize(p.absolute(root));
  return p.join(
    p.dirname(absolute),
    '${p.basename(absolute)}.abyss-harness.json',
  );
}

/// The deny-only team MCP surface served by the tracked endpoint.
///
/// It advertises exactly the proposal tools the guard allows but has no host
/// turn, approval bridge or executor: every `tools/call` is refused. The
/// desktop kernel approval bridge is intentionally not implemented here.
Future<Map<String, Object?>?> abyssDeveloperHarnessMcpHandler(
  Map<String, Object?> message,
) async {
  final id = message['id'];
  final method = message['method'];
  if (id == null) return null;
  switch (method) {
    case 'initialize':
      return {
        'jsonrpc': '2.0',
        'id': id,
        'result': {
          'protocolVersion': '2025-03-26',
          'capabilities': {'tools': <String, Object?>{}},
          'serverInfo': {'name': 'abyss-dev-harness', 'version': '1'},
        },
      };
    case 'ping':
      return {'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}};
    case 'tools/list':
      return {
        'jsonrpc': '2.0',
        'id': id,
        'result': {
          'tools': [
            {
              'name': 'request_dispatch',
              'description':
                  'Refused by this harness: no Abyss approval bridge is '
                  'attached in login/provision mode.',
              'inputSchema': const {
                'type': 'object',
                'properties': {
                  'description': {'type': 'string', 'maxLength': 300},
                  'prompt': {'type': 'string', 'maxLength': 16000},
                  'member_id': {'type': 'string', 'maxLength': 128},
                },
                'required': ['description', 'prompt'],
                'additionalProperties': false,
              },
            },
            {
              'name': 'task_status',
              'description':
                  'Refused by this harness: no task ledger is attached.',
              'inputSchema': const {
                'type': 'object',
                'properties': {
                  'task_id': {'type': 'string', 'maxLength': 128},
                },
                'required': ['task_id'],
                'additionalProperties': false,
              },
            },
            {
              'name': 'list_members',
              'description':
                  'Refused by this harness: no Abyss conversation is attached.',
              'inputSchema': const {
                'type': 'object',
                'properties': <String, Object>{},
                'additionalProperties': false,
              },
            },
          ],
        },
      };
    case 'tools/call':
      return {
        'jsonrpc': '2.0',
        'id': id,
        'error': {
          'code': -32000,
          'message': 'No active Abyss conversation turn',
        },
      };
    default:
      return {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': -32601, 'message': 'Method not found'},
      };
  }
}

/// Creates or verifies the dedicated guard root, installs the predeclared
/// plugin with the official `agy plugin` commands, and records the tracked
/// endpoint in [statePath]. No ACP process is started and no network is used
/// (the MCP endpoint is loopback only).
Future<AbyssHarnessProvisionResult> provisionAbyssHarness({
  required String root,
  required String project,
  required File binarySource,
  String? statePath,
  AbyssHarnessDependencies dependencies = const AbyssHarnessDependencies(),
  void Function(String message)? log,
}) async {
  final rootPath = p.normalize(p.absolute(root));
  final projectPath = p.normalize(p.absolute(project));
  final stateFile = p.normalize(
    p.absolute(statePath ?? abyssHarnessDefaultStatePath(rootPath)),
  );
  _checkStatePathOutsideRoot(rootPath, stateFile);

  acp.McpEndpoint? endpoint;
  try {
    endpoint = await dependencies.startEndpoint(
      abyssDeveloperHarnessMcpHandler,
    );
    final guard = dependencies.guardFor(
      root: rootPath,
      projectRoot: projectPath,
      mcpEndpoint: AbyssAgyMcpEndpoint(endpoint.url),
    );
    final prepared = await guard.prepare(binarySource: binarySource);
    final steps = prepared.mcpInstallSteps;
    if (steps == null) {
      throw const AbyssHarnessException(
        'The guard was prepared without the tracked MCP plugin',
      );
    }
    final commands = <String>[];
    Future<String> runStep(String label, List<String> arguments) async {
      final result = await dependencies.runPluginStep(
        executable: steps.executable,
        arguments: arguments,
        environment: steps.environment,
        workingDirectory: steps.workingDirectory,
        timeout: dependencies.pluginStepTimeout,
      );
      commands.add([steps.executable, ...arguments].join(' '));
      if (result.exitCode != 0) {
        throw AbyssHarnessException(
          'The official plugin $label step failed with exit ${result.exitCode}',
        );
      }
      return result.stdout;
    }

    await runStep('validate', steps.validateArguments);
    await runStep('install', steps.installArguments);
    final listed = await runStep('list', steps.listArguments);
    if (!listed.contains('"${steps.identity.pluginName}"')) {
      throw const AbyssHarnessException(
        'The prepared team MCP plugin is not registered in the guarded home',
      );
    }

    final now = DateTime.now().toUtc().toIso8601String();
    final state = AbyssHarnessState(
      root: rootPath,
      project: projectPath,
      endpointUrl: endpoint.url.toString(),
      agyVersion: AbyssAgyOfficialBuild.version,
      phase: 'provisioned',
      provisionedAt: now,
      updatedAt: now,
    );
    await _writeState(stateFile, state);
    log?.call(
      'PROVISIONED root=${guard.root} '
      'server=${guard.proposalIdentity.serverName} '
      'endpoint=${guard.mcpEndpoint} '
      'endpointSha256=${state.endpoint.toTrackedJson()['urlSha256']} '
      'state=$stateFile',
    );
    return AbyssHarnessProvisionResult(
      state: state,
      statePath: stateFile,
      pluginCommands: List.unmodifiable(commands),
    );
  } finally {
    await endpoint?.close();
  }
}

/// Locally re-verifies the recorded guard root and its tracked endpoint.
/// Starts no process and performs no network request.
Future<AbyssHarnessStatus> readAbyssHarnessStatus({
  required AbyssHarnessState state,
  AbyssHarnessDependencies dependencies = const AbyssHarnessDependencies(),
  void Function(String message)? log,
}) async {
  final guard = dependencies.guardFor(
    root: state.root,
    projectRoot: state.project,
    mcpEndpoint: state.endpoint,
  );
  await guard.prepare();
  log?.call(
    'VERIFIED root=${guard.root} '
    'server=${guard.proposalIdentity.serverName} '
    'endpoint=${guard.mcpEndpoint} '
    'phase=${state.phase} '
    'guard=${guard.guardManifestPath}',
  );
  return AbyssHarnessStatus(
    state: state,
    guardManifestPath: guard.guardManifestPath,
    guardHome: guard.home,
    workspace: guard.workspacePath,
    verified: true,
  );
}

/// Explicit opt-in OAuth login over the official ACP `authenticate` method.
///
/// This starts the guarded `agy acp` process (through
/// [AbyssPreparedAgyRuntime]), initializes ACP, prints the browser notice and
/// sends `authenticate` with `oauth-personal` only. It never opens a browser
/// itself, never creates a session, and never sends a model prompt. The
/// official agy process owns whatever credential its isolated home receives;
/// this harness never reads or copies it.
Future<AbyssHarnessLoginResult> loginAbyssHarness({
  required AbyssHarnessState state,
  required String statePath,
  required bool oauth,
  AbyssHarnessDependencies dependencies = const AbyssHarnessDependencies(),
  void Function(String message)? log,
}) async {
  if (!oauth) {
    throw const AbyssHarnessException(
      'OAuth login is explicit opt-in. Re-run with --oauth. No process was '
      'started and no prompt was sent.',
      exitCode: 2,
    );
  }
  final guard = dependencies.guardFor(
    root: state.root,
    projectRoot: state.project,
    mcpEndpoint: state.endpoint,
  );
  await guard.prepare();

  acp.McpEndpoint? endpoint;
  AbyssPreparedAgyRuntime? runtime;
  acp.AcpConnection? connection;
  try {
    endpoint = await dependencies.startEndpoint(
      abyssDeveloperHarnessMcpHandler,
      retainedEndpoint: state.endpoint.uri,
    );
    runtime = dependencies.runtimeFor(guard);
    log?.call(
      'BROWSER NOTICE: calling the official ACP authenticate method '
      '(methodId oauth-personal). The official guarded agy process may open '
      'your default browser for Google sign-in. This harness does not open a '
      'browser, start a session, or send a model prompt. It never reads, '
      'copies, or prints credentials; they stay with the official process in '
      '${guard.home}.',
    );
    final transport = await runtime.start(runtime.workspace);
    connection = acp.AcpConnection(
      transport,
      onRequest: (_, _) async => throw const acp.AcpError(
        -32601,
        'Not available in the login harness',
      ),
      onNotification: (_, _) {},
    );
    await connection
        .request('initialize', acp.agyHello)
        .timeout(dependencies.initializeTimeout);
    await connection
        .request('authenticate', {'methodId': 'oauth-personal'})
        .timeout(dependencies.oauthTimeout);
    final now = DateTime.now().toUtc().toIso8601String();
    final authenticated = state.copyWith(
      phase: 'authenticated',
      updatedAt: now,
    );
    await _writeState(statePath, authenticated);
    log?.call(
      'AUTHENTICATED phase=authenticated browserOpenedByHarness=false '
      'modelPromptSent=false credentials=owned-by-official-agy-home',
    );
    return AbyssHarnessLoginResult(
      state: authenticated,
      authenticated: true,
      browserNoticePrinted: true,
      browserOpenedByHarness: false,
      modelPromptSent: false,
    );
  } finally {
    connection?.close();
    await runtime?.stopAll();
    await endpoint?.close();
  }
}

/// Reads a harness state file. It never searches for, reads or parses a
/// credential or token file.
Future<AbyssHarnessState> readAbyssHarnessState(String statePath) async {
  final file = File(statePath);
  if (!await file.exists()) {
    throw AbyssHarnessException('No harness state at $statePath');
  }
  if (await file.length() > 64 * 1024) {
    throw AbyssHarnessException('The harness state is too large: $statePath');
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(await file.readAsString());
  } on FormatException catch (error) {
    throw AbyssHarnessException(
      'The harness state is not valid JSON',
      detail: error.message,
    );
  }
  if (decoded is! Map) {
    throw AbyssHarnessException('The harness state is not an object');
  }
  return AbyssHarnessState.fromJson(decoded.cast<String, Object?>());
}

/// CLI entry used by the Flutter test runner. Returns an exit code; no
/// credential is read and no browser is opened.
Future<int> runAbyssDeveloperHarness(
  List<String> args, {
  AbyssHarnessDependencies dependencies = const AbyssHarnessDependencies(),
  void Function(String message)? out,
  void Function(String message)? err,
}) async {
  final void Function(String message) write =
      out ?? (message) => stdout.writeln(message);
  final void Function(String message) writeError =
      err ?? (message) => stderr.writeln(message);
  if (args.isEmpty || args.contains('--help')) {
    _usage(write);
    return args.isEmpty ? 2 : 0;
  }
  final command = args.first;
  final parsed = _parseOptions(args.skip(1));
  try {
    switch (command) {
      case 'provision':
        _allowOnly(parsed, const {'root', 'project', 'agy', 'state'});
        final root = _required(parsed, 'root', 'provision needs --root');
        final project = _required(
          parsed,
          'project',
          'provision needs --project',
        );
        final agy = _required(parsed, 'agy', 'provision needs --agy');
        final statePath =
            parsed.values['state'] ?? abyssHarnessDefaultStatePath(root);
        final result = await provisionAbyssHarness(
          root: root,
          project: project,
          binarySource: File(agy),
          statePath: statePath,
          dependencies: dependencies,
          log: write,
        );
        write('PLUGIN_STEPS ${result.pluginCommands.join(' | ')}');
        return 0;
      case 'status':
        _allowOnly(parsed, const {'root', 'state'});
        final path = _statePath(parsed);
        final state = await readAbyssHarnessState(path);
        await readAbyssHarnessStatus(
          state: state,
          dependencies: dependencies,
          log: write,
        );
        return 0;
      case 'login':
        _allowOnly(parsed, const {'root', 'state', 'oauth'});
        if (!parsed.flags.contains('oauth')) {
          throw const AbyssHarnessException(
            'OAuth login is explicit opt-in. Re-run with --oauth. No process '
            'was started.',
            exitCode: 2,
          );
        }
        final path = _statePath(parsed);
        final state = await readAbyssHarnessState(path);
        await loginAbyssHarness(
          state: state,
          statePath: path,
          oauth: true,
          dependencies: dependencies,
          log: write,
        );
        return 0;
      case 'prompt':
        throw const AbyssHarnessException(
          'Model prompts are a separate action and are not implemented in '
          'this provision/login harness. Nothing was started.',
          exitCode: 2,
        );
      default:
        _usage(write);
        throw AbyssHarnessException('Unknown command: $command', exitCode: 2);
    }
  } on AbyssHarnessException catch (error) {
    writeError(error.toString());
    return error.exitCode;
  } on AbyssAgyGuardException catch (error) {
    writeError(error.toString());
    return 1;
  } on Object catch (error, stack) {
    writeError('$error\n$stack');
    return 1;
  }
}

Future<void> main() async {
  final arguments =
      Platform.environment['ABYSS_HARNESS_ARGS'] ??
      const String.fromEnvironment('ABYSS_HARNESS_ARGS');
  test('abyss developer harness', () async {
    final code = await runAbyssDeveloperHarness(_splitArguments(arguments));
    if (code != 0) throw StateError('Harness exited with $code');
  });
}

/// Keeps this file runnable only through the Flutter test runner, which is
/// where the Flutter-dependent runtime can load.
List<String> _splitArguments(String raw) {
  final result = <String>[];
  final pattern = RegExp(r'"([^"]*)"|\x27([^\x27]*)\x27|(\S+)');
  for (final match in pattern.allMatches(raw.trim())) {
    result.add(match.group(1) ?? match.group(2) ?? match.group(3)!);
  }
  return result;
}

({Map<String, String> values, Set<String> flags}) _parseOptions(
  Iterable<String> args,
) {
  final values = <String, String>{};
  final flags = <String>{};
  final list = args.toList();
  for (var i = 0; i < list.length; i++) {
    final arg = list[i];
    if (!arg.startsWith('--') || arg.length == 2) {
      throw AbyssHarnessException('Unexpected argument: $arg', exitCode: 2);
    }
    final body = arg.substring(2);
    final equals = body.indexOf('=');
    if (equals >= 0) {
      values[body.substring(0, equals)] = body.substring(equals + 1);
      continue;
    }
    if (i + 1 < list.length && !list[i + 1].startsWith('--')) {
      values[body] = list[++i];
    } else {
      flags.add(body);
    }
  }
  return (values: values, flags: flags);
}

void _allowOnly(
  ({Map<String, String> values, Set<String> flags}) parsed,
  Set<String> allowed,
) {
  for (final key in [...parsed.values.keys, ...parsed.flags]) {
    if (!allowed.contains(key)) {
      throw AbyssHarnessException('Unknown option: --$key', exitCode: 2);
    }
  }
}

String _required(
  ({Map<String, String> values, Set<String> flags}) parsed,
  String name,
  String message,
) {
  final value = parsed.values[name];
  if (value == null || value.trim().isEmpty) {
    throw AbyssHarnessException(message, exitCode: 2);
  }
  return value;
}

String _statePath(({Map<String, String> values, Set<String> flags}) parsed) {
  final state = parsed.values['state'];
  if (state != null && state.trim().isNotEmpty) {
    return p.normalize(p.absolute(state));
  }
  final root = parsed.values['root'];
  if (root != null && root.trim().isNotEmpty) {
    return abyssHarnessDefaultStatePath(root);
  }
  throw const AbyssHarnessException(
    'Pass --state <FILE> or --root <DIR>',
    exitCode: 2,
  );
}

AbyssAgyGuard _defaultGuardFactory({
  required String root,
  required String projectRoot,
  required AbyssAgyProposalIdentity proposalIdentity,
  required AbyssAgyMcpEndpoint mcpEndpoint,
}) => AbyssAgyGuard(
  root: root,
  projectRoot: projectRoot,
  proposalIdentity: proposalIdentity,
  mcpEndpoint: mcpEndpoint,
);

extension on AbyssHarnessDependencies {
  AbyssAgyGuard guardFor({
    required String root,
    required String projectRoot,
    required AbyssAgyMcpEndpoint mcpEndpoint,
  }) {
    final factory = guardFactory ?? _defaultGuardFactory;
    return factory(
      root: root,
      projectRoot: projectRoot,
      proposalIdentity: abyssHarnessIdentity,
      mcpEndpoint: mcpEndpoint,
    );
  }

  AbyssPreparedAgyRuntime runtimeFor(AbyssAgyGuard guard) =>
      (runtimeFactory ?? (item) => AbyssPreparedAgyRuntime(item))(guard);

  Future<acp.McpEndpoint> startEndpoint(
    acp.McpHandler handle, {
    Uri? retainedEndpoint,
  }) => (endpointStarter ?? _defaultEndpointStarter)(
    handle,
    retainedEndpoint: retainedEndpoint,
  );

  Future<AbyssHarnessPluginResult> runPluginStep({
    required String executable,
    required List<String> arguments,
    required Map<String, String> environment,
    required String workingDirectory,
    required Duration timeout,
  }) => (pluginRunner ?? _defaultPluginRunner)(
    executable: executable,
    arguments: arguments,
    environment: environment,
    workingDirectory: workingDirectory,
    timeout: timeout,
  );
}

Future<acp.McpEndpoint> _defaultEndpointStarter(
  acp.McpHandler handle, {
  Uri? retainedEndpoint,
}) => acp.McpHttpServer.startPredeclared(
  handle,
  retainedEndpoint: retainedEndpoint,
);

Future<AbyssHarnessPluginResult> _defaultPluginRunner({
  required String executable,
  required List<String> arguments,
  required Map<String, String> environment,
  required String workingDirectory,
  required Duration timeout,
}) async {
  final ProcessResult result;
  try {
    result = await Process.run(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: false,
      stdoutEncoding: const Utf8Codec(allowMalformed: true),
      stderrEncoding: const Utf8Codec(allowMalformed: true),
    ).timeout(timeout);
  } on TimeoutException {
    throw const AbyssHarnessException('The official agy plugin step timed out');
  } on ProcessException catch (error) {
    throw AbyssHarnessException(
      'The official agy plugin step could not start',
      detail: error.message,
    );
  }
  return (
    exitCode: result.exitCode,
    stdout: '${result.stdout}',
    stderr: '${result.stderr}',
  );
}

Future<void> _writeState(String path, AbyssHarnessState state) async {
  final file = File(path);
  await Directory(p.dirname(path)).create(recursive: true);
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type != FileSystemEntityType.file &&
      type != FileSystemEntityType.notFound) {
    throw const AbyssHarnessException(
      'The harness state path is not a normal file',
    );
  }
  await writeFileAtomically(file, jsonEncode(state.toJson()));
}

void _checkStatePathOutsideRoot(String root, String statePath) {
  final resolvedRoot = p.normalize(p.absolute(root));
  if (p.equals(resolvedRoot, statePath) ||
      p.isWithin(resolvedRoot, statePath)) {
    throw const AbyssHarnessException(
      'The harness state file must be outside the guard root',
      exitCode: 2,
    );
  }
}

void _usage(void Function(String message) write) {
  write('''
Abyss developer login/provision harness (no product wiring, no prompts).

Run through the Flutter test runner:
  ABYSS_HARNESS_ARGS='<command>' flutter test tool/abyss_developer_harness.dart --dart-define=APP_EDITION=Abyss

Commands:
  provision --root <DIR> --project <DIR> --agy <EXE> [--state <FILE>]
      Creates the dedicated AbyssAgyGuard root, installs the predeclared
      plugin with the official agy plugin commands, and records the tracked
      loopback team MCP endpoint. Starts no ACP process.

  status [--root <DIR> | --state <FILE>]
      Reads the harness state and locally re-verifies the guard root and its
      tracked endpoint. No process, no network.

  login --oauth [--root <DIR> | --state <FILE>]
      Explicit opt-in. Starts the guarded official ACP process, initializes,
      prints the browser notice, and calls only ACP authenticate
      (oauth-personal). The harness never opens a browser, starts no session,
      and sends no model prompt. Credentials are never read or copied.

  prompt
      Always refused: model prompts are a separate action and are not
      implemented in this harness.

The default state file is <root>.abyss-harness.json beside the guard root.
Only the default (pinned, official) guard is used by this CLI.
''');
}
