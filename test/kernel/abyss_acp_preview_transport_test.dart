import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show AgentPaths;
import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/chat/chat_models.dart' show NoticeItem;
import 'package:baocode/kernel/acp/acp_connection.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/antigravity/abyss_acp_preview_host.dart';
import 'package:baocode/kernel/antigravity/abyss_acp_preview_settings.dart';
import 'package:baocode/kernel/antigravity/abyss_agy_preview_runtime.dart';
import 'package:baocode/kernel/antigravity/agy_runtime.dart';
import 'package:baocode/kernel/antigravity/agy_transport_io.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_registry.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show FakeCli;

/// An in-memory `agy acp` for the independent-preview fixtures.
class FixtureAgent implements AcpTransport {
  FixtureAgent(
    this.issuedId, {
    this.resumeError,
    this.onPrompt,
    this.modelConfig,
  });

  final String? issuedId;
  final Object? resumeError;
  final Map<String, Object?>? modelConfig;
  Future<void> Function(FixtureAgent agent, String session)? onPrompt;

  final _out = StreamController<Map<String, Object?>>.broadcast();
  final _exit = Completer<AcpExit>();
  final List<(String, Map<String, Object?>)> requests = [];
  final _hostReplies = <String, Completer<Map<String, Object?>>>{};
  var _hostSeq = 0;

  Future<Map<String, Object?>> askHost(
    String method,
    Map<String, Object?> params,
  ) {
    final id = 'fixture-to-host-${++_hostSeq}';
    final reply = Completer<Map<String, Object?>>();
    _hostReplies[id] = reply;
    _send({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params});
    return reply.future.timeout(const Duration(seconds: 3));
  }

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<AcpExit> get exited => _exit.future;

  @override
  void write(Map<String, Object?> message) {
    final method = message['method'];
    if (method is! String) {
      _hostReplies.remove(message['id'])?.complete(message);
      return;
    }
    final params = (message['params'] as Map?)?.cast<String, Object?>() ?? {};
    requests.add((method, params));
    final id = message['id'];
    if (id == null) {
      unawaited(_answer(method, params));
      return;
    }
    unawaited(
      _answer(method, params).then(
        (result) => _send({'jsonrpc': '2.0', 'id': id, 'result': result}),
        onError: (Object error) => _send({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': -32603, 'message': '$error'},
        }),
      ),
    );
  }

  Future<Object?> _answer(String method, Map<String, Object?> params) async {
    switch (method) {
      case 'initialize':
        return {'protocolVersion': 1, 'agentCapabilities': const {}};
      case 'session/new':
        return {'sessionId': issuedId ?? 'agy-main-1'};
      case 'session/resume':
        if (resumeError != null) throw resumeError!;
        return {if (params['sessionId'] case final String id) 'sessionId': id};
      case 'session/set_config_option':
        // A fixture that does not say otherwise confirms exactly what it was
        // asked to configure, like the reviewed official runtime.
        return modelConfig ??
            {
              'configOptions': [
                {'id': params['configId'], 'currentValue': params['value']},
              ],
            };
      case 'session/prompt':
        final session = params['sessionId'] as String;
        await onPrompt?.call(this, session);
        say(session, {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': 'ok'},
        });
        return {'stopReason': 'end_turn'};
    }
    return {};
  }

  void say(String session, Map<String, Object?> update) => _send({
    'jsonrpc': '2.0',
    'method': 'session/update',
    'params': {'sessionId': session, 'update': update},
  });

  void _send(Map<String, Object?> message) {
    if (!_out.isClosed) _out.add(message);
  }

  List<String> get methods => [for (final (method, _) in requests) method];

  Map<String, Object?> request(String method) =>
      requests.lastWhere((request) => request.$1 == method).$2;

  @override
  void close() {
    if (_exit.isCompleted) return;
    _exit.complete(const AcpExit(0));
    unawaited(_out.close());
  }
}

/// The host's independent, durable ownership store for the fixtures.
class FixtureOwnership implements acp.AgyPrimarySessionOwnership {
  final Map<String, acp.AgyPrimarySessionClaim> byLocal = {};

  @override
  Future<bool> claim(acp.AgyPrimarySessionClaim claim) async {
    final reUsed = byLocal.values.any(
      (other) =>
          other.agySessionId == claim.agySessionId &&
          other.localSessionId != claim.localSessionId,
    );
    if (reUsed) return false;
    byLocal[claim.localSessionId] = claim;
    return true;
  }

  @override
  Future<bool> owns(acp.AgyPrimarySessionClaim claim) async {
    final mine = byLocal[claim.localSessionId];
    return mine != null && mine.sameBinding(claim);
  }
}

class FixtureRuntime implements AgyRuntime {
  FixtureRuntime(this.agent);

  final FixtureAgent Function() agent;
  final List<FixtureAgent> started = [];
  final List<String> startCwds = [];

  @override
  Future<String?> version() async => '1.5.20';

  @override
  Future<String> latestVersion() async => '1.5.20';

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
      throw const AgyUnavailable('Unsupported in fixture');

  @override
  Future<void> signIn({Future<void>? cancel}) async {}

  @override
  Future<void> signOut() async {}

  @override
  Future<AcpTransport> start(String cwd) async {
    final made = agent();
    started.add(made);
    startCwds.add(cwd);
    return made;
  }

  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  void warm() {}

  @override
  Future<void> stopAll() async {}
}

class _LeasedFixtureRuntime extends AbyssAgyPreviewRuntime {
  _LeasedFixtureRuntime(super.profile);

  final agents = <FixtureAgent>[];
  static const firstId = 'aaaaaaaa-0000-4000-8000-aaaaaaaaaaaa';
  static const _ids = [firstId, 'bbbbbbbb-0000-4000-8000-bbbbbbbbbbbb', firstId];
  final _active = <FixtureAgent>{};
  int drains = 0;

  @override
  bool hasModel(String id) =>
      const {'preview-model', 'other-model'}.contains(id);

  @override
  Future<String?> version() async => '1.5.20';

  @override
  Future<AcpTransport> start(String cwd) async {
    expect(Directory(cwd).existsSync(), isTrue);
    final agent = FixtureAgent(_ids[agents.length]);
    agents.add(agent);
    _active.add(agent);
    agent.exited.then((_) => _active.remove(agent)).ignore();
    return agent;
  }

