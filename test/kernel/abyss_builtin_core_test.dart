import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/claude_code/dart_core_transport_io.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/settings/abyss_workbench_settings.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

class _MockBuiltinTransport implements ClaudeCodeTransport {
  final StreamController<Map<String, Object?>> _out =
      StreamController.broadcast();
  final List<Map<String, Object?>> written = [];
  bool closed = false;
  bool hooksApplied = true;
  List<String> capabilities = const [
    'interrupt_send_now_v1',
    'ui_surface_v1',
    'agent_approval_v1',
    'agent_retry_v1',
  ];

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  void push(Map<String, Object?> message) => _out.add(message);

  Map<String, Object?>? initRequest;

  List<Map<String, Object?>> get controlResponses => [
    for (final m in written)
      if (m['type'] == 'control_response')
        ((m['response'] as Map)['response'] as Map).cast<String, Object?>(),
  ];

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    if (message['type'] != 'control_request') return;
    final request = (message['request'] as Map).cast<String, Object?>();
    if (request['subtype'] == 'initialize') {
      initRequest = request;
      push({
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': message['request_id'],
          'response': {
            'commands': const <Object?>[],
            'models': const <Object?>[],
            'current_permission_mode': 'default',
            'hooks_applied': hooksApplied,
            'capabilities': capabilities,
          },
        },
      });
    } else {
      push({
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': message['request_id'],
          'response': const <String, Object?>{},
        },
      });
    }
  }

  @override
  void close() {
    closed = true;
    if (!_out.isClosed) unawaited(_out.close());
  }

  @override
  Future<void> get exited async {}
}

KernelDescriptor _descriptor() => KernelDescriptor(
  id: 'claude-code',
  label: 'Claude Code',
  icon: Icons.terminal,
  description: 'Test',
  create: (_) => throw UnimplementedError(),
);

ModelProviders _providersWithPool() => ModelProviders.memory(
  providers: [
    ModelProvider.fromJson({
      'id': 'p1',
      'name': 'Custom',
      'protocol': 'anthropic',
      'baseUrl': 'http://127.0.0.1:9999',
      'models': [
        {'id': 'main-m', 'enabled': true},
        {'id': 'child-m', 'enabled': true},
      ],
    })!,
  ],
);

