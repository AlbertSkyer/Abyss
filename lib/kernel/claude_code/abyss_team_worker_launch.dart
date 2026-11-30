import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show newUuid;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'abyss_team_dispatch.dart';
import 'abyss_team_worker.dart';
import 'abyss_team_worker_provider.dart';
import 'agent_task_ledger.dart';
import 'claude_code_transport.dart';
import 'process_transport_io.dart';

/// One worker's process inputs, without starting anything: what
/// [AbyssTeamWorkerLaunch] is about to run and the complete environment it
/// gets. Keeping this separate makes the environment testable without a
/// process or a network.
typedef AbyssTeamWorkerPrepared = ({
  String executable,
  List<String> arguments,
  Map<String, String> environment,
  String workingDirectory,
});

/// A host-selected text-only CLI worker in a separate home. It is not a
/// normal workspace CLI: it receives no user settings, tools, or host env.
///
/// The default constructor is the controlled loopback fixture: the CLI
/// talks to [endpoint] with an inert, fixed token. [AbyssTeamWorkerLaunch
/// .proxied] is the product path: a host-authorized provider-qualified
/// model is routed through the app's existing model proxy, so the upstream
/// credential stays in the host and the CLI sees only a loopback URL and
/// the proxy's run token.
final class AbyssTeamWorkerLaunch implements AbyssTeamWorkerSessionResolver {
  AbyssTeamWorkerLaunch({
    required this.ledger,
    required this.root,
    required this.executable,
    required this.endpoint,
  }) : provider = null;

  AbyssTeamWorkerLaunch.proxied({
    required this.ledger,
    required this.root,
    required this.executable,
    required this.provider,
  }) : endpoint = null;

  final AgentTaskLedger ledger;
  final Directory root;
  final String executable;

  /// The controlled local fixture endpoint, for the default constructor.
  final Uri? endpoint;

  /// The host authorized proxy routing, for [AbyssTeamWorkerLaunch.proxied].
  final AbyssTeamWorkerProvider? provider;

  /// The fixture's inert token: it authenticates nothing upstream.
  static const fixtureToken = 'abyss-local-fixture';

  /// Routes resolved by [resolve], so [prepare] reuses the exact endpoint
  /// the host authorized for this launch instead of resolving it again.
  final Map<ClaudeLaunch, AbyssTeamWorkerRoute> _routes = {};

  Future<String> execute(AbyssTeamWork work, Future<void> cancelled) async {
    final result = await AbyssTeamWorker(resolver: this, startTransport: _start)
        .run(
          request: AbyssTeamWorkerRequest(
            teamId: work.team,
            memberId: work.member,
            workspace: work.project,
            model: work.model,
            sessionId: work.session,
            resume: work.resume,
            cancelled: cancelled,
          ),
          text: work.prompt,
          messageId: newUuid(),
        );
    return result.text;
  }

