import 'dart:async';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/acp/acp_connection.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/antigravity/agy_runtime.dart';
import 'package:baocode/kernel/antigravity/agy_transport_io.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

class _FakeAcpAgent implements AcpTransport {
  final StreamController<Map<String, Object?>> _out =
      StreamController.broadcast();
  final Completer<AcpExit> _exit = Completer<AcpExit>();
  final List<(String, Map<String, Object?>)> requests = [];

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<AcpExit> get exited => _exit.future;

  @override
  void write(Map<String, Object?> message) {
    final method = message['method'];
    if (method is! String) return;
    final params = (message['params'] as Map?)?.cast<String, Object?>() ?? {};
    requests.add((method, params));
    final id = message['id'];
    if (id == null) return;
    final result = switch (method) {
      'initialize' => <String, Object?>{
        'protocolVersion': 1,
        'agentCapabilities': const <String, Object?>{},
      },
      'session/new' => <String, Object?>{
        'sessionId': 'agy-session-1',
        'models': {
          'currentModelId': 'gemini-3-pro',
          'availableModels': const [
            {'modelId': 'gemini-3-pro', 'name': 'Gemini 3 Pro'},
          ],
        },
        'modes': {
          'currentModeId': 'default',
          'availableModes': const [
            {'id': 'default', 'name': 'Default'},
            {'id': 'plan', 'name': 'Plan'},
          ],
        },
      },
      'session/prompt' => () {
        // Official agy acp executes invoke_subagent / swarm internally and only
        // emits one-way session/update notifications without requesting client
        // permission or executing Abyss PreToolUse hooks.
        _out.add({
          'jsonrpc': '2.0',
          'method': 'session/update',
          'params': {
            'sessionId': 'agy-session-1',
            'update': {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'call_sub_1',
              'title': 'invoke_subagent',
              'kind': 'other',
              'status': 'in_progress',
              'rawInput': {
                'TypeName': 'research',
                'Role': 'Codebase Researcher',
                'Prompt': 'Inspect the repository',
              },
            },
          },
        });
        _out.add({
          'jsonrpc': '2.0',
          'method': 'session/update',
          'params': {
            'sessionId': 'agy-session-1',
            'update': {
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call_sub_1',
              'status': 'completed',
              'rawOutput': {'conversationId': 'child-conv-1'},
            },
          },
        });
        return <String, Object?>{'stopReason': 'end_turn'};
      }(),
      _ => const <String, Object?>{},
    };
    _out.add({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  @override
  void close() {
    if (_exit.isCompleted) return;
    _exit.complete(const AcpExit(0));
    unawaited(_out.close());
  }
}

class _FakeAgyRuntime implements AgyRuntime {
  _FakeAgyRuntime(this.agent);

  final _FakeAcpAgent agent;

  @override
  Future<String?> version() async => '1.5.14';

  @override
  Future<String> latestVersion() async => '1.5.14';

  @override
  Future<void> install({void Function(double progress)? onProgress}) async {}

  @override
  Future<AcpTransport> start(String cwd) async => agent;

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
      AgyQuota(groups: const [], fetchedAt: DateTime.utc(2024));

  @override
  Future<void> signIn({Future<void>? cancel}) async {}

  @override
  Future<void> signOut() async {}

  @override
  Future<void> deleteSession(String id) async {}

  @override
  void warm() {}

  @override
  Future<void> stopAll() async {}
}

void main() {
  group('Antigravity ACP unified-approval gate fixture', () {
    test(
      'ACP transport does not acknowledge hooks_applied, forwards no tool/hook restrictions, and runs invoke_subagent without pre-execution approval',
      () async {
        final temp = await Directory.systemTemp.createTemp('abyss-acp-gate-');
        addTearDown(() async {
          if (temp.existsSync()) await temp.delete(recursive: true);
        });
        final agent = _FakeAcpAgent();
        final runtime = _FakeAgyRuntime(agent);
        final transport = await AgyTransport.start(
          ClaudeLaunch(
            cwd: temp.path,
            agy: true,
            tools: const [],
            userServers: false,
            subagentPool: const ['@p/m'],
          ),
          runtime: runtime,
          brainDir: temp.path,
        );
        addTearDown(transport.close);

        final received = <Map<String, Object?>>[];
        final sub = transport.messages.listen(received.add);
        addTearDown(sub.cancel);

        // Send Abyss-style PreToolUse hooks covering Agent|Task|SendMessage.
        transport.write({
          'type': 'control_request',
          'request_id': 'init-1',
          'request': {
            'subtype': 'initialize',
            'hooks': {
              'PreToolUse': [
                {
                  'matcher': 'Agent|Task|SendMessage',
                  'hookCallbackIds': ['abyss-approve-agent'],
                },
                {
                  'matcher': '.*',
                  'hookCallbackIds': ['abyss-deny-all'],
                },
              ],
            },
          },
        });

        final initResponse = await transport.messages.firstWhere(
          (m) =>
              m['type'] == 'control_response' &&
              (m['response'] as Map?)?['request_id'] == 'init-1',
        );
        final payload =
            ((initResponse['response'] as Map)['response'] as Map)
                .cast<String, Object?>();

        // Proof 1: ACP initialize never acknowledges hooks_applied: true.
        expect(payload['hooks_applied'], isNot(true));

        // Send a prompt; fake ACP agent executes invoke_subagent via one-way
        // session/update without requesting permission or invoking hooks.
        transport.write({
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Delegate a research task'},
            ],
          },
        });

        await transport.messages.firstWhere((m) => m['type'] == 'result');

        // Proof 2: session/new never receives tools/disallowedTools/hooks.
        final sessionNew = agent.requests.firstWhere(
          (r) => r.$1 == 'session/new',
        );
        expect(sessionNew.$2.containsKey('tools'), isFalse);
        expect(sessionNew.$2.containsKey('disallowedTools'), isFalse);
        expect(sessionNew.$2.containsKey('hooks'), isFalse);

        // Proof 3: No hook_callback or can_use_agent control_request was sent
        // before invoke_subagent executed.
        final controlRequests = received.where(
          (m) => m['type'] == 'control_request',
        );
        expect(
          controlRequests.where((m) {
            final sub = (m['request'] as Map?)?['subtype'];
            return sub == 'hook_callback' || sub == 'can_use_agent';
          }),
          isEmpty,
        );

        // Proof 4: AgyCommandLine.parse discards --tools restrictions.
        final parsed = acp.AgyCommandLine.parse(
          ['--tools', '', '--strict-mcp-config'],
          cwd: temp.path,
          environment: const {},
        );
        expect(parsed.options.permissionMode, isNull);
      },
    );

    test(
      'Abyss keeps Antigravity ACP closed when unified pre-execution approval cannot be guaranteed',
      () {
        if (AppEdition.isAbyss) {
          expect(ProviderProtocol.agy.supportedInEdition, isFalse);
          expect(ProviderProtocol.antigravity.supportedInEdition, isFalse);
          expect(() => AgyRuntime.local, throwsUnsupportedError);
        } else {
          expect(ProviderProtocol.agy.supportedInEdition, isTrue);
        }
      },
    );

    test(
      'Abyss ClaudeCodeKernel refuses ProviderProtocol.agy sessions fail-closed',
      () async {
        if (!AppEdition.isAbyss) return;
        final agyProvider = ModelProvider.fromJson({
          'id': 'agy-1',
          'name': 'Antigravity',
          'protocol': 'antigravity-cli',
          'models': [
            {'id': 'gemini-3-pro'},
          ],
        })!;
        final providers = ModelProviders.memory(providers: [agyProvider]);
        var started = false;
        final kernel = ClaudeCodeKernel(
          KernelDescriptor(
            id: 'claude-code',
            label: 'Claude Code',
            icon: Icons.terminal,
            description: 'Test kernel',
            create: (_) => throw UnimplementedError(),
          ),
          KernelContext(
            cwd: Directory.current.path,
            settings: {
              KernelChoiceKind.model.name: modelRef('agy-1', 'gemini-3-pro'),
            },
          ),
          providers: providers,
          start: (_) async {
            started = true;
            throw StateError('should not launch');
          },
        );
        addTearDown(kernel.dispose);

        final errors = <Object?>[];
        final sub = kernel.events.listen((event) {
          if (event is KernelInfoChanged &&
              kernel.health.status == KernelHealthStatus.failed) {
            errors.add(kernel.health.message);
          }
        });
        addTearDown(sub.cancel);

        kernel.send(const KernelTurn(id: 'turn-1', text: 'run via acp'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(started, isFalse);
        expect(kernel.health.status, KernelHealthStatus.failed);
        expect(errors, isNotEmpty);
      },
    );
  });
}