void main() {
  group('Built-in core selection, persistence, and Abyss unified approval', () {
    late ClaudeCore activeCore;
    late bool automatic;
    late int concurrency;
    late CoreSystemPrompt promptSetting;

    setUp(() {
      activeCore = ClaudeCore.cli;
      automatic = false;
      concurrency = 2;
      promptSetting = const CoreSystemPrompt();
      ClaudeCore.current = () => activeCore;
      AbyssWorkbenchSettings.automatic = () => automatic;
      AbyssWorkbenchSettings.autoDispatchConcurrency = () => concurrency;
      CoreSystemPrompt.current = () => promptSetting;
    });

    tearDown(() {
      ClaudeCore.current = () => ClaudeCore.fallback;
      AbyssWorkbenchSettings.automatic = () => false;
      AbyssWorkbenchSettings.autoDispatchConcurrency = () => 16;
      CoreSystemPrompt.current = () => const CoreSystemPrompt();
    });

    test(
      'existing resumed Abyss session stays on CLI even when global setting switches to built-in',
      () async {
        activeCore = ClaudeCore.builtin;
        final providers = _providersWithPool();
        ClaudeLaunch? captured;
        final transport = _MockBuiltinTransport();
        final kernel = ClaudeCodeKernel(
          _descriptor(),
          KernelContext(
            cwd: Directory.current.path,
            resume: SessionRecord(
              id: 'old-session-1',
              cwd: Directory.current.path,
              title: 'Legacy',
              updatedAt: DateTime.now(),
            ),
            settings: {
              KernelChoiceKind.model.name: modelRef('p1', 'main-m'),
            },
          ),
          providers: providers,
          providerEnvironment: (_, _) async => const {
            'ANTHROPIC_BASE_URL': 'http://127.0.0.1:9999',
            'ANTHROPIC_AUTH_TOKEN': 'k',
          },
          start: (launch) async {
            captured = launch;
            return transport;
          },
        );
        addTearDown(kernel.dispose);

        if (AppEdition.isAbyss) {
          expect(kernel.executionCore, 'cli');
          expect(kernel.executionCoreLabel, 'Claude Code CLI');
        }
        kernel.send(const KernelTurn(id: 't1', text: 'hello'));
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(captured, isNotNull);
        if (AppEdition.isAbyss) {
          expect(captured!.core, ClaudeCore.cli);
          // CLI registers Agent|Task|SendMessage hook matcher.
          final preHooks =
              (transport.initRequest?['hooks'] as Map?)?['PreToolUse'] as List?;
          expect(
            preHooks?.any((h) => (h as Map)['matcher'] == 'Agent|Task|SendMessage'),
            isTrue,
          );
        }
      },
    );

    test(
      'new session started on built-in core locks to builtin, avoids double approval, and gates SendMessage',
      () async {
        activeCore = ClaudeCore.builtin;
        final providers = _providersWithPool();
        await providers.setSubagentPool([modelRef('p1', 'child-m')]);
        final temp = await Directory.systemTemp.createTemp('abyss-builtin-');
        addTearDown(() async {
          if (temp.existsSync()) await temp.delete(recursive: true);
        });
        final ledger = await AgentTaskLedger.open(
          path: '${temp.path}/agent-tasks.json',
        );

        ClaudeLaunch? captured;
        final transport = _MockBuiltinTransport();
        final kernel = ClaudeCodeKernel(
          _descriptor(),
          KernelContext(
            cwd: temp.path,
            settings: {
              KernelChoiceKind.model.name: modelRef('p1', 'main-m'),
            },
          ),
          providers: providers,
          taskLedger: Future.value(ledger),
          providerEnvironment: (_, _) async => const {
            'ANTHROPIC_BASE_URL': 'http://127.0.0.1:9999',
            'ANTHROPIC_AUTH_TOKEN': 'k',
          },
          start: (launch) async {
            captured = launch;
            return transport;
          },
        );
        addTearDown(kernel.dispose);

        expect(kernel.executionCore, 'builtin');
        expect(kernel.executionCoreLabel, 'Built-in Core');

        final requests = <AgentApprovalRequest>[];
        final sub = kernel.events.listen((event) {
          if (event is InteractionRequested &&
              event.request is AgentApprovalRequest) {
            requests.add(event.request as AgentApprovalRequest);
          }
        });
        addTearDown(sub.cancel);

        kernel.send(const KernelTurn(id: 't1', text: 'work'));
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(captured?.core, ClaudeCore.builtin);

        // Changing global setting back to CLI must NOT change the locked session.
        activeCore = ClaudeCore.cli;
        expect(kernel.executionCore, 'builtin');

        if (AppEdition.isAbyss) {
          // Built-in core registers SendMessage hook only (Agent goes through
          // can_use_agent so the user is never prompted twice).
          final preHooks =
              (transport.initRequest?['hooks'] as Map?)?['PreToolUse'] as List?;
          expect(
            preHooks?.any((h) => (h as Map)['matcher'] == 'SendMessage'),
            isTrue,
          );
          expect(
            preHooks?.any((h) => (h as Map)['matcher'] == 'Agent|Task|SendMessage'),
            isFalse,
          );
          expect(captured?.env?['BAOCODE_SUBAGENT_CONCURRENCY'], '2');

          // Built-in core sends can_use_agent for Agent tool -> single prompt.
          transport.push({
            'type': 'control_request',
            'request_id': 'req-agent-1',
            'request': {
              'subtype': 'can_use_agent',
              'tool_name': 'Agent',
              'tool_use_id': 'toolu_1',
              'description': 'Inspect tests',
              'prompt': 'Check test coverage',
              'model': 'child-m',
              'models': ['child-m'],
            },
          });
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(requests, hasLength(1));
          expect(requests.single.id, 'req-agent-1');

          // Manual denial responds with behavior: deny.
          kernel.answer(
            'req-agent-1',
            const ApprovalAnswer(ApprovalDecision.deny, message: 'No thanks'),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(transport.controlResponses.last['behavior'], 'deny');

          // Automatic dispatch enforces pool & concurrency on can_use_agent.
          automatic = true;
          concurrency = 1;
          transport.push({
            'type': 'control_request',
            'request_id': 'req-auto-1',
            'request': {
              'subtype': 'can_use_agent',
              'tool_name': 'Agent',
              'tool_use_id': 'toolu_2',
              'description': 'Auto task 1',
              'prompt': 'Run task 1',
              'model': 'child-m',
              'models': ['child-m'],
            },
          });
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(transport.controlResponses.last['behavior'], 'allow');
          expect(
            transport.controlResponses.last['approval_status'],
            'automatic',
          );

          // Second concurrent dispatch hits limit=1 and is denied.
          transport.push({
            'type': 'control_request',
            'request_id': 'req-auto-2',
            'request': {
              'subtype': 'can_use_agent',
              'tool_name': 'Agent',
              'tool_use_id': 'toolu_3',
              'description': 'Auto task 2',
              'prompt': 'Run task 2',
              'model': 'child-m',
              'models': ['child-m'],
            },
          });
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(transport.controlResponses.last['behavior'], 'deny');
        }
      },
    );

    test(
      'bao_agent AgentEngine reports hooks_applied: true when initialized with hooks',
      () async {
        final temp = await Directory.systemTemp.createTemp('abyss-engine-');
        addTearDown(() async {
          if (temp.existsSync()) await temp.delete(recursive: true);
        });
        final initResp = Completer<Map<String, Object?>>();
        final engine = AgentEngine(
          EngineOptions(
            cwd: temp.path,
            persist: false,
            productName: AppEdition.name,
            environment: const {},
          ),
          send: (message) {
            if (message['type'] == 'control_response' &&
                (message['response'] as Map?)?['request_id'] ==
                    'init-engine-1' &&
                !initResp.isCompleted) {
              initResp.complete(message);
            }
          },
        );
        addTearDown(engine.close);

        engine.receive({
          'type': 'control_request',
          'request_id': 'init-engine-1',
          'request': {
            'subtype': 'initialize',
            'hooks': {
              'PreToolUse': [
                {
                  'matcher': 'SendMessage',
                  'hookCallbackIds': ['baocode-approve-agent'],
                },
              ],
            },
          },
        });
        final resp = await initResp.future.timeout(const Duration(seconds: 5));
        final payload =
            ((resp['response'] as Map)['response'] as Map)
                .cast<String, Object?>();
        expect(payload['hooks_applied'], isTrue);
        expect(payload['capabilities'], contains('agent_approval_v1'));
      },
    );

    test(
      'DartCoreTransport.engineOptions honors CoreSystemPrompt default/append/replace and productName',
      () async {
        final temp = await Directory.systemTemp.createTemp('abyss-prompt-');
        addTearDown(() async {
          if (temp.existsSync()) await temp.delete(recursive: true);
        });

        promptSetting = const CoreSystemPrompt(
          mode: CoreSystemPromptMode.append,
          text: 'Always reply concisely.',
        );
        final appended = await DartCoreTransport.engineOptions(
          ClaudeLaunch(cwd: temp.path),
        );
        expect(appended.productName, AppEdition.name);
        expect(appended.coreSystemPrompt, isNull);
        expect(appended.appendSystemPrompt, contains('Always reply concisely.'));

        promptSetting = const CoreSystemPrompt(
          mode: CoreSystemPromptMode.replace,
          text: 'Custom Abyss core prompt.',
        );
        final replaced = await DartCoreTransport.engineOptions(
          ClaudeLaunch(cwd: temp.path),
        );
        expect(replaced.coreSystemPrompt, 'Custom Abyss core prompt.');
        expect(
          replaced.appendSystemPrompt,
          isNot(contains('Custom Abyss core prompt.')),
        );

        // Bots with ownPrompt ignore CoreSystemPrompt.
        final bot = await DartCoreTransport.engineOptions(
          ClaudeLaunch(cwd: temp.path, ownPrompt: true, instructions: 'Bot only'),
        );
        expect(bot.coreSystemPrompt, isNull);
        expect(bot.systemPrompt, 'Bot only');
      },
    );
  });
}
