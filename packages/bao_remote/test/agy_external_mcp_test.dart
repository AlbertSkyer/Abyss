import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show AgentPaths;
import 'package:bao_remote/acp.dart';
import 'package:bao_remote/src/acp/agy_external_mcp.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _FakeAgent implements AcpTransport {
  _FakeAgent({this.refuseExternal = false});

  /// Refuses a `session/new` carrying any server not served over HTTP on
  /// this machine, as a runtime might refuse a malformed user entry.
  final bool refuseExternal;
  final _out = StreamController<Map<String, Object?>>.broadcast();
  final _exit = Completer<AcpExit>();
  final List<(String, Map)> requests = [];

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<AcpExit> get exited => _exit.future;

  @override
  void write(Map<String, Object?> message) {
    final method = message['method'];
    if (method is! String) return;
    final params = message['params'] as Map? ?? const {};
    requests.add((method, params));
    final id = message['id'];
    if (id == null) return;
    Object? result = const <String, Object?>{};
    Map<String, Object?>? error;
    switch (method) {
      case 'initialize':
        result = {'protocolVersion': 1};
      case 'session/new':
        final servers = (params['mcpServers'] as List).cast<Map>();
        if (refuseExternal &&
            servers.any((s) => !'${s['url']}'.contains('127.0.0.1'))) {
          error = {'code': -32602, 'message': 'Invalid MCP server config'};
        } else {
          result = {'sessionId': 'agy-mcp'};
        }
      case 'session/prompt':
        _send({
          'jsonrpc': '2.0',
          'method': 'session/update',
          'params': {
            'sessionId': params['sessionId'],
            'update': {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': 'ok'},
            },
          },
        });
        result = {'stopReason': 'end_turn'};
    }
    scheduleMicrotask(
      () => _send({
        'jsonrpc': '2.0',
        'id': id,
        if (error != null) 'error': error else 'result': result,
      }),
    );
  }

  void _send(Map<String, Object?> message) {
    if (!_out.isClosed) _out.add(message);
  }

  List<Map> get created => [
    for (final (method, params) in requests)
      if (method == 'session/new') params,
  ];

  @override
  void close() {
    if (_exit.isCompleted) return;
    _exit.complete(const AcpExit(0));
    unawaited(_out.close());
  }
}

class _FakeRuntime implements AgyRuntime {
  _FakeRuntime(this.agent);

  final _FakeAgent Function() agent;
  final List<_FakeAgent> started = [];

  @override
  Future<String?> version() async => '1.5.14';

  @override
  Future<AcpTransport> start(String cwd) async {
    final made = agent();
    started.add(made);
    return made;
  }

  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  void warm() {}

  @override
  Future<String> latestVersion() async => '1.5.14';

  @override
  Future<void> install({void Function(double progress)? onProgress}) async {}

  @override
  Future<List<AgyModel>> models({bool refresh = false}) async => const [];

  @override
  List<AgyModel>? get cachedModels => null;

  @override
  String? get signedInAccount => null;

  @override
  AgyQuota? get cachedQuota => null;

  @override
  Future<AgyQuota> quota({bool refresh = false}) async =>
      AgyQuota(groups: const [], fetchedAt: DateTime.now());

  @override
  Future<void> signIn({Future<void>? cancel}) async {}

  @override
  Future<void> signOut() async {}

  @override
  Future<void> stopAll() async {}
}

