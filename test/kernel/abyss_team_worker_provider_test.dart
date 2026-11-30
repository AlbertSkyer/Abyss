import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show newUuid;
import 'package:baocode/kernel/claude_code/abyss_team_worker.dart';
import 'package:baocode/kernel/claude_code/abyss_team_worker_launch.dart';
import 'package:baocode/kernel/claude_code/abyss_team_worker_provider.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/models/launch_environment.dart' show ProxyEndpoint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _qualified = '@acme/chat-1';
const _bare = 'abyss-local-model';
const _proxyBase = 'http://127.0.0.1:43123/p/acme';
const _proxyToken = 'run-token-1';

AbyssTeamWorkerProvider _provider({
  List<(String, String)>? calls,
  ProxyEndpoint? endpoint,
  bool allow = true,
  Object? throws,
}) => AbyssTeamWorkerProvider(
  authorize: (provider, model) async {
    calls?.add((provider, model));
    if (throws case final error?) throw error;
    if (!allow) return null;
    return endpoint ?? (baseUrl: _proxyBase, token: _proxyToken);
  },
);

typedef _Host = ({
  AgentTaskLedger ledger,
  Directory root,
  Directory workspace,
  String sessionId,
});

Future<_Host> _host({String model = _qualified, bool running = true}) async {
  final temp = await Directory.systemTemp.createTemp('abyss-worker-provider-');
  addTearDown(() => temp.delete(recursive: true));
  final workspace = await Directory(p.join(temp.path, 'project')).create();
  final root = await Directory(p.join(temp.path, 'workers')).create();
  final ledger = await AgentTaskLedger.open(
    path: p.join(temp.path, 'ledger.json'),
  );
  final sessionId = newUuid();
  ledger.bindWorker(
    sessionId: 'main',
    memberId: 'member',
    cliSessionId: sessionId,
    model: model,
    description: 'Synthetic text only',
  );
  if (running) {
    ledger.recordStart(
      sessionId: 'main',
      toolUseId: 'task',
      memberId: 'member',
      taskId: 'task',
      model: model,
    );
  }
  await ledger.flush();
  return (
    ledger: ledger,
    root: root,
    workspace: workspace,
    sessionId: sessionId,
  );
}

AbyssTeamWorkerRequest _request(
  _Host host, {
  String model = _qualified,
  bool resume = false,
}) => AbyssTeamWorkerRequest(
  teamId: 'main',
  memberId: 'member',
  workspace: host.workspace.path,
  model: model,
  sessionId: host.sessionId,
  resume: resume,
);

ClaudeLaunch _manualLaunch({
  String model = _bare,
  required String config,
  Map<String, String>? extraEnv,
}) => ClaudeLaunch(
  cwd: Directory.systemTemp.path,
  model: model,
  permissionMode: 'default',
  tools: const [],
  folderInstructions: false,
  ownPrompt: true,
  instructions: 'Answer in plain text only.',
  env: {'CLAUDE_CONFIG_DIR': config, ...?extraEnv},
);

