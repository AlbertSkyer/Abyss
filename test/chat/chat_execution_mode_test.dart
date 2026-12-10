import 'dart:async';

import 'package:baocode/chat/chat_execution_mode.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer.dart';
import 'package:baocode/chat/composer/composer_picker.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

const _single = ChatExecutionMode.singleSession;
const _multi = ChatExecutionMode.multiSession;
const _queue = ChatExecutionMode.taskQueue;

KernelDescriptor _kernel({SessionCatalog? catalog}) {
  late final KernelDescriptor descriptor;
  descriptor = KernelDescriptor(
    id: 'claude-code',
    label: 'Test kernel',
    icon: Icons.chat,
    description: '',
    catalog: catalog,
    create: (context) => ClaudeCodeKernel(
      descriptor,
      context,
      start: MockClaudeCodeTransport.start,
    ),
  );
  return descriptor;
}

class _RecordingKernel implements AgentKernel {
  _RecordingKernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;
  final _events = StreamController<KernelEvent>.broadcast(sync: true);
  final turns = <KernelTurn>[];

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  void send(KernelTurn turn) {
    turns.add(turn);
    _events.add(
      ItemUpserted(turns.length, turn.id, UserMessageItem(text: turn.text)),
    );
  }

  @override
  void dispose() => unawaited(_events.close());

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Catalog implements SessionCatalog {
  @override
  Future<List<ProjectRecord>> projects() async => [
    ProjectRecord(
      path: '/modes',
      sessions: [
        for (final id in ['a', 'b', 'legacy'])
          SessionRecord(
            id: id,
            cwd: '/modes',
            title: id,
            updatedAt: DateTime(2026),
          ),
      ],
    ),
  ];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => [];

  @override
  Future<void> delete(String id) async {}
}

void main() {
  test('workflow changes send the full policy, then short reminders', () {
    final reminder = ChatExecutionReminder();
    expect(reminder.next(_single), isNull);
    expect(reminder.next(_single), isNull);

    final multi = reminder.next(_multi)!;
    expect(multi, startsWith('<system-reminder>'));
    expect(multi, endsWith('</system-reminder>'));
    for (final name in [
      'session_new',
      'session_send',
      'session_list',
      'session_read',
      'session_changes',
    ]) {
      expect(multi, contains(name));
    }
    final shortMulti = reminder.next(_multi)!;
    expect(shortMulti.length, lessThan(multi.length));
    expect(shortMulti, contains('session_new / session_send'));

    final queue = reminder.next(_queue)!;
    expect(queue, contains('acceptance criteria'));
    expect(queue, contains('explicitly confirm'));
    final shortQueue = reminder.next(_queue)!;
    expect(shortQueue.length, lessThan(queue.length));
    expect(shortQueue, contains('explicit user confirmation before'));

    final reset = reminder.next(_single)!;
    expect(reset, contains('previous execution workflow no longer applies'));
    expect(reset, contains('subagents or collaboration sessions'));
    expect(reminder.next(_single), isNull);
    expect(reminder.next(_queue), queue);
    expect(reminder.next(_multi), multi);
  });

  test('stored values round-trip and unknown values use the default', () {
    for (final mode in ChatExecutionMode.values) {
      expect(ChatExecutionMode.fromStored(mode.name), mode);
    }
    for (final invalid in [null, 1, 'futureMode']) {
      expect(ChatExecutionMode.fromStored(invalid), _single);
    }
  });

  test('send forwards the hidden note without changing transcript text', () {
    late final KernelDescriptor descriptor;
    late final _RecordingKernel kernel;
    descriptor = KernelDescriptor(
      id: 'recording',
      label: 'Recording kernel',
      icon: Icons.chat,
      description: '',
      create: (_) => kernel = _RecordingKernel(descriptor),
    );
    final session = ChatSession(
      kernel: descriptor,
      kernels: [descriptor],
      historyCount: 0,
    );
    addTearDown(session.dispose);

    final expected = ChatExecutionReminder();
    final texts = <String>[];
    for (final (i, mode) in [
      _single,
      _multi,
      _multi,
      _queue,
      _queue,
      _single,
      _single,
    ].indexed) {
      session.executionMode = mode;
      final text = 'Turn $i';
      texts.add(text);
      expect(session.send(ComposerMessage(text: text)), isNotNull);
      expect(kernel.turns.last.notes, [
        if (AppEdition.isAbyss) ?expected.next(mode),
      ]);
    }
    expect([
      for (var i = 0; i < session.itemCount; i++)
        if (session.itemAt(i) case UserMessageItem(:final text)) text,
    ], texts);
  });

  test(
    'workspace restores separate saved modes including an unsent dock tab',
    skip: !AppEdition.isAbyss,
    () async {
      final kernel = _kernel(catalog: _Catalog());
      final store = MemoryPreferenceStore();
      Workspace open() => Workspace(kernels: [kernel], preferences: store);
      ChatSession session(Workspace workspace, String id) =>
          workspace.threads.firstWhere((thread) => thread.id == id).session;

      final first = open();
      await first.load();
      expect(session(first, 'legacy').executionMode, _single);
      session(first, 'a').executionMode = _multi;
      session(first, 'b').executionMode = _queue;
      final unsent = first.create(project: first.projects.first);
      expect(unsent.session.executionMode, _single);
      unsent.session.executionMode = _queue;
      first.dispose();
      await pumpEventQueue();

      final second = open();
      await second.load();
      expect(session(second, 'a').executionMode, _multi);
      expect(session(second, 'b').executionMode, _queue);
      expect(
        second.openChats.singleWhere((t) => t.id == null).session.executionMode,
        _queue,
      );
      session(second, 'b').executionMode = _single;
      second.dispose();
      await pumpEventQueue();

      final third = open();
      addTearDown(third.dispose);
      await third.load();
      expect(session(third, 'a').executionMode, _multi);
      expect(session(third, 'b').executionMode, _single);
    },
  );

  for (final language in ['en', 'zh']) {
    testWidgets('localized composer execution mode picker: $language', (
      tester,
    ) async {
      final kernel = _kernel();
      final session = ChatSession(
        kernel: kernel,
        kernels: [kernel],
        historyCount: 0,
      );
      addTearDown(session.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          locale: Locale(language),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposer(session: session),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final picker = find.byKey(const ValueKey('chat-execution-mode-picker'));
      if (!AppEdition.isAbyss) {
        expect(picker, findsNothing);
        return;
      }
      final strings = tester.element(picker).l10n;
      final agentMode = session.modes!.selected.id;
      expect(tester.widget<ComposerPicker>(picker).selected.id, _single.name);
      await tester.tap(picker);
      await tester.pumpAndSettle();
      expect(find.text(strings.executionModeTitle), findsWidgets);
      for (final subtitle in [
        strings.executionModeSingleDescription,
        strings.executionModeMultiDescription,
        strings.executionModeQueueDescription,
      ]) {
        final description = find.text(subtitle);
        expect(description, findsOneWidget);
        expect(
          tester.renderObject<RenderParagraph>(description).didExceedMaxLines,
          isFalse,
          reason: '$language: $subtitle',
        );
      }
      await tester.tap(find.text(strings.executionModeMultiDescription));
      await tester.pumpAndSettle();
      expect(session.executionMode, _multi);
      expect(tester.widget<ComposerPicker>(picker).selected.id, _multi.name);
      expect(session.modes!.selected.id, agentMode);
      await tester.tap(picker);
      await tester.pumpAndSettle();
      await tester.tap(find.text(strings.executionModeQueueDescription));
      await tester.pumpAndSettle();
      expect(session.executionMode, _queue);
      expect(tester.widget<ComposerPicker>(picker).selected.id, _queue.name);
    });
  }
}