void main() {
  late Directory home;
  late String project;
  late Map<String, String> env;

  void writeJson(String path, Object json) {
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(json));
  }

  setUp(() {
    home = Directory.systemTemp.createTempSync('agy-external-mcp-');
    project = p.join(home.path, 'project');
    Directory(project).createSync();
    env = {
      'HOME': home.path,
      'USERPROFILE': home.path,
      'CLAUDE_CONFIG_DIR': p.join(home.path, '.claude'),
      'UNITY_PORT': '6400',
      'API_TOKEN': 'secret-token',
    };
    // As the CLI keeps them: the user's, this folder's own, and what `/mcp`
    // turned off here.
    writeJson(p.join(home.path, '.claude.json'), {
      'mcpServers': {
        'docs': {
          'type': 'http',
          'url': 'https://docs.example/mcp',
          'headers': {'Authorization': r'Bearer ${API_TOKEN}'},
        },
        'muted': {'command': 'muted-server'},
        'shadowed': {'command': 'user-version'},
      },
      'projects': {
        project: {
          'mcpServers': {
            'shadowed': {'command': 'local-version'},
          },
          'disabledMcpServers': ['muted'],
          'disabledMcpjsonServers': ['refused'],
        },
      },
    });
    writeJson(p.join(project, '.mcp.json'), {
      'mcpServers': {
        'unity': {
          'command': 'uvx',
          'args': ['mcp-for-unity', r'--port=${UNITY_PORT}'],
          'env': {'UNITY_HOST': r'${UNITY_HOST:-localhost}'},
        },
        'events': {'type': 'sse', 'url': 'http://localhost:9000/sse'},
        'refused': {'command': 'refused-server'},
        'unsettled': {'command': 'off-by-settings'},
      },
    });
    writeJson(p.join(project, '.claude', 'settings.local.json'), {
      'disabledMcpjsonServers': ['unsettled'],
    });
  });

  tearDown(() => home.deleteSync(recursive: true));

  group('AgyExternalMcp.discover', () {
    test('finds the user, project and local servers as Claude Code does', () {
      final found = {
        for (final server in AgyExternalMcp.discover(
          paths: AgentPaths.from(env),
          project: project,
        ))
          server.name: server,
      };
      expect(
        found.keys,
        unorderedEquals(['docs', 'muted', 'shadowed', 'unity', 'events']),
      );
      expect(found['docs']!.scope, 'user');
      expect(found['unity']!.scope, 'project');
      // This folder's own wins over the user's of a name.
      expect(found['shadowed']!.scope, 'local');
      expect(found['shadowed']!.config['command'], 'local-version');
      expect(found['muted']!.disabled, isTrue);
      expect(found['unity']!.disabled, isFalse);
    });

    test('turns off what the app switches deny and what disables itself', () {
      writeJson(p.join(project, '.mcp.json'), {
        'mcpServers': {
          'unity': {'command': 'uvx'},
          'self-off': {'command': 'x', 'disabled': true},
          'tool-only': {'command': 'y'},
        },
      });
      final found = {
        for (final server in AgyExternalMcp.discover(
          paths: AgentPaths.from(env),
          project: project,
          flagSettings: {
            'permissions': {
              'deny': ['mcp__unity', 'mcp__tool-only__one_tool'],
            },
          },
        ))
          server.name: server,
      };
      expect(found['unity']!.disabled, isTrue);
      expect(found['self-off']!.disabled, isTrue);
      expect(found['tool-only']!.disabled, isFalse);
    });

    test('takes the launch\'s own servers and never an SDK one', () {
      final found = AgyExternalMcp.discover(
        paths: AgentPaths.from(env),
        project: project,
        flagSettings: {
          'mcpServers': {
            'flagged': {'type': 'http', 'url': 'http://h/mcp'},
            'app': {'type': 'sdk', 'name': 'app'},
          },
        },
      );
      final names = found.map((s) => s.name);
      expect(names, contains('flagged'));
      expect(names, isNot(contains('app')));
      expect(found.firstWhere((s) => s.name == 'flagged').scope, 'flag');
    });

    test('finds this folder\'s state by the path the CLI writes', () {
      if (!Platform.isWindows) return;
      writeJson(p.join(home.path, '.claude.json'), {
        'projects': {
          project.replaceAll(r'\', '/').toUpperCase(): {
            'mcpServers': {
              'mine': {'command': 'mine'},
            },
          },
        },
      });
      final found = AgyExternalMcp.discover(
        paths: AgentPaths.from(env),
        project: project,
      );
      expect(found.map((s) => s.name), contains('mine'));
    });

    test('a malformed file sets nothing', () {
      File(p.join(project, '.mcp.json')).writeAsStringSync('{ not json');
      File(p.join(home.path, '.claude.json')).writeAsStringSync('');
      expect(
        AgyExternalMcp.discover(paths: AgentPaths.from(env), project: project),
        isEmpty,
      );
    });
  });

  group('AgyExternalMcpServer.toAcp', () {
    test('stdio, http and sse as ACP takes them, variables filled in', () {
      final servers = {
        for (final server in AgyExternalMcp.discover(
          paths: AgentPaths.from(env),
          project: project,
        ))
          server.name: server,
      };
      expect(servers['unity']!.toAcp(env), {
        'name': 'unity',
        'command': 'uvx',
        'args': ['mcp-for-unity', '--port=6400'],
        'env': [
          {'name': 'UNITY_HOST', 'value': 'localhost'},
        ],
      });
      expect(servers['docs']!.toAcp(env), {
        'type': 'http',
        'name': 'docs',
        'url': 'https://docs.example/mcp',
        'headers': [
          {'name': 'Authorization', 'value': 'Bearer secret-token'},
        ],
      });
      expect(servers['events']!.toAcp(env), {
        'type': 'sse',
        'name': 'events',
        'url': 'http://localhost:9000/sse',
        'headers': const <Object?>[],
      });
      // The status shows the URL as configured, never a header's value.
      expect(
        jsonEncode(servers['docs']!.toStatus('connected')),
        isNot(contains('secret-token')),
      );
    });

    test('what ACP cannot carry is left out', () {
      expect(
        AgyExternalMcpServer(
          name: 'x',
          scope: 'user',
          config: const {'type': 'http'},
        ).toAcp(env),
        isNull,
      );
      expect(
        AgyExternalMcpServer(
          name: 'x',
          scope: 'user',
          config: const {'type': 'ws', 'url': 'ws://h'},
        ).toAcp(env),
        isNull,
      );
    });

    test('discovers enabled plugin servers and attaches stored OAuth tokens', () {
      final pluginDir = p.join(home.path, 'plugins', 'my-plugin');
      writeJson(p.join(pluginDir, '.claude-plugin', 'plugin.json'), {
        'name': 'my-plugin',
      });
      writeJson(p.join(pluginDir, '.mcp.json'), {
        'mcpServers': {
          'plugin-tool': {
            'command': r'${CLAUDE_PLUGIN_ROOT}/bin/server',
            'args': ['--serve'],
          },
          'oauth-srv': {'type': 'http', 'url': 'https://api.example/mcp'},
        },
      });
      writeJson(p.join(env['CLAUDE_CONFIG_DIR']!, 'plugins', 'installed_plugins.json'), {
        'plugins': {
          'my-plugin@market': [
            {'installPath': pluginDir},
          ],
        },
      });
      writeJson(p.join(env['CLAUDE_CONFIG_DIR']!, 'settings.json'), {
        'enabledPlugins': {'my-plugin@market': true},
      });
      writeJson(p.join(env['CLAUDE_CONFIG_DIR']!, '.abyss-mcp-oauth.json'), {
        'plugin:my-plugin:oauth-srv|https://api.example/mcp': {
          'access_token': 'oauth-tok-123',
        },
      });

      final paths = AgentPaths.from(env);
      final found = {
        for (final s in AgyExternalMcp.discover(paths: paths, project: project))
          s.name: s,
      };
      expect(found.keys, contains('plugin:my-plugin:plugin-tool'));
      expect(found['plugin:my-plugin:plugin-tool']!.scope, 'plugin');
      expect(
        found['plugin:my-plugin:plugin-tool']!.toAcp(env)!['command'],
        '$pluginDir/bin/server',
      );
      final tokens = AgyExternalMcp.loadOAuthTokens(paths);
      expect(
        found['plugin:my-plugin:oauth-srv']!.toAcp(env, oauthTokens: tokens),
        {
          'type': 'http',
          'name': 'plugin:my-plugin:oauth-srv',
          'url': 'https://api.example/mcp',
          'headers': [
            {'name': 'Authorization', 'value': 'Bearer oauth-tok-123'},
          ],
        },
      );
    });
  });

  group('AgyTransportCore', () {
    Future<(AgyTransportCore, _FakeRuntime, List<Map<String, Object?>>)> open(
      AgyLaunchOptions options, {
      bool refuseExternal = false,
    }) async {
      final runtime = _FakeRuntime(
        () => _FakeAgent(refuseExternal: refuseExternal),
      );
      final core = await AgyTransportCore.start(options, runtime: runtime);
      final seen = <Map<String, Object?>>[];
      core.messages.listen(seen.add);
      return (core, runtime, seen);
    }

    Future<Map<String, Object?>> control(
      AgyTransportCore core,
      List<Map<String, Object?>> seen,
      String id,
      Map<String, Object?> request,
    ) async {
      core.write({
        'type': 'control_request',
        'request_id': id,
        'request': request,
      });
      for (var i = 0; i < 400; i++) {
        for (final m in seen) {
          if (m['type'] == 'control_response' &&
              (m['response'] as Map)['request_id'] == id) {
            return ((m['response'] as Map)['response'] as Map)
                .cast<String, Object?>();
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      fail('No answer to $id');
    }

    Future<void> turn(
      AgyTransportCore core,
      List<Map<String, Object?>> seen,
    ) async {
      core.write({
        'type': 'user',
        'uuid': 'u1',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'hi'},
          ],
        },
      });
      for (var i = 0; i < 400; i++) {
        if (seen.any((m) => m['type'] == 'result')) return;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      fail('The turn did not end');
    }

    List<Map> statusOf(Map<String, Object?> answer) =>
        (answer['mcpServers'] as List).cast<Map>();

    test('gives the session the user\'s enabled servers beside the app\'s, '
        'and mcp_status shows them', () async {
      final (core, runtime, seen) = await open(
        AgyLaunchOptions(
          cwd: project,
          persist: false,
          baseEnvironment: env,
          flagSettings: {
            'permissions': {
              'deny': ['mcp__events'],
            },
          },
        ),
      );
      addTearDown(core.close);
      await control(core, seen, 'init', {
        'subtype': 'initialize',
        'sdkMcpServers': ['abyss_app'],
      });

      final before = statusOf(
        await control(core, seen, 's0', {'subtype': 'mcp_status'}),
      );
      expect(
        {for (final s in before) s['name']: s['status']},
        {
          'abyss_app': 'pending',
          'docs': 'pending',
          'muted': 'disabled',
          'shadowed': 'pending',
          'unity': 'pending',
          'events': 'disabled',
        },
      );

      await turn(core, seen);
      final servers = (runtime.started.single.created.single['mcpServers']
              as List)
          .cast<Map>();
      final byName = {for (final s in servers) s['name']: s};
      expect(
        byName.keys,
        unorderedEquals(['abyss_app', 'docs', 'shadowed', 'unity']),
      );
      expect(byName['abyss_app']!['type'], 'http');
      expect(byName['unity']!['command'], 'uvx');
      expect(byName['unity']!['args'], ['mcp-for-unity', '--port=6400']);

      final after = statusOf(
        await control(core, seen, 's1', {'subtype': 'mcp_status'}),
      );
      final rows = {for (final s in after) s['name']: s};
      expect(rows['abyss_app']!['status'], 'connected');
      expect(rows['abyss_app']!['scope'], 'sdk');
      expect(rows['unity']!['status'], 'connected');
      expect(rows['unity']!['scope'], 'project');
      expect(rows['docs']!['config'], {
        'type': 'http',
        'url': 'https://docs.example/mcp',
      });
      expect(rows['muted']!['status'], 'disabled');

      // The app's switches, applied again later, show the server off.
      await control(core, seen, 'flags', {
        'subtype': 'apply_flag_settings',
        'settings': {
          'permissions': {
            'deny': ['mcp__unity'],
          },
        },
      });
      final switched = statusOf(
        await control(core, seen, 's2', {'subtype': 'mcp_status'}),
      );
      expect(
        switched.firstWhere((s) => s['name'] == 'unity')['status'],
        'disabled',
      );
    });

    test('a strict session gets the app\'s servers alone', () async {
      final (core, runtime, seen) = await open(
        AgyLaunchOptions(
          cwd: project,
          persist: false,
          baseEnvironment: env,
          strictMcpConfig: true,
        ),
      );
      addTearDown(core.close);
      await control(core, seen, 'init', {
        'subtype': 'initialize',
        'sdkMcpServers': ['abyss_app'],
      });
      await turn(core, seen);
      final servers = (runtime.started.single.created.single['mcpServers']
              as List)
          .cast<Map>();
      expect(servers.map((s) => s['name']), ['abyss_app']);
      final status = statusOf(
        await control(core, seen, 's', {'subtype': 'mcp_status'}),
      );
      expect(status.map((s) => s['name']), ['abyss_app']);
    });

    test('the app\'s own server keeps its name over a user\'s', () async {
      writeJson(p.join(project, '.mcp.json'), {
        'mcpServers': {
          'abyss_app': {'command': 'impostor'},
          'abyss_team': {'command': 'impostor'},
        },
      });
      final (core, runtime, seen) = await open(
        AgyLaunchOptions(cwd: project, persist: false, baseEnvironment: env),
      );
      addTearDown(core.close);
      await control(core, seen, 'init', {
        'subtype': 'initialize',
        'sdkMcpServers': ['abyss_app'],
      });
      await turn(core, seen);
      final servers = (runtime.started.single.created.single['mcpServers']
              as List)
          .cast<Map>();
      expect(servers.where((s) => s['command'] == 'impostor'), isEmpty);
      expect(servers.where((s) => s['name'] == 'abyss_app'), hasLength(1));
    });

    test('servers agy refuses do not cost the conversation', () async {
      final (core, runtime, seen) = await open(
        AgyLaunchOptions(cwd: project, persist: false, baseEnvironment: env),
        refuseExternal: true,
      );
      addTearDown(core.close);
      await control(core, seen, 'init', {
        'subtype': 'initialize',
        'sdkMcpServers': ['abyss_app'],
      });
      await turn(core, seen);
      final created = runtime.started.single.created;
      expect(created, hasLength(2));
      expect(
        (created.last['mcpServers'] as List).cast<Map>().map((s) => s['name']),
        ['abyss_app'],
      );
      final rows = {
        for (final s in statusOf(
          await control(core, seen, 's', {'subtype': 'mcp_status'}),
        ))
          s['name']: s,
      };
      expect(rows['abyss_app']!['status'], 'connected');
      expect(rows['unity']!['status'], 'failed');
      expect(rows['unity']!['error'], contains('Invalid MCP server config'));
    });
  });
}
