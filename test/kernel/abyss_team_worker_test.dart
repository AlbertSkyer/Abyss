import 'dart:async';
import 'dart:io';

import 'package:baocode/kernel/claude_code/abyss_team_worker.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// A local, inert Claude Code transport. It never starts a process and
/// never reaches a model; every message is pushed by the test.
final class _FakeCli implements ClaudeCodeTransport {
  _FakeCli(
    this.launch, {
    this.cliSessionId = 'cli-session-1',
    this.reportedModel = 'resolved-model-1',
    this.reportedTools = const [],
    this.hooksApplied = true,
    this.initPermissionMode = 'default',
    this.autoReply = true,
    this.resultText = 'local fixture answer',
    this.isError = false,
  });

  final ClaudeLaunch launch;
  final String cliSessionId;
  final String reportedModel;
  final List<String> reportedTools;
  final bool hooksApplied;
  final String initPermissionMode;
  final bool autoReply;
  final String resultText;
  final bool isError;

  final StreamController<Map<String, Object?>> _out =
      StreamController.broadcast();
  final Completer<void> _exited = Completer<void>();

  final List<Map<String, Object?>> written = [];
  bool closed = false;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<void> get exited => _exited.future;

  List<Map<String, Object?>> get users => [
    for (final message in written)
      if (message['type'] == 'user') message,
  ];

  List<Map<String, Object?>> requests(String subtype) => [
    for (final message in written)
      if (message['type'] == 'control_request' &&
          (message['request'] as Map)['subtype'] == subtype)
        (message['request'] as Map).cast<String, Object?>(),
  ];

  List<Map<String, Object?>> get controlResponses => [
    for (final message in written)
      if (message['type'] == 'control_response')
        ((message['response'] as Map)['response'] as Map)
            .cast<String, Object?>(),
  ];

  void push(Map<String, Object?> message) {
    if (!_out.isClosed) {
      _out.add({...message, 'session_id': cliSessionId});
    }
  }

  void pushInit({
    String? sessionId,
    String? model,
    List<String>? tools,
    String? permissionMode,
  }) => push({
    'type': 'system',
    'subtype': 'init',
    'session_id': sessionId ?? cliSessionId,
    'model': model ?? reportedModel,
    'tools': tools ?? reportedTools,
    'permissionMode': permissionMode ?? initPermissionMode,
  });