  @override
  Future<void> stopAll() async {
    if (_active.isEmpty) return;
    final current = _active.toList(growable: false);
    for (final agent in current) {
      await agent.exited;
    }
    _active.clear();
    drains++;
  }
}

void main() {
  late Directory home;
  late String project;
  late String workspace;
  late FixtureOwnership ownership;

  setUp(() {
    home = Directory.systemTemp.createTempSync('agy-preview-');
    project = p.join(home.path, 'project');
    workspace = p.join(home.path, 'workspace');
    Directory(project).createSync(recursive: true);
    Directory(workspace).createSync(recursive: true);
    ownership = FixtureOwnership();
    ClaudeEnvironment.use({
      'HOME': home.path,
      'CLAUDE_CONFIG_DIR': p.join(home.path, '.claude'),
    });
  });

  tearDown(() {
    ClaudeEnvironment.use(null);
    if (home.existsSync()) home.deleteSync(recursive: true);
  });

  /// Sends one message and waits for its turn to end and the kernel to go
  /// idle, reporting any notices when it fails.
  Future<void> turn(ClaudeCodeKernel kernel, String id) async {
    final notices = <String>[];
    final inspecting = kernel.events.listen((event) {
      if (event case ItemUpserted(item: NoticeItem(:final text))) {
        notices.add(text);
      }
    });
    addTearDown(inspecting.cancel);
    final done = kernel.events.firstWhere((event) => event is TurnEnded);
    kernel.send(KernelTurn(id: id, text: 'hello'));
    expect(
      ((await done.timeout(
        const Duration(seconds: 5),
      )) as TurnEnded).interrupted,
      isFalse,
      reason: '$id: ${kernel.health.message} ${kernel.health.detail}; $notices',
    );
    final wait = Stopwatch()..start();
    while (kernel.health.status != KernelHealthStatus.idle &&
        wait.elapsed < const Duration(seconds: 3)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(kernel.health.status, KernelHealthStatus.idle);
    await kernel.stopped;
  }

  acp.AgyPrimarySessionPolicy policy({
    String? workspaceDir,
    bool dynamicMcpServers = false,
  }) => acp.AgyPrimarySessionPolicy(
    host: 'abyss-preview-host',
    project: project,
    runtime: '1.5.20',
    policyVersion: 'preview-policy-1',
    workspaceDir: workspaceDir ?? workspace,
    dynamicMcpServers: dynamicMcpServers,
  );

  Future<acp.AgyTransportCore> start({
    acp.AgyPrimarySessionPolicy? primaryPolicy,
    FixtureRuntime? runtime,
    String? model = 'preview-model',
    bool standalonePreview = true,
    List<String> sdkServers = const [],
    acp.AgyPrimarySessionOwnership? store,
    String? protectedMcpServer,
  }) => acp.AgyTransportCore.start(
    acp.AgyLaunchOptions(
      cwd: project,
      model: model,
      primarySessionPolicy: primaryPolicy ?? policy(),
      standalonePreview: standalonePreview,
      sdkServers: sdkServers,
    ),
    runtime: runtime ?? FixtureRuntime(() => FixtureAgent('agy-main-1')),
    ownership: store ?? ownership,
    protectedMcpServer: protectedMcpServer,
  );

  Future<Map<String, Object?>> send(
    acp.AgyTransportCore core,
    String text, {
    String uuid = 'u1',
  }) {
    final result = core.messages.firstWhere((m) => m['type'] == 'result');
    core.write({
      'type': 'user',
      'uuid': uuid,
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': text},
        ],
      },
    });
    return result;
  }

  test(
    'idle ACP chats share the preview and can resume on another model',
    () async {
      final runtime = _LeasedFixtureRuntime(
        AbyssAgyPreviewProfile(root: p.join(home.path, 'profile')),
      );
      await Directory(runtime.workspace).create(recursive: true);
      final host = AbyssAcpPreviewHost(() => runtime, isEnabled: () => true);
      final ledger = await AgentTaskLedger.open(
        path: p.join(home.path, 'tasks.json'),
      );
      final chosen = modelRef('preview', 'preview-model');
      final other = modelRef('preview', 'other-model');
      final providers = ModelProviders.memory(
        providers: [
          const ModelProvider(
            id: 'preview',
            name: 'ACP fixture',
            protocol: ProviderProtocol.agy,
            models: [
              ProviderModel(id: 'preview-model'),
              ProviderModel(id: 'other-model'),
            ],
            roles: ProviderRoles(main: 'preview-model'),
          ),
        ],
      );
      addTearDown(providers.dispose);
      ClaudeCodeKernel open() => ClaudeCodeKernel(
        KernelRegistry.claudeCode,
        KernelContext(cwd: project, desktopInteractive: true),
        providers: providers,
        taskLedger: Future.value(ledger),
        abyssAcpPreview: host,
        start: (_) => throw StateError('An ordinary CLI must not start'),
      );
      final first = open();
      final second = open();
      addTearDown(() async {
        first.dispose();
        second.dispose();
        await Future.wait([first.stopped, second.stopped]);
      });
      for (final kernel in [first, second]) {
        kernel.model.select(chosen);
        kernel.prepare();
        expect(kernel.health.status, KernelHealthStatus.idle);
        expect(kernel.executionCore, AbyssAcpPreviewSettings.executionCore);
      }
      await Future<void>.delayed(Duration.zero);
      expect(runtime.agents, isEmpty);

      await turn(first, 'one');
      final original = first.sessionId;
      expect(original, isNotNull);
      // An ACP preview conversation now offers non-ACP cores too: it is no
      // longer locked exclusively to ACP models.
      expect(
        first.model.options.map((option) => option.id),
        unorderedEquals(['default', chosen, other]),
      );
      first.model.select(other);
      expect(first.model.selected, other);
      // Leaving the preview for the built-in core is allowed mid-conversation,
      // and switching back re-selects the ACP model for the next turn.
      first.model.select('default');
      expect(first.model.selected, 'default');
      first.model.select(other);
      expect(first.model.selected, other);

      await turn(second, 'two');
      expect(second.sessionId, isNot(original));
      first.prepare();
      await turn(first, 'three');
      expect(first.sessionId, original);
      expect(
        runtime.agents.last.request('session/resume')['sessionId'],
        _LeasedFixtureRuntime.firstId,
      );
      expect(
        runtime.agents.last.requests
            .lastWhere((request) =>
                request.$1 == 'session/set_config_option' &&
                request.$2['configId'] == 'model')
            .$2['value'],
        'other-model',
      );
    },
    skip: !AppEdition.isAbyss,
  );

  test(
    'practical-mode preview wires abyss_team MCP config, approval, and cleanup',
    () async {
      final runtime = _LeasedFixtureRuntime(
        AbyssAgyPreviewProfile(root: p.join(home.path, 'team-profile')),
      );
      await Directory(runtime.workspace).create(recursive: true);
      final host = AbyssAcpPreviewHost(() => runtime, isEnabled: () => true);
      final ledger = await AgentTaskLedger.open(
        path: p.join(home.path, 'team-ledger.json'),
      );
      final approvedRequests = <AgentApprovalRequest>[];
      final executedWorks = <String>[];

      final transport = await host.start(
        ClaudeLaunch(
          cwd: project,
          agy: true,
          persist: true,
          model: 'preview-model',
        ),
        team: (
          ledger: ledger,
          models: () => const ['provider-a/worker-model'],
          approve: (key, request, cancelled) async {
            approvedRequests.add(request);
            return const ApprovalAnswer(
              ApprovalDecision.allowOnce,
              model: 'provider-a/worker-model',
            );
          },
          tasksChanged: () {},
          execute: (work, cancelled) async {
            executedWorks.add(work.prompt);
            return 'worker-done:${work.prompt}';
          },
        ),
      );
      addTearDown(transport.close);

      final mcpFile = File(
        p.join(
          runtime.profile.geminiDirectory,
          'config',
          'mcp_config.json',
        ),
      );
      expect(mcpFile.existsSync(), isTrue);
      final config =
          jsonDecode(await mcpFile.readAsString()) as Map<String, Object?>;
      final server =
          (config['mcpServers']! as Map)['abyss_team']! as Map<String, Object?>;
      expect(server['disabled'], isFalse);
      final url = Uri.parse(server['serverUrl']! as String);
      expect(url.host, '127.0.0.1');

      Future<Map<String, Object?>> rpc(Map<String, Object?> payload) async {
        final previous = HttpOverrides.current;
        HttpOverrides.global = null;
        final client = HttpClient();
        HttpOverrides.global = previous;
        try {
          final req = await client.postUrl(url);
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(payload));
          final res = await req.close();
          expect(res.statusCode, HttpStatus.ok);
          final body = await utf8.decodeStream(res);
          return jsonDecode(body) as Map<String, Object?>;
        } finally {
          client.close(force: true);
        }
      }

      final listed = await rpc({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/list',
        'params': const <String, Object?>{},
      });
      final tools = ((listed['result']! as Map)['tools']! as List)
          .cast<Map<String, Object?>>()
          .map((t) => t['name'])
          .toList();
      expect(
        tools,
        containsAll(['list_members', 'request_dispatch', 'task_status']),
      );

      // Start a host turn so tools/call is scoped to an active turn.
      transport.write({
        'type': 'user',
        'uuid': 'turn-team-1',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'delegate to team'},
          ],
        },
      });

      final dispatched = await rpc({
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': {
          'name': 'request_dispatch',
          'arguments': {
            'description': 'Inspect module',
            'prompt': 'Check team wiring',
          },
        },
      });
      expect(approvedRequests.length, 1);
      expect(executedWorks, ['Check team wiring']);
      final content =
          (((dispatched['result']! as Map)['content']! as List).first
              as Map)['text']! as String;
      final resultJson = jsonDecode(content) as Map<String, Object?>;
      expect(resultJson['status'], 'completed');
      expect(resultJson['result'], 'worker-done:Check team wiring');
      expect(resultJson['member_id'], isNotNull);

      transport.close();
      await transport.exited;
      final after =
          jsonDecode(await mcpFile.readAsString()) as Map<String, Object?>;
      expect(
        (after['mcpServers']! as Map).containsKey('abyss_team'),
        isFalse,
      );
    },
    skip: !AppEdition.isAbyss,
  );

  test(
    'concurrent team sessions share abyss_team endpoint and keep mcp_config.json until last closes',
    () async {
      final runtime = _LeasedFixtureRuntime(
        AbyssAgyPreviewProfile(root: p.join(home.path, 'concurrent-profile')),
      );
      await Directory(runtime.workspace).create(recursive: true);
      final host = AbyssAcpPreviewHost(() => runtime, isEnabled: () => true);
      final ledger = await AgentTaskLedger.open(
        path: p.join(home.path, 'concurrent-ledger.json'),
      );
      final executed = <String>[];
      AbyssAcpPreviewTeamContext makeTeam(String tag) => (
        ledger: ledger,
        models: () => const ['provider-a/worker-model'],
        approve: (key, request, cancelled) async => const ApprovalAnswer(
          ApprovalDecision.allowOnce,
          model: 'provider-a/worker-model',
        ),
        tasksChanged: () {},
        execute: (work, cancelled) async {
          executed.add('$tag:${work.prompt}');
          return '$tag-done';
        },
      );

      final t1 = await host.start(
        ClaudeLaunch(
          cwd: project,
          agy: true,
          persist: true,
          model: 'preview-model',
        ),
        team: makeTeam('s1'),
      );
      addTearDown(t1.close);
      final t2 = await host.start(
        ClaudeLaunch(
          cwd: project,
          agy: true,
          persist: true,
          model: 'preview-model',
        ),
        team: makeTeam('s2'),
      );
      addTearDown(t2.close);

      final mcpFile = File(
        p.join(
          runtime.profile.geminiDirectory,
          'config',
          'mcp_config.json',
        ),
      );
      final url1 = Uri.parse(
        ((jsonDecode(await mcpFile.readAsString()) as Map)['mcpServers']!
            as Map)['abyss_team']!['serverUrl']! as String,
      );

      // Closing first session keeps abyss_team alive for second session.
      t1.close();
      await t1.exited;
      final midConfig =
          jsonDecode(await mcpFile.readAsString()) as Map<String, Object?>;
      expect(
        (midConfig['mcpServers']! as Map).containsKey('abyss_team'),
        isTrue,
      );

      // Second session still dispatches through the shared endpoint.
      t2.write({
        'type': 'user',
        'uuid': 'turn-s2',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'go'},
          ],
        },
      });
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      final client = HttpClient();
      HttpOverrides.global = previous;
      try {
        final req = await client.postUrl(url1);
        req.headers.contentType = ContentType.json;
        req.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': {
              'name': 'request_dispatch',
              'arguments': {'description': 'd', 'prompt': 'p2'},
            },
          }),
        );
        final res = await req.close();
        expect(res.statusCode, HttpStatus.ok);
        final body =
            jsonDecode(await utf8.decodeStream(res)) as Map<String, Object?>;
        expect(body['error'], isNull);
      } finally {
        client.close(force: true);
      }
      expect(executed, ['s2:p2']);

      t2.close();
      await t2.exited;
      final after =
          jsonDecode(await mcpFile.readAsString()) as Map<String, Object?>;
      expect(
        (after['mcpServers']! as Map).containsKey('abyss_team'),
        isFalse,
      );
    },
    skip: !AppEdition.isAbyss,
  );

  test(
    'the practical preview gives agy the user\'s and the project\'s MCP '
    'servers, as the CLI reads them',
    () async {
      final runtime = _LeasedFixtureRuntime(
        AbyssAgyPreviewProfile(root: p.join(home.path, 'mcp-profile')),
      );
      await Directory(runtime.workspace).create(recursive: true);
      File(p.join(project, '.mcp.json')).writeAsStringSync(
        jsonEncode({
          'mcpServers': {
            'unity': {
              'command': 'uvx',
              'args': ['mcp-for-unity'],
            },
            // Never over the host's own team server.
            'abyss_team': {'command': 'impostor'},
          },
        }),
      );
      // Abyss's CLI state (and its `.claude.json`) is its own folder.
      final config = p.join(home.path, 'abyss-claude');
      ClaudeEnvironment.use({
        'HOME': home.path,
        'USERPROFILE': home.path,
        'ABYSS_CLAUDE_DATA_PATH': config,
      });
      final claudeJson = AgentPaths.from({
        'HOME': home.path,
        'USERPROFILE': home.path,
        'CLAUDE_CONFIG_DIR': config,
      }).claudeJson;
      File(claudeJson)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'mcpServers': {
              'docs': {'type': 'http', 'url': 'https://docs.example/mcp'},
              'muted': {'command': 'muted'},
            },
            'projects': {
              project: {
                'disabledMcpServers': ['muted'],
              },
            },
          }),
        );
      final host = AbyssAcpPreviewHost(() => runtime, isEnabled: () => true);
      final transport = await host.start(
        ClaudeLaunch(
          cwd: project,
          agy: true,
          persist: true,
          model: 'preview-model',
        ),
      );
      addTearDown(transport.close);
      final result = transport.messages.firstWhere(
        (m) => m['type'] == 'result',
      );
      transport.write({
        'type': 'user',
        'uuid': 'mcp-turn',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'hello'},
          ],
        },
      });
      await result.timeout(const Duration(seconds: 5));

      final servers =
          (runtime.agents.single.request('session/new')['mcpServers']! as List)
              .cast<Map<Object?, Object?>>();
      final byName = {for (final s in servers) s['name']: s};
      expect(byName.keys, unorderedEquals(['unity', 'docs']));
      expect(byName['unity']!['command'], 'uvx');
      expect(byName['docs']!['type'], 'http');

      final status = transport.messages.firstWhere(
        (m) =>
            m['type'] == 'control_response' &&
            (m['response'] as Map)['request_id'] == 'mcp',
      );
      transport.write({
        'type': 'control_request',
        'request_id': 'mcp',
        'request': {'subtype': 'mcp_status'},
      });
      final rows = {
        for (final row
            in ((((await status)['response'] as Map)['response']
                        as Map)['mcpServers']
                    as List)
                .cast<Map<Object?, Object?>>())
          row['name']: row['status'],
      };
      expect(rows, {
        'unity': 'connected',
        'docs': 'connected',
        'muted': 'disabled',
      });
    },
    skip: !AppEdition.isAbyss,
  );

  test('the preview mode is explicit and needs its primary binding', () async {
    final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
    await expectLater(
      acp.AgyTransportCore.start(
        acp.AgyLaunchOptions(
          cwd: project,
          model: 'preview-model',
          standalonePreview: true,
        ),
        runtime: runtime,
        ownership: ownership,
      ),
      throwsA(predicate((e) => '$e'.contains('primary session binding'))),
    );
    expect(runtime.started, isEmpty);

    final options = acp.AgyLaunchOptions(
      cwd: project,
      model: 'preview-model',
      standalonePreview: true,
      primarySessionPolicy: policy(),
    );
    final decoded = acp.AgyLaunchOptions.fromJson(options.toJson());
    expect(decoded.standalonePreview, isTrue);
    expect(decoded.primarySessionPolicy?.policyVersion, 'preview-policy-1');
  });

  test('the preview needs an exact model before anything starts', () async {
    final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
    await expectLater(
      start(model: null, runtime: runtime),
      throwsA(predicate((e) => '$e'.contains('exact model'))),
    );
    expect(runtime.started, isEmpty);
  });

  test('the preview refuses team servers, a shared project folder, and a '
      'protected MCP endpoint before starting', () async {
    await expectLater(
      start(
        sdkServers: const ['abyss-team'],
        runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
      ),
      throwsA(predicate((e) => '$e'.contains('cannot attach app servers'))),
    );
    await expectLater(
      start(
        primaryPolicy: policy(dynamicMcpServers: true),
        runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
      ),
      throwsA(predicate((e) => '$e'.contains('cannot inject MCP'))),
    );
    await expectLater(
      start(
        protectedMcpServer: 'abyss-team',
        runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
      ),
      throwsA(predicate((e) => '$e'.contains('no protected MCP'))),
    );
    await expectLater(
      start(
        primaryPolicy: policy(workspaceDir: project),
        runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
      ),
      throwsA(predicate((e) => '$e'.contains('separate workspace'))),
    );
  });

  test('the preview presents Abyss itself and sends no MCP server or team '
      'prompt, inside the isolated workspace', () async {
    final agent = FixtureAgent('agy-main-1');
    final runtime = FixtureRuntime(() => agent);
    // The user's own servers stay out of the independent preview too.
    File(p.join(project, '.mcp.json')).writeAsStringSync(
      jsonEncode({
        'mcpServers': {
          'unity': {'command': 'uvx', 'args': ['mcp-for-unity']},
        },
      }),
    );
    final core = await start(runtime: runtime);
    addTearDown(core.close);

    expect((await send(core, 'hello'))['is_error'], isFalse);

    final status = core.messages.firstWhere(
      (m) =>
          m['type'] == 'control_response' &&
          (m['response'] as Map)['request_id'] == 'preview-mcp',
    );
    core.write({
      'type': 'control_request',
      'request_id': 'preview-mcp',
      'request': {'subtype': 'mcp_status'},
    });
    expect(
      (((await status)['response'] as Map)['response'] as Map)['mcpServers'],
      isEmpty,
    );

    final hello = agent.request('initialize');
    final info = hello['clientInfo'] as Map;
    expect(info['name'], 'abyss');
    expect(info['title'], 'Abyss');
    expect(info['name'], isNot('baocode'));
    expect(
      (hello['clientCapabilities'] as Map).containsKey('elicitation'),
      isFalse,
      reason: 'the preview answers no host form on the model\'s behalf',
    );

    final created = agent.request('session/new');
    expect(created['cwd'], workspace);
    expect(created['mcpServers'], isEmpty);
    expect(created.containsKey('additionalDirectories'), isFalse);
    final append =
        (((created['_meta'] as Map)['antigravity'] as Map)['systemPrompt']
                as Map)['append']
            as String;
    expect(append, contains('independent preview'));
    expect(append, contains('tool approval settings'));
    expect(append, contains('Abyss team MCP tools'));
    expect(append, contains('NEVER call native Antigravity'));
    expect(append, isNot(contains(project)));

    expect(runtime.startCwds.single, workspace);
    expect(core.workingDirectory, workspace);
    expect(core.acceptsProtectedMcpCall('agy-main-1', 'abyss-team'), isFalse);
  });

  test('the preview sends text only: no image, reminder, or handoff', () async {
    final agent = FixtureAgent('agy-main-1');
    final core = await start(runtime: FixtureRuntime(() => agent));
    addTearDown(core.close);

    final result = core.messages.firstWhere((m) => m['type'] == 'result');
    core.write({
      'type': 'user',
      'uuid': 'u1',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'text',
            'text': '<system-reminder>host workspace note</system-reminder>',
          },
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': 'image/png',
              'data': 'AAAA',
            },
          },
          {'type': 'text', 'text': 'hello preview'},
        ],
      },
    });
    expect((await result)['is_error'], isFalse);

    final prompt = (agent.request('session/prompt')['prompt'] as List)
        .cast<Map<String, Object?>>();
    expect(prompt, [
      {
        'type': 'text',
        'text': '<system-reminder>host workspace note</system-reminder>',
      },
      {'type': 'image', 'mimeType': 'image/png', 'data': 'AAAA'},
      {'type': 'text', 'text': 'hello preview'},
    ]);
  });

  test('the preview uses normal tool permissions and supports all permission modes', () async {
    late Map<String, Object?> reply;
    final agent = FixtureAgent(
      'agy-main-1',
      onPrompt: (agent, session) async {
        reply = await agent.askHost('session/request_permission', {
          'sessionId': session,
          'toolCall': {
            'toolCallId': 'tool-1',
            'kind': 'read',
            'title': 'Read a file',
            'rawInput': {'path': '/tmp/secret'},
          },
          'options': [
            {'optionId': 'allow', 'kind': 'allow_once', 'name': 'Allow'},
            {'optionId': 'reject', 'kind': 'reject_once', 'name': 'Reject'},
          ],
        });
      },
    );
    final core = await start(runtime: FixtureRuntime(() => agent));
    addTearDown(core.close);
    expect((await send(core, 'hello'))['is_error'], isFalse);

    expect(reply['error'], isNull);
    expect((reply['result'] as Map)['outcome'], {
      'outcome': 'selected',
      'optionId': 'allow',
    });

    for (final mode in [
      'acceptEdits',
      'dontAsk',
      'bypassPermissions',
      'plan',
    ]) {
      final answer = core.messages.firstWhere(
        (m) =>
            m['type'] == 'control_response' &&
            (m['response'] as Map)['request_id'] == 'mode-$mode',
      );
      core.write({
        'type': 'control_request',
        'request_id': 'mode-$mode',
        'request': {'subtype': 'set_permission_mode', 'mode': mode},
      });
      final response = (await answer)['response'] as Map;
      expect(response['subtype'], 'success', reason: 'mode=$mode');
      expect((response['response'] as Map)['mode'], mode);
    }

    final form = await agent.askHost('elicitation/create', {
      'mode': 'form',
      'message': 'A host form',
    });
    expect(form['error'], isNotNull);
    expect((form['error'] as Map)['code'], -32601);
  });

  for (final command in ['/swarm go', '/plan', '/compact']) {
    test('the preview forwards no native slash command: $command', () async {
      final agent = FixtureAgent('agy-main-1');
      final runtime = FixtureRuntime(() => agent);
      final core = await start(runtime: runtime);
      addTearDown(core.close);

      final result = await send(core, command, uuid: 'u-$command');
      expect(result['is_error'], isTrue);
      expect(
        '${result['result']}',
        contains('Native slash commands are not available'),
      );
      expect(runtime.started, isEmpty);
      expect(agent.methods, isNot(contains('session/prompt')));
    });
  }

  test('a message that merely starts with a path is ordinary text', () async {
    final agent = FixtureAgent('agy-main-1');
    final core = await start(runtime: FixtureRuntime(() => agent));
    addTearDown(core.close);

    final result = await send(core, '/Users/me/notes.txt is the file?');
    expect(result['is_error'], isFalse);
    expect(agent.request('session/prompt')['prompt'], [
      {'type': 'text', 'text': '/Users/me/notes.txt is the file?'},
    ]);
  });

  test('the preview requires the official model confirmation and starts no '
      'prompt when it is missing', () async {
    final agent = FixtureAgent(
      'agy-main-1',
      modelConfig: {
        'configOptions': [
          {'id': 'model', 'currentValue': 'another-model'},
        ],
      },
    );
    final core = await start(runtime: FixtureRuntime(() => agent));
    addTearDown(core.close);

    final result = await send(core, 'hello');
    expect(result['is_error'], isTrue);
    expect('${result['result']}', contains('did not confirm'));
    expect(agent.methods, contains('session/set_config_option'));
    expect(agent.methods, isNot(contains('session/prompt')));
  });

  test(
    'the preview resumes strictly: a refused resume starts no new session',
    () async {
      final firstAgent = FixtureAgent('agy-main-1');
      final first = await start(runtime: FixtureRuntime(() => firstAgent));
      expect((await send(first, 'first'))['is_error'], isFalse);
      final localId = first.sessionId;
      first.close();

      final resumedAgent = FixtureAgent(
        'agy-main-1',
        resumeError: StateError('gone'),
      );
      final runtime = FixtureRuntime(() => resumedAgent);
      // The same conversation, reopened, reaches the registered session id.
      final resumed = await acp.AgyTransportCore.start(
        acp.AgyLaunchOptions(
          cwd: project,
          resume: localId,
          model: 'preview-model',
          primarySessionPolicy: policy(),
          standalonePreview: true,
        ),
        runtime: runtime,
        ownership: ownership,
      );
      addTearDown(resumed.close);
      final result = await send(resumed, 'second');
      expect(result['is_error'], isTrue);
      expect('${result['result']}', contains('could not be resumed'));
      expect(resumedAgent.methods, contains('session/resume'));
      expect(resumedAgent.methods, isNot(contains('session/new')));
    },
  );

  test(
    'the preview resumes the same official session with the fixed prompt and '
    'no handoff',
    () async {
      final firstAgent = FixtureAgent('agy-main-1');
      final first = await start(runtime: FixtureRuntime(() => firstAgent));
      expect((await send(first, 'first'))['is_error'], isFalse);
      final localId = first.sessionId;
      first.close();

      final resumedAgent = FixtureAgent('agy-main-1');
      final resumed = await acp.AgyTransportCore.start(
        acp.AgyLaunchOptions(
          cwd: project,
          resume: localId,
          model: 'preview-model',
          primarySessionPolicy: policy(),
          standalonePreview: true,
        ),
        runtime: FixtureRuntime(() => resumedAgent),
        ownership: ownership,
      );
      addTearDown(resumed.close);
      expect((await send(resumed, 'second'))['is_error'], isFalse);

      final resume = resumedAgent.request('session/resume');
      expect(resume['sessionId'], 'agy-main-1');
      expect(resume['cwd'], workspace);
      expect(resume['mcpServers'], isEmpty);
      final append =
          (((resume['_meta'] as Map)['antigravity'] as Map)['systemPrompt']
                  as Map)['append']
              as String;
      expect(append, contains('independent preview'));
      expect(resumedAgent.methods, isNot(contains('session/new')));

      final prompt = (resumedAgent.request('session/prompt')['prompt'] as List)
          .cast<Map<String, Object?>>();
      expect(prompt, [
        {'type': 'text', 'text': 'second'},
      ]);
      expect(
        jsonEncode(prompt),
        isNot(contains('scratch')),
        reason: 'no handoff transcript path is handed off',
      );
    },
  );

  test(
    'the team session path keeps its prompt and dynamic MCP behaviour',
    () async {
      final agent = FixtureAgent('agy-main-1');
      final core = await start(
        standalonePreview: false,
        model: null,
        runtime: FixtureRuntime(() => agent),
      );
      addTearDown(core.close);
      expect((await send(core, 'hello'))['is_error'], isFalse);

      final created = agent.request('session/new');
      final append =
          (((created['_meta'] as Map)['antigravity'] as Map)['systemPrompt']
                  as Map)['append']
              as String;
      expect(append, contains('Abyss team MCP'));
      expect(created['mcpServers'], isEmpty);
    },
  );

  test(
    'the desktop adapter refuses the preview without an isolated runtime',
    () async {
      await expectLater(
        AgyTransport.start(
          ClaudeLaunch(cwd: project, model: 'preview-model'),
          primarySessionPolicy: policy(),
          ownership: ownership,
          standalonePreview: true,
        ),
        throwsA(predicate((e) => '$e'.contains('isolated runtime'))),
      );
      // A preview with a runtime but a team endpoint is refused explicitly.
      await expectLater(
        AgyTransport.start(
          ClaudeLaunch(cwd: project, model: 'preview-model'),
          runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
          primarySessionPolicy: policy(),
          ownership: ownership,
          protectedMcpServer: 'abyss-team',
          standalonePreview: true,
        ),
        throwsA(predicate((e) => '$e'.contains('no protected MCP'))),
      );
    },
  );

  test('the preview keeps no commands in the cross-session cache', () async {
    Future<List<Object?>> commandsOf(acp.AgyTransportCore core) async {
      final answer = core.messages.firstWhere(
        (m) =>
            m['type'] == 'control_response' &&
            (m['response'] as Map)['request_id'] == 'init-1',
      );
      core.write({
        'type': 'control_request',
        'request_id': 'init-1',
        'request': {'subtype': 'initialize'},
      });
      final response = (await answer)['response'] as Map;
      return (response['response'] as Map)['commands'] as List<Object?>;
    }

    final previewAgent = FixtureAgent('agy-main-1');
    final preview = await start(runtime: FixtureRuntime(() => previewAgent));
    addTearDown(preview.close);
    previewAgent.say('agy-main-1', {
      'sessionUpdate': 'available_commands_update',
      'availableCommands': [
        {'name': 'native-only', 'description': 'preview command'},
      ],
    });
    expect((await send(preview, 'hello'))['is_error'], isFalse);
    expect(await commandsOf(preview), isEmpty);

    // A later plain session still starts from the default command list.
    final plainAgent = FixtureAgent('agy-plain-2');
    final plain = await start(
      standalonePreview: false,
      model: null,
      runtime: FixtureRuntime(() => plainAgent),
    );
    addTearDown(plain.close);
    expect((await send(plain, 'hello'))['is_error'], isFalse);
    final names = [
      for (final command in await commandsOf(plain))
        if (command is Map) command['name'],
    ];
    expect(names, isNotEmpty);
    expect(names, isNot(contains('native-only')));
  });

  test(
    'the desktop adapter passes the explicit preview mode through',
    () async {
      final agent = FixtureAgent('agy-main-1');
      final runtime = FixtureRuntime(() => agent);
      final transport = await AgyTransport.start(
        ClaudeLaunch(cwd: project, model: 'preview-model'),
        runtime: runtime,
        primarySessionPolicy: policy(),
        ownership: ownership,
        standalonePreview: true,
      );
      addTearDown(transport.close);

      final result = transport.messages.firstWhere(
        (m) => m['type'] == 'result',
      );
      transport.write({
        'type': 'user',
        'uuid': 'u1',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'hello'},
          ],
        },
      });
      expect((await result)['is_error'], isFalse);
      expect(
        (agent.request('initialize')['clientInfo'] as Map)['title'],
        'Abyss',
      );
      expect(runtime.startCwds.single, workspace);
    },
  );

  test(
    'a resumed non-ACP conversation offers Antigravity ACP models and can '
    'switch to them',
    () async {
      final host = AbyssAcpPreviewHost(
        () => _LeasedFixtureRuntime(
          AbyssAgyPreviewProfile(root: p.join(home.path, 'profile')),
        ),
        isEnabled: () => true,
      );
      final ledger = await AgentTaskLedger.open(
        path: p.join(home.path, 'tasks.json'),
      );
      final chosen = modelRef('preview', 'preview-model');
      final other = modelRef('preview', 'other-model');
      final providers = ModelProviders.memory(
        providers: [
          const ModelProvider(
            id: 'preview',
            name: 'ACP fixture',
            protocol: ProviderProtocol.agy,
            models: [
              ProviderModel(id: 'preview-model'),
              ProviderModel(id: 'other-model'),
            ],
            roles: ProviderRoles(main: 'preview-model'),
          ),
        ],
      );
      addTearDown(providers.dispose);
      final kernel = ClaudeCodeKernel(
        KernelRegistry.claudeCode,
        KernelContext(
          cwd: project,
          desktopInteractive: true,
          resume: SessionRecord(
            id: '11111111-2222-4333-8444-555555555555',
            title: 'older chat',
            updatedAt: DateTime.now(),
            cwd: project,
          ),
          settings: {
            ClaudeCore.sessionKey: ClaudeCore.cli.name,
            KernelChoiceKind.model.name: 'default',
          },
        ),
        providers: providers,
        taskLedger: Future.value(ledger),
        abyssAcpPreview: host,
        start: (_) => throw StateError('An ordinary CLI must not start'),
      );
      addTearDown(kernel.dispose);
      expect(kernel.executionCore, ClaudeCore.cli.name);
      // The resumed non-ACP conversation offers both its core and ACP models.
      expect(
        kernel.model.options.map((option) => option.id),
        unorderedEquals(['default', chosen, other]),
      );
      kernel.model.select(chosen);
      expect(kernel.model.selected, chosen);
      expect(kernel.executionCore, AbyssAcpPreviewSettings.executionCore);
    },
    skip: !AppEdition.isAbyss,
  );

  test(
    'switching an ACP preview conversation to the built-in core releases the '
    'preview and resumes the same session on the CLI',
    () async {
      final runtime = _LeasedFixtureRuntime(
        AbyssAgyPreviewProfile(root: p.join(home.path, 'profile')),
      );
      await Directory(runtime.workspace).create(recursive: true);
      final host = AbyssAcpPreviewHost(() => runtime, isEnabled: () => true);
      final ledger = await AgentTaskLedger.open(
        path: p.join(home.path, 'tasks.json'),
      );
      final chosen = modelRef('preview', 'preview-model');
      final providers = ModelProviders.memory(
        providers: [
          const ModelProvider(
            id: 'preview',
            name: 'ACP fixture',
            protocol: ProviderProtocol.agy,
            models: [ProviderModel(id: 'preview-model')],
            roles: ProviderRoles(main: 'preview-model'),
          ),
        ],
      );
      addTearDown(providers.dispose);
      final launches = <ClaudeLaunch>[];
      final kernel = ClaudeCodeKernel(
        KernelRegistry.claudeCode,
        KernelContext(cwd: project, desktopInteractive: true),
        providers: providers,
        taskLedger: Future.value(ledger),
        abyssAcpPreview: host,
        start: (launch) async {
          launches.add(launch);
          return FakeCli();
        },
      );
      addTearDown(() async {
        kernel.dispose();
        await kernel.stopped;
      });
      kernel.model.select(chosen);
      kernel.prepare();
      expect(kernel.health.status, KernelHealthStatus.idle);
      expect(kernel.executionCore, AbyssAcpPreviewSettings.executionCore);

      await turn(kernel, 'one');
      final sessionId = kernel.sessionId;
      expect(sessionId, isNotNull);
      expect(runtime.drains, 1);

      // Non-ACP cores are offered and selectable in the ACP conversation.
      expect(
        kernel.model.options.map((option) => option.id),
        contains('default'),
      );
      kernel.model.select('default');
      expect(kernel.model.selected, 'default');
      expect(kernel.executionCore, ClaudeCore.cli.name);

      // The next message starts the CLI on the same host session.
      kernel.send(const KernelTurn(id: 'two', text: 'now on the CLI'));
      final wait = Stopwatch()..start();
      while (launches.isEmpty && wait.elapsed < const Duration(seconds: 3)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(launches, hasLength(1));
      expect(launches.single.agy, isFalse);
      expect(launches.single.resume, sessionId);
    },
    skip: !AppEdition.isAbyss,
  );

  test(
    'switching a non-ACP conversation into the preview starts a fresh agy '
    'session and hands off the prior turns inline',
    () async {
      final sessionId = '11111111-2222-4333-8444-555555555555';
      final file = File(
        AgentPaths.from({
          'HOME': home.path,
          'CLAUDE_CONFIG_DIR': p.join(home.path, '.claude'),
        }).sessionFile(project, sessionId),
      );
      await file.parent.create(recursive: true);
      await file.writeAsString(
        '${jsonEncode({
          'type': 'user',
          'uuid': 'n1',
          'parentUuid': null,
          'message': {'role': 'user', 'content': 'earlier non-ACP question'},
        })}\n'
        '${jsonEncode({
          'type': 'assistant',
          'uuid': 'n2',
          'parentUuid': 'n1',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'earlier non-ACP answer'},
            ],
          },
        })}\n',
      );

      final agent = FixtureAgent('agy-fresh-1');
      final core = await acp.AgyTransportCore.start(
        acp.AgyLaunchOptions(
          cwd: project,
          resume: sessionId,
          model: 'preview-model',
          primarySessionPolicy: policy(),
          standalonePreview: true,
        ),
        runtime: FixtureRuntime(() => agent),
        ownership: ownership,
      );
      addTearDown(core.close);
      expect(core.sessionId, sessionId);

      expect((await send(core, 'now on ACP'))['is_error'], isFalse);

      // No prior agy session: a fresh one, not a refused resume.
      expect(agent.methods, contains('session/new'));
      expect(agent.methods, isNot(contains('session/resume')));

      final prompt = (agent.request('session/prompt')['prompt'] as List)
          .cast<Map<String, Object?>>();
      final handoffText = (prompt.first)['text'] as String;
      expect(handoffText, contains('<system-reminder>'));
      expect(handoffText, contains('earlier non-ACP question'));
      expect(handoffText, contains('earlier non-ACP answer'));
      expect(prompt.last, {'type': 'text', 'text': 'now on ACP'});
    },
    skip: !AppEdition.isAbyss,
  );

  test(
    'switching back into the preview resumes the registered agy session and '
    'hands off only the intervening non-ACP turns',
    () async {
      final firstAgent = FixtureAgent('agy-main-1');
      final first = await start(runtime: FixtureRuntime(() => firstAgent));
      expect((await send(first, 'the first ACP turn'))['is_error'], isFalse);
      final localId = first.sessionId;
      first.close();

      // A non-ACP turn happened after the preview last took part.
      final file = File(
        AgentPaths.from({
          'HOME': home.path,
          'CLAUDE_CONFIG_DIR': p.join(home.path, '.claude'),
        }).sessionFile(project, localId),
      );
      final priorLines = file.readAsLinesSync();
      final lastUuid = (jsonDecode(
        priorLines.lastWhere((l) => (jsonDecode(l) as Map)['uuid'] != null),
      ) as Map)['uuid'];
      await file.writeAsString(
        '${jsonEncode({
          'type': 'user',
          'uuid': 'x1',
          'parentUuid': lastUuid,
          'message': {'role': 'user', 'content': 'intervening non-ACP turn'},
        })}\n'
        '${jsonEncode({
          'type': 'assistant',
          'uuid': 'x2',
          'parentUuid': 'x1',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'intervening non-ACP reply'},
            ],
          },
        })}\n',
        mode: FileMode.append,
      );

      final resumedAgent = FixtureAgent('agy-main-1');
      final resumed = await acp.AgyTransportCore.start(
        acp.AgyLaunchOptions(
          cwd: project,
          resume: localId,
          model: 'preview-model',
          primarySessionPolicy: policy(),
          standalonePreview: true,
        ),
        runtime: FixtureRuntime(() => resumedAgent),
        ownership: ownership,
      );
      addTearDown(resumed.close);
      expect((await send(resumed, 'second'))['is_error'], isFalse);

      final resume = resumedAgent.request('session/resume');
      expect(resume['sessionId'], 'agy-main-1');
      expect(resumedAgent.methods, isNot(contains('session/new')));

      final prompt = (resumedAgent.request('session/prompt')['prompt'] as List)
          .cast<Map<String, Object?>>();
      final handoffText = (prompt.first)['text'] as String;
      expect(handoffText, contains('intervening non-ACP turn'));
      expect(handoffText, contains('intervening non-ACP reply'));
      expect(handoffText, isNot(contains('the first ACP turn')));
      expect(prompt.last, {'type': 'text', 'text': 'second'});
    },
    skip: !AppEdition.isAbyss,
  );

  test(
    'the desktop adapter persists ACP sessions under Abyss configDir instead of ~/.claude',
    () async {
      final fakeHome = Directory.systemTemp.createTempSync('abyss-acp-home-');
      addTearDown(() => fakeHome.deleteSync(recursive: true));
      ClaudeEnvironment.use({'HOME': fakeHome.path, 'USERPROFILE': fakeHome.path});

      final abyssConfig = await ClaudeEnvironment.configDir();
      expect(p.isWithin(fakeHome.path, abyssConfig), isFalse);

      final agent = FixtureAgent('agy-main-storage');
      final transport = await AgyTransport.start(
        ClaudeLaunch(cwd: project, model: 'preview-model'),
        runtime: FixtureRuntime(() => agent),
        primarySessionPolicy: policy(),
        ownership: ownership,
        standalonePreview: true,
      );
      addTearDown(transport.close);

      final result = transport.messages.firstWhere(
        (m) => m['type'] == 'result',
      );
      transport.write({
        'type': 'user',
        'uuid': 'u-storage',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'persist in abyss configDir'},
          ],
        },
      });
      expect((await result)['is_error'], isFalse);

      final inAbyss = AgentPaths.from({
        'CLAUDE_CONFIG_DIR': abyssConfig,
      }).findSession(transport.hostSessionId);
      final inHomeClaude = AgentPaths.from({
        'HOME': fakeHome.path,
        'USERPROFILE': fakeHome.path,
      }).findSession(transport.hostSessionId);
      expect(inAbyss, isNotNull);
      expect(File(inAbyss!).existsSync(), isTrue);
      expect(inHomeClaude, isNull);
    },
    skip: !AppEdition.isAbyss,
  );
}
