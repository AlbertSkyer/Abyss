import 'dart:async';
import 'dart:io';

import 'package:baocode/kernel/claude_code/abyss_preview_team_worker.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// A local, inert Claude Code transport for one preview worker turn. Every
/// message is pushed by the test; no process or model is ever reached.
final class _FakeCli implements ClaudeCodeTransport {
  final StreamController<Map<String, Object?>> _out =
      StreamController.broadcast();
  final Completer<void> _exited = Completer<void>();
  final List<Map<String, Object?>> written = [];
  bool closed = false;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<void> get exited => _exited.future;

  void push(Map<String, Object?> message) {
    if (!_out.isClosed) _out.add(message);
  }

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    if (message['type'] == 'control_request') {
      final request = (message['request'] as Map).cast<String, Object?>();
      if (request['subtype'] == 'initialize') {
        _out.add({
          'type': 'control_response',
          'response': {
            'subtype': 'success',
            'request_id': message['request_id'],
            'response': const <String, Object?>{},
          },
        });
      }
    }
  }

  @override
  void close() {
    closed = true;
    if (!_exited.isCompleted) _exited.complete();
    if (!_out.isClosed) unawaited(_out.close());
  }
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('Condition not met before the fixture timeout.');
}

void main() {
  test('formats one tool call into a concise, truncated step', () {
    expect(
      AbyssPreviewTeamWorker.toolUseStep('Read', {
        'file_path': 'lib/foo.dart',
      }),
      'Read lib/foo.dart',
    );
    expect(
      AbyssPreviewTeamWorker.toolUseStep('Glob', {'pattern': '**/*.dart'}),
      'Glob **/*.dart',
    );
    expect(
      AbyssPreviewTeamWorker.toolUseStep('Grep', {'pattern': 'needle'}),
      'Grep "needle"',
    );
    expect(
      AbyssPreviewTeamWorker.toolUseStep('Edit', {'file_path': 'lib/bar.dart'}),
      'Edit lib/bar.dart',
    );
    expect(
      AbyssPreviewTeamWorker.toolUseStep('Bash', {'command': 'git status'}),
      'Bash git status',
    );
    expect(
      AbyssPreviewTeamWorker.toolUseStep('WebFetch', {
        'url': 'https://example.com',
      }),
      'WebFetch https://example.com',
    );
    // Unknown tools fall back to their name alone.
    expect(AbyssPreviewTeamWorker.toolUseStep('TodoRead', {}), 'TodoRead');
    // Long commands are truncated to about 120 characters.
    final long = AbyssPreviewTeamWorker.toolUseStep('Bash', {
      'command': 'x' * 300,
    });
    expect(long.length, 120);
    expect(long.endsWith('...'), isTrue);
  });

  test('extracts one step per tool_use block of an assistant message', () {
    final steps = AbyssPreviewTeamWorker.assistantStepsOf({
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'Let me look.'},
        {
          'type': 'tool_use',
          'id': 't1',
          'name': 'Read',
          'input': {'file_path': 'a.dart'},
        },
        {
          'type': 'tool_use',
          'id': 't2',
          'name': 'Grep',
          'input': {'pattern': 'x'},
        },
        {'type': 'tool_result', 'tool_use_id': 't1'},
      ],
    });
    expect(steps, ['Read a.dart', 'Grep "x"']);
  });

  test('reports streamed tool_use steps and denied tools through onStep', () async {
    final temp = await Directory.systemTemp.createTemp('abyss-preview-step-');
    addTearDown(() => temp.delete(recursive: true));
    final fake = _FakeCli();
    final steps = <String>[];
    final worker = AbyssPreviewTeamWorker(root: temp, executable: 'fake-cli');
    final running = worker.runTurn(
      fake,
      'inspect the repo',
      Completer<void>().future,
      onStep: steps.add,
    );
    await _until(() => fake.written.any((m) => m['type'] == 'user'));

    fake.push({
      'type': 'assistant',
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Looking.'},
          {
            'type': 'tool_use',
            'id': 't1',
            'name': 'Read',
            'input': {'file_path': 'lib/foo.dart'},
          },
          {
            'type': 'tool_use',
            'id': 't2',
            'name': 'Bash',
            'input': {'command': 'git status'},
          },
          {
            'type': 'tool_use',
            'id': 't3',
            'name': 'Grep',
            'input': {'pattern': 'pattern'},
          },
        ],
      },
    });
    // A Bash permission request is refused in acceptEdits mode.
    fake.push({
      'type': 'control_request',
      'request_id': 'tool-1',
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'Bash',
        'input': {'command': 'rm -rf .'},
      },
    });
    fake.push({'type': 'result', 'is_error': false, 'result': 'done'});

    expect(await running, 'done');
    expect(steps, [
      'Read lib/foo.dart',
      'Bash git status',
      'Grep "pattern"',
      'Denied Bash rm -rf .',
    ]);
    expect(fake.closed, isTrue);
  });
}
