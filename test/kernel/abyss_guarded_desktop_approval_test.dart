import 'dart:async';
import 'dart:io';

import 'package:baocode/chat/chat_screen.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/panels/agent_approval_dialog.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/abyss_team_dispatch.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show FakeCli;

void main() {
  testWidgets(
    'the guarded ACP broker uses the existing ChatScreen modal to pick a worker model',
    (tester) async {
      final broker = Completer<AbyssTeamApprove>();
      final transport = FakeCli(
        answers: {
          'initialize': {'commands': <Object>[]},
        },
      );
      late ClaudeCodeKernel kernel;
      late KernelDescriptor descriptor;
      late Directory root;
      late AgentTaskLedger ledger;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('abyss-approval-ui-');
        ledger = await AgentTaskLedger.open(path: p.join(root.path, 'tasks'));
      });
      addTearDown(() => root.delete(recursive: true));
      descriptor = KernelDescriptor(
        id: 'claude-code',
        label: 'Acceptance',
        icon: Icons.terminal,
        description: '',
        create: (context) => kernel = ClaudeCodeKernel(
          descriptor,
          context,
          start: (_) async => fail('No ordinary transport fallback'),
          providers: ModelProviders.memory(providers: const []),
          taskLedger: Future.value(ledger),
          guardedAcp: (_, _, approve, _) async {
            broker.complete(approve);
            return transport;
          },
        ),
      );
      final session = ChatSession(
        kernel: descriptor,
        kernels: [descriptor],
        kernelContext: KernelContext(cwd: root.path),
        historyCount: 0,
      );
      addTearDown(session.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(body: ChatScreen(session: session)),
        ),
      );
      kernel.send(const KernelTurn(id: 'turn', text: 'test'));
      await tester.pumpAndSettle();
      final approve = await broker.future;
      const request = AgentApprovalRequest(
        id: 'abyss-dispatch:modal',
        title: 'Run isolated worker?',
        description: 'Test approved dispatch',
        prompt: 'Echo PING',
        agentType: 'CLI',
        model: 'claude-opus-5-5',
        models: ['claude-opus-5-5', 'claude-haiku-5-5'],
      );
      final decision = approve(request.id, request, Completer<void>().future);
      await tester.pumpAndSettle();
      expect(find.byType(AgentApprovalDialog), findsOneWidget);
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Haiku 5.5').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start agent'));
      await tester.pumpAndSettle();
      final result = await decision;
      expect(result.decision, ApprovalDecision.allowOnce);
      expect(result.model, 'claude-haiku-5-5');
    },
    skip: !AppEdition.isAbyss,
  );

  test('guarded ACP dispatch emits real desktop approval and returns the selected model', () async {
    final root = await Directory.systemTemp.createTemp('abyss-approval-');
    addTearDown(() => root.delete(recursive: true));
    final state = AgentTaskLedger.open(path: p.join(root.path, 'tasks.json'));
    final transport = FakeCli(
      answers: {
        'initialize': {'commands': <Object>[]},
      },
    );
    final broker = Completer<AbyssTeamApprove>();
    final kernel = ClaudeCodeKernel(
      KernelDescriptor(
        id: 'claude-code',
        label: 'Test',
        icon: Icons.terminal,
        description: 'Test',
        create: (_) => throw UnimplementedError(),
      ),
      KernelContext(cwd: root.path),
      start: (_) async =>
          fail('Guarded ACP must not fall back to ordinary CLI'),
      providers: ModelProviders.memory(providers: const []),
      taskLedger: state,
      guardedAcp: (launch, ledger, approve, _) async {
        expect(launch.agy, isTrue);
        expect(launch.permissionMode, 'default');
        expect(launch.sdkServers, isEmpty);
        expect(ledger, same(await state));
        broker.complete(approve);
        return transport;
      },
    );
    addTearDown(kernel.dispose);
    await kernel.refreshUsage();
    expect(broker.isCompleted, isFalse);
    kernel.send(const KernelTurn(id: 'user-turn', text: 'test approval'));
    final approve = await broker.future;
    await pumpEventQueue();
    expect(transport.users, hasLength(1));
    transport.push({
      'type': 'control_request',
      'request_id': 'unowned-agent-request',
      'request': {
        'subtype': 'can_use_agent',
        'description': 'Synthetic request',
      },
    });
    await pumpEventQueue();
    expect(
      transport.written,
      contains(
        isA<Map>().having(
          (message) => message['response'],
          'response',
          containsPair('request_id', 'unowned-agent-request'),
        ),
      ),
    );
    expect(
      transport.written.last['response'],
      containsPair('subtype', 'error'),
    );
    const key = 'abyss-dispatch:fixture';
    const request = AgentApprovalRequest(
      id: key,
      title: 'Approve task',
      description: 'Echo',
      prompt: 'Echo PING',
      agentType: 'CLI',
      model: 'first',
      models: ['first', 'second'],
    );
    final seen = kernel.events.where((e) => e is InteractionRequested).first;
    final approved = approve(key, request, Completer<void>().future);
    expect((await seen as InteractionRequested).request, same(request));
    kernel.answer(
      key,
      const ApprovalAnswer(ApprovalDecision.allowOnce, model: 'second'),
    );
    expect((await approved).model, 'second');
    final cancel = Completer<void>();
    final pending = approve(key, request, cancel.future);
    cancel.complete();
    expect((await pending).decision, ApprovalDecision.deny);
    final closed = approve(key, request, Completer<void>().future);
    kernel.dispose();
    expect((await closed).decision, ApprovalDecision.deny);
  }, skip: !AppEdition.isAbyss);
}