  void pushResult({String? sessionId, String? text, bool? error}) => push({
    'type': 'result',
    'session_id': sessionId ?? cliSessionId,
    'is_error': error ?? isError,
    'result': text ?? resultText,
  });

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    switch (message['type']) {
      case 'control_request':
        final request = (message['request'] as Map).cast<String, Object?>();
        if (request['subtype'] == 'initialize') {
          _out.add({
            'type': 'control_response',
            'response': {
              'subtype': 'success',
              'request_id': message['request_id'],
              'response': {
                'hooks_applied': hooksApplied,
                'current_permission_mode': initPermissionMode,
                'capabilities': const <String>[],
              },
            },
          });
        }
      case 'user':
        if (autoReply) {
          // The CLI reports its identity only after the first input.
          pushInit();
          pushResult();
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

final class _Resolver implements AbyssTeamWorkerSessionResolver {
  _Resolver(this.session);

  AbyssTeamWorkerSession session;
  int calls = 0;

  @override
  Future<AbyssTeamWorkerSession> resolve(AbyssTeamWorkerRequest request) async {
    calls++;
    return session;
  }
}

final class _Start {
  _Start(this.fakeBuilder);

  final _FakeCli Function(ClaudeLaunch launch) fakeBuilder;
  int calls = 0;
  ClaudeLaunch? launch;
  _FakeCli? fake;

  Future<ClaudeCodeTransport> start(ClaudeLaunch launch) async {
    calls++;
    this.launch = launch;
    return fake = fakeBuilder(launch);
  }
}

final class _Listener implements AbyssTeamWorkerListener {
  final List<String> confirmed = [];
  final List<AbyssTeamWorkerResult> results = [];

  @override
  void sessionConfirmed({
    required String hostSessionId,
    required String cliSessionId,
    required String model,
  }) => confirmed.add('$hostSessionId/$cliSessionId/$model');

  @override
  void resultAccepted(AbyssTeamWorkerResult result) => results.add(result);
}

const _cwd = 'C:/abyss-worker-fixture';
const _hostSession = 'host-uuid-1';
const _cliSession = 'cli-session-1';
const _model = 'resolved-model-1';

AbyssTeamWorkerRequest _request({
  String model = _model,
  String sessionId = _hostSession,
  Future<void>? cancelled,
}) => AbyssTeamWorkerRequest(
  teamId: 'team-1',
  memberId: 'member-1',
  workspace: _cwd,
  model: model,
  sessionId: sessionId,
  cancelled: cancelled,
);

ClaudeLaunch _launch({
  String? resume = _cliSession,
  String? model = _model,
  List<String>? tools = const [],
  String permissionMode = 'default',
  bool ownPrompt = true,
  bool folderInstructions = false,
  List<String> allowed = const [],
  List<String> models = const [],
  List<String> additionalModels = const [],
  List<String> subagentPool = const [],
  bool approvesAll = false,
  String? settingsPath,
  bool agy = false,
  bool builtinCore = false,
}) => ClaudeLaunch(
  cwd: _cwd,
  resume: resume,
  model: model,
  permissionMode: permissionMode,
  tools: tools,
  ownPrompt: ownPrompt,
  folderInstructions: folderInstructions,
  instructions: 'Answer in plain text only.',
  allowed: allowed,
  models: models,
  additionalModels: additionalModels,
  subagentPool: subagentPool,
  approvesAll: approvesAll,
  settingsPath: settingsPath,
  agy: agy,
  builtinCore: builtinCore,
);

AbyssTeamWorkerSession _session(ClaudeLaunch launch) =>
    AbyssTeamWorkerSession(launch: launch, cliSessionId: _cliSession);

AbyssTeamWorker _worker({
  required _Resolver resolver,
  required _Start start,
  AbyssTeamWorkerTimeouts timeouts = const AbyssTeamWorkerTimeouts(),
  AbyssTeamWorkerListener? listener,
}) => AbyssTeamWorker(
  resolver: resolver,
  startTransport: start.start,
  timeouts: timeouts,
  listener: listener,
);

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('Condition not met before the fixture timeout.');
}

void main() {
  test('text-only worker verifies hooks, session and model after input and '
      'returns only the verified result', () async {
    final listener = _Listener();
    final start = _Start(
      (launch) => _FakeCli(launch, resultText: 'fixture: pong'),
    );
    final resolver = _Resolver(_session(_launch()));
    final worker = _worker(
      resolver: resolver,
      start: start,
      listener: listener,
    );

    final result = await worker.run(
      request: _request(),
      text: 'Reply with pong.',
      messageId: 'msg-1',
    );

    final fake = start.fake!;
    // The only input comes after the initialize request, and the hooks
    // were acknowledged before it: the fake itself reports identity
    // only after the user message, as the CLI does.
    final initialize = fake.requests('initialize').single;
    expect(initialize['hooks'], isNotNull);
    expect(fake.users, hasLength(1));
    expect(fake.users.single['session_id'], _cliSession);
    expect(fake.closed, isTrue);

    expect(result.hostSessionId, _hostSession);
    expect(result.sessionId, _cliSession);
    expect(result.model, _model);
    expect(result.text, 'fixture: pong');
    expect(listener.confirmed, ['$_hostSession/$_cliSession/$_model']);
    expect(listener.results.single.text, 'fixture: pong');
  });

  test('no input is written when the CLI does not apply the hooks', () async {
    final start = _Start((launch) => _FakeCli(launch, hooksApplied: false));
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );

    await expectLater(
      worker.run(request: _request(), text: 'never sent'),
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('did not apply the worker hooks'),
        ),
      ),
    );
    expect(start.fake!.users, isEmpty);
    expect(start.fake!.closed, isTrue);
  });

  test('a non-default permission mode is refused before input', () async {
    final start = _Start(
      (launch) => _FakeCli(launch, initPermissionMode: 'acceptEdits'),
    );
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );

    await expectLater(
      worker.run(request: _request(), text: 'never sent'),
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('wrong permission mode'),
        ),
      ),
    );
    expect(start.fake!.users, isEmpty);
  });

  test('built-in tools reported by the CLI are refused', () async {
    final start = _Start(
      (launch) => _FakeCli(launch, reportedTools: const ['Bash']),
    );
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );

    await expectLater(
      worker.run(request: _request(), text: 'hello'),
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('reports built-in tools'),
        ),
      ),
    );
    expect(start.fake!.closed, isTrue);
  });

  test(
    'a new session without an owned resume is refused before starting',
    () async {
      final start = _Start((launch) => _FakeCli(launch));
      final worker = _worker(
        resolver: _Resolver(_session(_launch(resume: null))),
        start: start,
      );

      await expectLater(
        worker.run(request: _request(), text: 'never sent'),
        throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
      );
      expect(start.calls, 0);
    },
  );

  test(
    'pre-approved tools, extra models or auto approval are refused',
    () async {
      for (final launch in [
        _launch(allowed: const ['Bash']),
        _launch(models: const ['other-model']),
        _launch(additionalModels: const ['@p/m']),
        _launch(subagentPool: const ['@p/m']),
        _launch(approvesAll: true),
        _launch(permissionMode: 'bypassPermissions'),
        _launch(tools: null),
        _launch(ownPrompt: false),
        _launch(folderInstructions: true),
        _launch(agy: true),
        _launch(builtinCore: true),
      ]) {
        final start = _Start((l) => _FakeCli(l));
        final worker = _worker(
          resolver: _Resolver(_session(launch)),
          start: start,
        );
        await expectLater(
          worker.run(request: _request(), text: 'never sent'),
          throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
          reason: 'launch: $launch',
        );
        expect(start.calls, 0);
      }
    },
  );

  test('another CLI session than the owned one is refused', () async {
    final start = _Start(
      (launch) => _FakeCli(launch, cliSessionId: 'someone-else'),
    );
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );

    await expectLater(
      worker.run(request: _request(), text: 'hello'),
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('resumed another session'),
        ),
      ),
    );
    expect(start.fake!.closed, isTrue);
  });

  test('another model than the bound one is refused', () async {
    final start = _Start(
      (launch) => _FakeCli(launch, reportedModel: 'resolved-model-2'),
    );
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );

    await expectLater(
      worker.run(request: _request(), text: 'hello'),
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('runs on another model'),
        ),
      ),
    );
  });

  test('CLI tools or MCP servers in system/init are refused', () async {
    for (final (tools, mcp) in [
      (const ['Bash'], const <String>[]),
      (const <String>[], const ['github']),
    ]) {
      final start = _Start((launch) {
        final fake = _FakeCli(launch, autoReply: false);
        return fake;
      });
      final worker = _worker(
        resolver: _Resolver(_session(_launch())),
        start: start,
      );
      final running = worker.run(request: _request(), text: 'hello');
      await _until(() => start.fake?.users.isNotEmpty ?? false);
      start.fake!.push({
        'type': 'system',
        'subtype': 'init',
        'model': _model,
        'session_id': _cliSession,
        'tools': tools,
        'agents': const ['general-purpose'],
        'mcp_servers': [
          for (final name in mcp) {'name': name},
        ],
        'permissionMode': 'default',
      });
      await expectLater(running, throwsA(isA<AbyssTeamWorkerRefused>()));
      expect(start.fake!.closed, isTrue);
    }
  });

  test(
    'a tool request from the CLI is denied and the run fails closed',
    () async {
      final start = _Start((launch) => _FakeCli(launch, autoReply: false));
      final worker = _worker(
        resolver: _Resolver(_session(_launch())),
        start: start,
      );
      final running = worker.run(request: _request(), text: 'hello');
      await _until(() => start.fake?.users.isNotEmpty ?? false);

      final fake = start.fake!;
      fake.pushInit();
      fake.push({
        'type': 'control_request',
        'request_id': 'hook-1',
        'request': {
          'subtype': 'hook_callback',
          'callback_id': AbyssTeamWorker.denyHookId,
          'input': {
            'tool_name': 'Bash',
            'tool_input': {'command': 'echo unsafe'},
          },
        },
      });
      fake.push({
        'type': 'control_request',
        'request_id': 'tool-1',
        'request': {
          'subtype': 'can_use_tool',
          'tool_name': 'Bash',
          'input': {'command': 'echo unsafe'},
        },
      });

      await expectLater(
        running,
        throwsA(
          isA<AbyssTeamWorkerRefused>().having(
            (error) => error.message,
            'message',
            contains('tried to use a tool'),
          ),
        ),
      );
      final responses = fake.controlResponses;
      expect(
        responses.any(
          (response) =>
              (((response['hookSpecificOutput']
                  as Map?)?['permissionDecision']) ==
              'deny'),
        ),
        isTrue,
      );
      expect(
        responses.any((response) => response['behavior'] == 'deny'),
        isTrue,
      );
      expect(fake.closed, isTrue);
    },
  );

  test('a result before the CLI confirms its session is refused', () async {
    final start = _Start((launch) => _FakeCli(launch, autoReply: false));
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );
    final running = worker.run(request: _request(), text: 'hello');
    await _until(() => start.fake?.users.isNotEmpty ?? false);
    start.fake!.pushResult(text: 'unverified');

    await expectLater(
      running,
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('before confirming its session'),
        ),
      ),
    );
  });

  test('an error result is refused and returned to no caller', () async {
    final start = _Start(
      (launch) => _FakeCli(launch, isError: true, resultText: 'upstream error'),
    );
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );

    await expectLater(
      worker.run(request: _request(), text: 'hello'),
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('error result'),
        ),
      ),
    );
  });

  test('a model fallback or subagent report stops the run', () async {
    for (final message in [
      {
        'type': 'system',
        'subtype': 'model_refusal_fallback',
        'fallback_model': 'resolved-model-2',
      },
      {
        'type': 'system',
        'subtype': 'subagent_transcript',
        'tool_use_id': 'tool-1',
        'steps': const <Object?>[],
      },
    ]) {
      final start = _Start((launch) => _FakeCli(launch, autoReply: false));
      final worker = _worker(
        resolver: _Resolver(_session(_launch())),
        start: start,
      );
      final running = worker.run(request: _request(), text: 'hello');
      await _until(() => start.fake?.users.isNotEmpty ?? false);
      start.fake!.pushInit();
      start.fake!.push(message);
      await expectLater(running, throwsA(isA<AbyssTeamWorkerRefused>()));
      expect(start.fake!.closed, isTrue);
    }
  });

  test('cancelling the host request stops and closes the worker', () async {
    final cancelled = Completer<void>();
    final start = _Start((launch) => _FakeCli(launch, autoReply: false));
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );
    final running = worker.run(
      request: _request(cancelled: cancelled.future),
      text: 'hello',
    );
    await _until(() => start.fake?.users.isNotEmpty ?? false);
    cancelled.complete();

    await expectLater(running, throwsA(isA<AbyssTeamWorkerCancelled>()));
    expect(start.fake!.closed, isTrue);
  });

  test('the post-input session init has a bounded wait', () async {
    final start = _Start((launch) => _FakeCli(launch, autoReply: false));
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
      timeouts: const AbyssTeamWorkerTimeouts(
        sessionInit: Duration(milliseconds: 30),
      ),
    );

    await expectLater(
      worker.run(request: _request(), text: 'hello'),
      throwsA(
        isA<AbyssTeamWorkerTimeout>().having(
          (error) => error.phase,
          'phase',
          'system/init',
        ),
      ),
    );
    expect(start.fake!.closed, isTrue);
  });

  test('a closed CLI before the result is a refusal, not a result', () async {
    final start = _Start((launch) => _FakeCli(launch, autoReply: false));
    final worker = _worker(
      resolver: _Resolver(_session(_launch())),
      start: start,
    );
    final running = worker.run(request: _request(), text: 'hello');
    await _until(() => start.fake?.users.isNotEmpty ?? false);
    final fake = start.fake!;
    fake.pushInit();
    fake.close();

    await expectLater(
      running,
      throwsA(
        isA<AbyssTeamWorkerRefused>().having(
          (error) => error.message,
          'message',
          contains('exited before a verified result'),
        ),
      ),
    );
  });

  test(
    'empty input and an alias model are refused without a process',
    () async {
      final start = _Start((launch) => _FakeCli(launch));
      final worker = _worker(
        resolver: _Resolver(_session(_launch())),
        start: start,
      );

      await expectLater(
        worker.run(request: _request(), text: '   '),
        throwsA(isA<AbyssTeamWorkerRefused>()),
      );
      await expectLater(
        worker.run(
          request: _request(model: 'default'),
          text: 'hello',
        ),
        throwsA(isA<AbyssTeamWorkerUnsafeLaunch>()),
      );
      expect(start.calls, 0);
    },
  );

  test('the fixture transport is local and starts no process', () {
    final fake = _FakeCli(_launch());
    expect(fake.users, isEmpty);
    expect(fake.closed, isFalse);
    fake.close();
    expect(fake.closed, isTrue);
    expect(Directory.current.path, isNotEmpty);
  });
}
