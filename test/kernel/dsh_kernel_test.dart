import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/dsh/dsh_kernel.dart';
import 'package:baocode/kernel/dsh/mock_dsh_transport.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

KernelDescriptor _descriptor() => KernelDescriptor(
  id: 'dsh',
  label: 'DeepSeek Harness',
  icon: Icons.psychology_alt_rounded,
  description: 'DeepSeek Harness',
  create: (_) => throw UnimplementedError(),
);

DshKernel _kernel(MockDshTransport transport) => DshKernel(
  _descriptor(),
  const KernelContext(cwd: 'C:/workspace'),
  () async => transport,
);

void main() {
  test('translates ACP updates and asks leave to run a command', () async {
    final transport = MockDshTransport();
    final kernel = _kernel(transport);
    final events = <KernelEvent>[];
    kernel.events.listen(events.add);
    addTearDown(kernel.dispose);

    kernel.send(const KernelTurn(id: 't1', text: 'run it'));
    await pumpEventQueue();
    expect(
      transport.written.map((message) => message['method']).whereType<String>(),
      ['initialize', 'session/new', 'session/prompt'],
    );

    transport.pushUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'messageId': 'm1',
      'content': {'type': 'text', 'text': 'Hel'},
    });
    transport.pushUpdate({
      'sessionUpdate': 'agent_message_chunk',
      'messageId': 'm1',
      'content': {'type': 'text', 'text': 'lo'},
    });
    transport.pushUpdate({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'c1',
      'title': 'pwsh',
      'kind': 'execute',
      'status': 'in_progress',
      'rawInput': {'command': 'echo hi', 'description': 'Echo'},
    });
    transport.push({
      'jsonrpc': '2.0',
      'id': 7,
      'method': 'session/request_permission',
      'params': {
        'sessionId': 'dsh-session',
        'toolCall': {'toolCallId': 'c1'},
        'options': [
          {
            'optionId': 'allow-once',
            'name': 'Allow once',
            'kind': 'allow_once',
          },
          {'optionId': 'reject-once', 'name': 'Reject', 'kind': 'reject_once'},
        ],
      },
    });
    await pumpEventQueue();

    final approval =
        events.whereType<InteractionRequested>().single.request
            as ApprovalRequest;
    expect(approval.toolName, 'pwsh');
    expect((approval.preview as CommandPreview).command, 'echo hi');
    expect(approval.alwaysAllowLabel, isNull);

    kernel.answer(
      approval.id,
      const ApprovalAnswer(ApprovalDecision.allowOnce),
    );
    expect(transport.written.last['result'], {
      'outcome': {'outcome': 'selected', 'optionId': 'allow-once'},
    });

    transport.pushUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'c1',
      'status': 'completed',
      'content': [
        {
          'type': 'content',
          'content': {'type': 'text', 'text': 'hi\n'},
        },
      ],
    });
    transport.pushUpdate({
      'sessionUpdate': 'usage_update',
      'used': 100,
      'size': 128000,
    });
    transport.completePrompt();
    await pumpEventQueue();

    final text =
        events
                .whereType<ItemCompleted>()
                .singleWhere((event) => event.item is AssistantTextItem)
                .item
            as AssistantTextItem;
    expect(text.text, 'Hello');

    final terminal =
        events
                .whereType<ItemUpserted>()
                .where((event) => event.item is TerminalItem)
                .last
                .item
            as TerminalItem;
    expect(terminal.command, 'echo hi');
    expect(terminal.output, 'hi\n');
    expect(terminal.status, CommandStatus.succeeded);

    final usage = events.whereType<UsageReported>().single.usage;
    expect((usage.window, usage.used), (128000, 100));
    expect(events.last, isA<TurnEnded>());
  });

  test('cancels the prompt and ends the turn interrupted', () async {
    final transport = MockDshTransport();
    final kernel = _kernel(transport);
    final events = <KernelEvent>[];
    kernel.events.listen(events.add);
    addTearDown(kernel.dispose);

    kernel.send(const KernelTurn(id: 't1', text: 'slow'));
    await pumpEventQueue();
    kernel.cancel();
    expect(transport.cancelled, isTrue);

    transport.completePrompt(stopReason: 'cancelled');
    await pumpEventQueue();
    expect(events.whereType<TurnEnded>().single.interrupted, isTrue);
  });

  test('reports model and effort options and applies a change', () async {
    final transport = MockDshTransport();
    final kernel = _kernel(transport);
    kernel.events.listen((_) {});
    addTearDown(kernel.dispose);

    kernel.prepare();
    await pumpEventQueue();

    expect(
      kernel.model.options.single.id,
      '["deepseek-official","deepseek-v4-flash"]',
    );
    final selected = kernel.model.selected!;
    expect(kernel.effort.optionsFor(selected).map((option) => option.id), [
      'off',
      'low',
      'high',
      'max',
    ]);

    kernel.effort.select(selected, 'max');
    await pumpEventQueue();
    final set = transport.written.singleWhere(
      (message) => message['method'] == 'session/set_config_option',
    );
    expect((set['params'] as Map)['configId'], 'reasoning_effort');
    expect((set['params'] as Map)['value'], 'max');
    expect(kernel.effort.selected, 'max');
  });

  test('turns ACP diff content into a diff card and a change', () async {
    final transport = MockDshTransport();
    final kernel = _kernel(transport);
    final events = <KernelEvent>[];
    kernel.events.listen(events.add);
    addTearDown(kernel.dispose);

    kernel.send(const KernelTurn(id: 't1', text: 'edit it'));
    await pumpEventQueue();
    transport.pushUpdate({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'c1',
      'title': 'edit',
      'kind': 'edit',
      'status': 'in_progress',
      'rawInput': {'file_path': 'lib/a.dart'},
    });
    transport.pushUpdate({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'c1',
      'status': 'completed',
      'content': [
        {
          'type': 'diff',
          'path': 'lib/a.dart',
          'oldText': 'a\nb\n',
          'newText': 'a\nc\n',
        },
      ],
    });
    transport.completePrompt();
    await pumpEventQueue();

    final diff = events
        .whereType<ItemUpserted>()
        .map((event) => event.item)
        .whereType<CodeDiffItem>()
        .single;
    expect(diff.fileName, 'a.dart');
    expect(
      diff.lines
          .where((line) => line.type == DiffLineType.added)
          .map((line) => line.text),
      ['c'],
    );
    final edited = events.whereType<FileEdited>().single;
    expect((edited.change.added, edited.change.removed), (1, 1));
    expect((edited.original as OriginalText).text, 'a\nb\n');
  });

  test('declares only the capabilities ACP carries', () {
    final kernel = _kernel(MockDshTransport());
    addTearDown(kernel.dispose);
    expect(kernel, isA<SelectsModel>());
    expect(kernel, isA<SelectsEffort>());
    expect(kernel, isNot(isA<SelectsMode>()));
    expect(kernel, isNot(isA<SelectsPermission>()));
    expect(kernel, isA<SessionCatalog>());
    expect(kernel, isA<LoadsHistory>());
    expect(kernel, isNot(isA<AcceptsImages>()));
  });
}