  @override
  Future<AbyssTeamWorkerSession> resolve(AbyssTeamWorkerRequest request) async {
    final member = ledger.member(request.teamId, request.memberId);
    if (member == null ||
        !member.enabled ||
        member.archived ||
        member.cliSessionId != request.sessionId ||
        member.model != request.model ||
        !_uuid.hasMatch(request.sessionId) ||
        !ledger
            .tasksFor(request.teamId)
            .any(
              (t) =>
                  t.memberId == request.memberId &&
                  t.status == AgentTaskStatus.running,
            )) {
      throw const AbyssTeamWorkerUnsafeLaunch('No approved host-owned worker');
    }
    // The host authorizes the exact provider-qualified model. Prompt text
    // plays no part in this decision.
    final route = provider == null
        ? null
        : await provider!.route(request.model);
    final workerRoot = Directory(p.join(root.path, request.sessionId));
    final existing = await FileSystemEntity.type(
      workerRoot.path,
      followLinks: false,
    );
    if (request.resume != (existing == FileSystemEntityType.directory) ||
        (!request.resume && existing != FileSystemEntityType.notFound)) {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'The owned CLI worker storage is unavailable',
      );
    }
    await workerRoot.create(recursive: true);
    final config = p.join(workerRoot.path, 'config');
    await Directory(config).create();
    final launch = ClaudeLaunch(
      cwd: request.workspace,
      model: request.model,
      permissionMode: 'default',
      resume: request.resume ? request.sessionId : null,
      newSessionId: request.resume ? null : request.sessionId,
      tools: const [],
      folderInstructions: false,
      ownPrompt: true,
      instructions:
          'You are an Abyss background worker. Answer in plain text. '
          'You cannot use tools.',
      env: {'CLAUDE_CONFIG_DIR': config},
    );
    if (route != null) _routes[launch] = route;
    return AbyssTeamWorkerSession(
      cliSessionId: request.sessionId,
      launch: launch,
    );
  }

  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );

  /// Everything [launch] would be started with, after checking the owned
  /// storage and choosing the fixture or host-proxy endpoint. Starts no
  /// process and reaches no network.
  @visibleForTesting
  Future<AbyssTeamWorkerPrepared> prepare(ClaudeLaunch launch) async {
    final route = provider == null
        ? null
        : _routes.remove(launch) ?? await provider!.route(launch.model ?? '');
    if (route != null && route.model != launch.model) {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'The worker route changed after authorization',
      );
    }
    final fixture = endpoint;
    final String baseUrl;
    final String token;
    if (route != null) {
      baseUrl = route.endpoint.baseUrl;
      token = route.endpoint.token;
    } else {
      if (fixture == null) {
        throw const AbyssTeamWorkerUnsafeLaunch(
          'The worker has no model endpoint',
        );
      }
      _requireFixtureEndpoint(fixture);
      baseUrl = fixture.toString();
      token = fixtureToken;
    }

    final env = launch.env;
    if (env == null ||
        env.length != 1 ||
        !env.containsKey('CLAUDE_CONFIG_DIR') ||
        env['CLAUDE_CONFIG_DIR']!.isEmpty) {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'The worker launch carries an unexpected environment',
      );
    }
    final config = env['CLAUDE_CONFIG_DIR']!;
    if (!p.isAbsolute(config)) {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'The worker configuration directory is not absolute',
      );
    }
    final home = p.dirname(config);
    final realRoot = await root.resolveSymbolicLinks();
    final realHome = await Directory(home).resolveSymbolicLinks();
    final realConfig = await Directory(config).resolveSymbolicLinks();
    if (!p.equals(p.dirname(realHome), realRoot) ||
        !p.equals(realHome, p.dirname(realConfig))) {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'Invalid worker configuration directory',
      );
    }
    final tmp = await Directory(p.join(home, 'tmp')).create();
    if (!p.isWithin(realHome, await tmp.resolveSymbolicLinks())) {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'Invalid worker temporary directory',
      );
    }

    return (
      executable: executable,
      arguments: [
        ...launch.arguments,
        '--setting-sources',
        '',
        '--mcp-config',
        '{"mcpServers":{}}',
      ],
      workingDirectory: launch.cwd,
      environment: {
        for (final key in ['SYSTEMROOT', 'WINDIR', 'COMSPEC', 'PATHEXT'])
          key: ?Platform.environment[key],
        'PATH': p.join(
          Platform.environment['SYSTEMROOT'] ?? r'C:\Windows',
          'System32',
        ),
        'HOME': home,
        'USERPROFILE': home,
        'APPDATA': home,
        'LOCALAPPDATA': home,
        'CLAUDE_CONFIG_DIR': config,
        'TEMP': tmp.path,
        'TMP': tmp.path,
        'ANTHROPIC_BASE_URL': baseUrl,
        'ANTHROPIC_AUTH_TOKEN': token,
        // Never an upstream key: the provider's credential stays in the
        // host, and a fixture has none.
        'ANTHROPIC_API_KEY': '',
        // One exact model for the main turn, background work and any role:
        // none of them may select another model.
        if (route != null) ...{
          'ANTHROPIC_MODEL': route.model,
          'ANTHROPIC_DEFAULT_OPUS_MODEL': route.model,
          'ANTHROPIC_DEFAULT_SONNET_MODEL': route.model,
          'ANTHROPIC_DEFAULT_HAIKU_MODEL': route.model,
          'CLAUDE_CODE_SUBAGENT_MODEL': '',
          'CLAUDE_CODE_SUBAGENT_MODEL_FORCE': '',
        },
        'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
        'DISABLE_TELEMETRY': '1',
        'DISABLE_ERROR_REPORTING': '1',
        'NO_PROXY': '127.0.0.1',
        'no_proxy': '127.0.0.1',
      },
    );
  }

  /// The default constructor's endpoint stays a controlled loopback
  /// fixture: no path, a port, no credentials in the URL, no query.
  static void _requireFixtureEndpoint(Uri endpoint) {
    if (endpoint.scheme != 'http' ||
        endpoint.host != '127.0.0.1' ||
        !endpoint.hasPort ||
        endpoint.port < 1 ||
        endpoint.port > 65535 ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment ||
        (endpoint.path.isNotEmpty && endpoint.path != '/')) {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'Worker endpoint must be the controlled local fixture',
      );
    }
  }

  Future<ClaudeCodeTransport> _start(ClaudeLaunch launch) async {
    final prepared = await prepare(launch);
    final process = await Process.start(
      prepared.executable,
      prepared.arguments,
      workingDirectory: prepared.workingDirectory,
      includeParentEnvironment: false,
      environment: prepared.environment,
    );
    return ProcessTransport.teamWorker(process, prepared.executable);
  }
}