void main() {
  group('AbyssTeamWorkerProvider', () {
    test('accepts one exact authorized provider model and returns only the '
        'loopback proxy route', () async {
      final calls = <(String, String)>[];
      final route = await _provider(calls: calls).route(_qualified);

      expect(calls, [('acme', 'chat-1')]);
      expect(route.provider, 'acme');
      expect(route.model, _qualified);
      expect(route.endpoint, (baseUrl: _proxyBase, token: _proxyToken));
    });

    test('refuses aliases, bare ids, built-in and inexact models without '
        'asking the host', () async {
      final calls = <(String, String)>[];
      final provider = _provider(calls: calls);
      for (final model in [
        '',
        ' ',
        'default',
        'opus',
        _bare,
        ' @acme/chat-1',
        '@acme/chat-1 ',
        '@acme/',
        '@/chat-1',
        '@claude-code/sonnet',
        '@ac me/chat-1',
        '@acme/chat 1',
        '@acme/chat-1(high)',
        '@acme/chat-1;fast',
        '@acme/chat\n1',
      ]) {
        await expectLater(
          provider.route(model),
          throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
          reason: 'model: "$model"',
        );
      }
      expect(calls, isEmpty);
    });

    test('refuses a model the host does not authorize', () async {
      await expectLater(
        _provider(allow: false).route(_qualified),
        throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
      );
    });

    test('refuses an authorize failure as an unsafe worker', () async {
      await expectLater(
        _provider(throws: StateError('provider settings unavailable'))
            .route(_qualified),
        throwsA(
          isA<AbyssTeamWorkerUnsafeLaunch>().having(
            (error) => error.detail,
            'detail',
            contains('provider settings unavailable'),
          ),
        ),
      );
    });

    test('refuses anything that is not this machine\'s model proxy for the '
        'same provider', () async {
      for (final (url, token) in [
        ('https://127.0.0.1:43123/p/acme', _proxyToken),
        ('http://localhost:43123/p/acme', _proxyToken),
        ('http://127.0.0.1/p/acme', _proxyToken),
        ('http://127.0.0.1:0/p/acme', _proxyToken),
        ('http://127.0.0.1:43123/p/other', _proxyToken),
        ('http://127.0.0.1:43123/p/acme/', _proxyToken),
        ('http://127.0.0.1:43123/', _proxyToken),
        ('http://user@127.0.0.1:43123/p/acme', _proxyToken),
        ('http://127.0.0.1:43123/p/acme?x=1', _proxyToken),
        ('http://127.0.0.1:43123/p/acme#fragment', _proxyToken),
        (' $_proxyBase', _proxyToken),
        (_proxyBase, ''),
        (_proxyBase, ' '),
        (_proxyBase, 'run token'),
        (_proxyBase, 'run-token\n1'),
      ]) {
        await expectLater(
          _provider(endpoint: (baseUrl: url, token: token)).route(_qualified),
          throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
          reason: 'endpoint: "$url", token: "$token"',
        );
      }
    });
  });

  group('AbyssTeamWorkerLaunch.proxied', () {
    test('binds the host model and sends only proxy routing plus an isolated '
        'home to the CLI', () async {
      final host = await _host();
      final calls = <(String, String)>[];
      final launch = AbyssTeamWorkerLaunch.proxied(
        ledger: host.ledger,
        root: host.root,
        executable: 'C:/fixture/claude.exe',
        provider: _provider(calls: calls),
      );

      final session = await launch.resolve(_request(host));
      final config = p.join(host.root.path, host.sessionId, 'config');
      expect(session.cliSessionId, host.sessionId);
      expect(session.launch.model, _qualified);
      expect(session.launch.tools, isEmpty);
      expect(session.launch.folderInstructions, isFalse);
      expect(session.launch.ownPrompt, isTrue);
      expect(session.launch.env, {'CLAUDE_CONFIG_DIR': config});
      expect(calls, [('acme', 'chat-1')]);

      final prepared = await launch.prepare(session.launch);
      expect(prepared.environment['ANTHROPIC_BASE_URL'], _proxyBase);
      expect(prepared.environment['ANTHROPIC_AUTH_TOKEN'], _proxyToken);
      expect(prepared.environment['ANTHROPIC_API_KEY'], '');
      expect(prepared.environment['ANTHROPIC_MODEL'], _qualified);
      expect(prepared.environment['ANTHROPIC_DEFAULT_OPUS_MODEL'], _qualified);
      expect(
        prepared.environment['ANTHROPIC_DEFAULT_SONNET_MODEL'],
        _qualified,
      );
      expect(prepared.environment['ANTHROPIC_DEFAULT_HAIKU_MODEL'], _qualified);
      expect(prepared.environment['CLAUDE_CODE_SUBAGENT_MODEL'], '');
      expect(prepared.environment['CLAUDE_CODE_SUBAGENT_MODEL_FORCE'], '');
      expect(prepared.environment['CLAUDE_CONFIG_DIR'], config);
      expect(prepared.environment.containsKey('ACME_API_KEY'), isFalse);
      expect(prepared.environment.containsKey('ACME_BASE_URL'), isFalse);

      expect(prepared.arguments, containsAllInOrder(['--model', _qualified]));
      expect(prepared.arguments, containsAllInOrder(['--tools', '']));
      expect(prepared.arguments, containsAllInOrder(['--setting-sources', '']));
      expect(prepared.arguments, contains('{"mcpServers":{}}'));
      expect(
        prepared.arguments.where((argument) => argument == '--model'),
        hasLength(1),
      );
      // The route resolved during ownership checks is reused, not minted
      // again while starting.
      expect(calls, hasLength(1));
    });

    test(
      'an unauthorized model fails before worker storage is created',
      () async {
        final host = await _host();
        final launch = AbyssTeamWorkerLaunch.proxied(
          ledger: host.ledger,
          root: host.root,
          executable: 'C:/fixture/claude.exe',
          provider: _provider(allow: false),
        );

        await expectLater(
          launch.resolve(_request(host)),
          throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
        );
        expect(
          Directory(p.join(host.root.path, host.sessionId)).existsSync(),
          isFalse,
        );
      },
    );

    test('a member bound to another model is refused without asking the '
        'host', () async {
      final host = await _host();
      final calls = <(String, String)>[];
      final launch = AbyssTeamWorkerLaunch.proxied(
        ledger: host.ledger,
        root: host.root,
        executable: 'C:/fixture/claude.exe',
        provider: _provider(calls: calls),
      );

      await expectLater(
        launch.resolve(_request(host, model: '@acme/chat-2')),
        throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
      );
      expect(calls, isEmpty);
      expect(
        Directory(p.join(host.root.path, host.sessionId)).existsSync(),
        isFalse,
      );
    });

    test('a member without a running task is refused', () async {
      final host = await _host(running: false);
      final launch = AbyssTeamWorkerLaunch.proxied(
        ledger: host.ledger,
        root: host.root,
        executable: 'C:/fixture/claude.exe',
        provider: _provider(),
      );

      await expectLater(
        launch.resolve(_request(host)),
        throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
      );
    });
  });

  group('control loopback fixture', () {
    test(
      'still binds a bare fixture model and its fixed inert token',
      () async {
        final host = await _host(model: _bare);
        final launch = AbyssTeamWorkerLaunch(
          ledger: host.ledger,
          root: host.root,
          executable: 'C:/fixture/claude.exe',
          endpoint: Uri(scheme: 'http', host: '127.0.0.1', port: 45555),
        );

        final session = await launch.resolve(_request(host, model: _bare));
        final prepared = await launch.prepare(session.launch);

        expect(session.launch.model, _bare);
        expect(
          prepared.environment['ANTHROPIC_BASE_URL'],
          'http://127.0.0.1:45555',
        );
        expect(
          prepared.environment['ANTHROPIC_AUTH_TOKEN'],
          AbyssTeamWorkerLaunch.fixtureToken,
        );
        expect(prepared.environment['ANTHROPIC_API_KEY'], '');
        expect(prepared.arguments, containsAllInOrder(['--model', _bare]));
        // A fixture has no provider roles to force.
        expect(prepared.environment.containsKey('ANTHROPIC_MODEL'), isFalse);
      },
    );

    test(
      'refuses any endpoint other than the controlled loopback fixture',
      () async {
        final host = await _host(model: _bare);
        for (final endpoint in [
          Uri.parse('https://127.0.0.1:45555'),
          Uri.parse('http://localhost:45555'),
          Uri.parse('http://127.0.0.1'),
          Uri.parse('http://127.0.0.1:0'),
          Uri.parse('http://127.0.0.1:45555/p/acme'),
          Uri.parse('http://user@127.0.0.1:45555'),
          Uri.parse('http://127.0.0.1:45555?x=1'),
          Uri.parse('http://127.0.0.1:45555#fragment'),
        ]) {
          final launch = AbyssTeamWorkerLaunch(
            ledger: host.ledger,
            root: host.root,
            executable: 'C:/fixture/claude.exe',
            endpoint: endpoint,
          );
          final config = p.join(host.root.path, host.sessionId, 'config');
          await expectLater(
            launch.prepare(_manualLaunch(config: config)),
            throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
            reason: 'endpoint: $endpoint',
          );
        }
      },
    );

    test(
      'refuses an arbitrary extra environment on the worker launch',
      () async {
        final host = await _host(model: _bare);
        final launch = AbyssTeamWorkerLaunch(
          ledger: host.ledger,
          root: host.root,
          executable: 'C:/fixture/claude.exe',
          endpoint: Uri(scheme: 'http', host: '127.0.0.1', port: 45555),
        );
        final config = p.join(host.root.path, host.sessionId, 'config');

        await expectLater(
          launch.prepare(
            _manualLaunch(config: config, extraEnv: {'ACME_API_KEY': 'secret'}),
          ),
          throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
        );
      },
    );
  });
}
