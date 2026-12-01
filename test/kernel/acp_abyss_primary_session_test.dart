import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/acp/acp_connection.dart';
import 'package:baocode/kernel/antigravity/agy_runtime.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// An in-memory `agy acp` for the protected primary-session fixtures.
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
        return modelConfig ?? {};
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
  final List<acp.AgyPrimarySessionClaim> claims = [];

  @override
  Future<bool> claim(acp.AgyPrimarySessionClaim claim) async {
    claims.add(claim);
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
    if (mine == null) return false;
    // Branch and the conversation's note are checked by the transport; the
    // store confirms the exact id and binding.
    return mine.sameBinding(claim);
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
  Future<AcpTransport> start(String cwd) async {
    startCwds.add(cwd);
    final made = agent();
    started.add(made);
    return made;
  }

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
  Future<void> deleteSession(String sessionId) async {}

  @override
  void warm() {}

  @override
  Future<void> stopAll() async {}
}

void main() {
  late Directory home;
  late String project;
  late String workspace;
  late FixtureOwnership ownership;

  setUp(() {
    home = Directory.systemTemp.createTempSync('agy-primary-');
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

  acp.AgyPrimarySessionPolicy policy({
    String host = 'abyss-host',
    String? projectPath,
    String runtime = '1.5.20',
    String policyVersion = 'policy-1',
  }) => acp.AgyPrimarySessionPolicy(
    host: host,
    project: projectPath ?? project,
    runtime: runtime,
    policyVersion: policyVersion,
    workspaceDir: workspace,
  );

  Future<acp.AgyTransportCore> start({
    acp.AgyPrimarySessionPolicy? primaryPolicy,
    String? resume,
    required FixtureRuntime runtime,
    List<String> sdkServers = const [],
    acp.AgyPrimarySessionOwnership? store,
    List<String> directories = const [],
    bool approvesAll = false,
    String? permissionMode,
    String? model,
  }) => acp.AgyTransportCore.start(
    acp.AgyLaunchOptions(
      cwd: project,
      resume: resume,
      model: model,
      sdkServers: sdkServers,
      primarySessionPolicy: primaryPolicy,
      directories: directories,
      approvesAll: approvesAll,
      permissionMode: permissionMode,
    ),
    runtime: runtime,
    ownership: store ?? ownership,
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

  File sessionFile(String id) {
    final projects = Directory(p.join(home.path, '.claude', 'projects'));
    return projects
        .listSync()
        .whereType<Directory>()
        .map((dir) => File(p.join(dir.path, '$id.jsonl')))
        .firstWhere((file) => file.existsSync());
  }

  List<Map<String, Object?>> lines(String id) => [
    for (final line in sessionFile(id).readAsLinesSync())
      (jsonDecode(line) as Map).cast<String, Object?>(),
  ];

  void rewrite(String id, List<Map<String, Object?>> entries) {
    sessionFile(id).writeAsStringSync(
      entries.map((entry) => '${jsonEncode(entry)}\n').join(),
    );
  }

  Map<String, Object?> provenanceOf(String id) => lines(
    id,
  ).lastWhere((line) => line['type'] == acp.AgyPrimarySessionProvenance.type);

  for (final confirmed in [true, false]) {
    test(
      'protected model choice requires an exact ACP confirmation: $confirmed',
      () async {
        final agent = FixtureAgent(
          'agy-model-test',
          modelConfig: {
            'configOptions': [
              {'id': 'model', 'currentValue': confirmed ? 'chosen' : 'other'},
            ],
          },
        );
        final core = await start(
          primaryPolicy: policy(),
          runtime: FixtureRuntime(() => agent),
          model: 'chosen',
        );
        addTearDown(core.close);
        expect((await send(core, 'hello'))['is_error'], !confirmed);
        expect(agent.methods, contains('session/set_config_option'));
        expect(agent.methods.contains('session/prompt'), confirmed);
      },
    );
  }

  test(
    'missing and malformed local resume IDs cannot create a new primary',
    () async {
      final runtime = FixtureRuntime(() => FixtureAgent('unused'));
      await expectLater(
        start(primaryPolicy: policy(), resume: '../foreign', runtime: runtime),
        throwsA(anything),
      );
      final core = await start(
        primaryPolicy: policy(),
        resume: '12345678-1234-4000-8000-abcdef123456',
        runtime: runtime,
      );
      addTearDown(core.close);
      expect((await send(core, 'hello'))['is_error'], true);
      expect(runtime.started, isEmpty);
    },
  );

  test(
    'a protected session is owned by the issued session/new id, recorded on '
    'disk before the first prompt, with ACP kept out of the project folder',
    () async {
      final agent = FixtureAgent('agy-main-1');
      final runtime = FixtureRuntime(() => agent);
      final core = await start(primaryPolicy: policy(), runtime: runtime);
      addTearDown(core.close);
      final localId = core.sessionId;

      final seen = <Map<String, Object?>>[];
      final sub = core.messages.listen(seen.add);
      addTearDown(sub.cancel);

      var recordedBeforePrompt = false;
      // The runtime starts this agent; its prompt handler sees the disk state
      // the turn is forwarded into.
      agent.onPrompt = (_, _) async {
        recordedBeforePrompt =
            provenanceOf(localId)['agySessionId'] == 'agy-main-1';
      };

      final result = await send(core, 'first');
      expect(result['is_error'], isFalse);

      // The runtime and its ACP session work in the isolated workspace.
      expect(runtime.startCwds.single, workspace);
      expect(core.workingDirectory, workspace);
      final sessionNew = agent.requests.firstWhere(
        (request) => request.$1 == 'session/new',
      );
      expect(sessionNew.$2['cwd'], workspace);
      expect(sessionNew.$2['cwd'], isNot(project));
      expect(
        sessionNew.$2['mcpServers'],
        isEmpty,
        reason:
            'a guarded session predeclares its endpoint; live probe sent []',
      );
      expect(sessionNew.$2.containsKey('additionalDirectories'), isFalse);
      expect(
        seen.firstWhere((m) => m['type'] == 'system')['cwd'],
        project,
        reason: 'the conversation keeps its project identity',
      );

      // The id came from the runtime response, and was on disk by the prompt.
      expect(recordedBeforePrompt, isTrue);
      final provenance = provenanceOf(localId);
      expect(provenance['agySessionId'], 'agy-main-1');
      expect(provenance['host'], 'abyss-host');
      expect(provenance['project'], project);
      expect(provenance['runtime'], '1.5.20');
      expect(provenance['policyVersion'], 'policy-1');
      expect(provenance['sessionId'], localId);
      expect(agent.methods, isNot(contains('session/load')));
    },
  );

  test('a protected session resumes only its own recorded id', () async {
    final firstAgent = FixtureAgent('agy-main-1');
    final first = await start(
      primaryPolicy: policy(),
      runtime: FixtureRuntime(() => firstAgent),
    );
    await send(first, 'first');
    final localId = first.sessionId;
    first.close();

    final secondAgent = FixtureAgent('agy-main-1');
    final runtime = FixtureRuntime(() => secondAgent);
    final second = await start(
      primaryPolicy: policy(),
      resume: localId,
      runtime: runtime,
    );
    addTearDown(second.close);
    final result = await send(second, 'second');
    expect(result['is_error'], isFalse);

    expect(runtime.startCwds.single, workspace);
    expect(secondAgent.methods, contains('session/resume'));
    expect(secondAgent.methods, isNot(contains('session/new')));
    expect(secondAgent.methods, isNot(contains('session/load')));
    final resumed = secondAgent.requests.firstWhere(
      (request) => request.$1 == 'session/resume',
    );
    expect(resumed.$2['sessionId'], 'agy-main-1');
    expect(resumed.$2['cwd'], workspace);
  });

  test(
    'an unowned conversation is refused before the runtime starts',
    () async {
      // First kept by the default BaoCode path: a sync marker, no provenance.
      final plainAgent = FixtureAgent('agy-main-1');
      final plain = await start(runtime: FixtureRuntime(() => plainAgent));
      await send(plain, 'first');
      final localId = plain.sessionId;
      plain.close();
      expect(
        lines(
          localId,
        ).where((line) => line['type'] == acp.AgyPrimarySessionProvenance.type),
        isEmpty,
      );

      final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
      final guarded = await start(
        primaryPolicy: policy(),
        resume: localId,
        runtime: runtime,
      );
      addTearDown(guarded.close);
      final result = await send(guarded, 'second');
      expect(result['is_error'], isTrue);
      expect('${result['result']}', contains('no Abyss-registered'));
      expect(runtime.started, isEmpty, reason: 'nothing was forwarded');
    },
  );

  test('a session recorded by another host is refused', () async {
    final first = await start(
      primaryPolicy: policy(host: 'host-a'),
      runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
    );
    await send(first, 'first');
    final localId = first.sessionId;
    first.close();

    final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
    final other = await start(
      primaryPolicy: policy(host: 'host-b'),
      resume: localId,
      runtime: runtime,
    );
    addTearDown(other.close);
    final result = await send(other, 'second');
    expect(result['is_error'], isTrue);
    expect('${result['result']}', contains('different host'));
    expect(runtime.started, isEmpty);
  });

  test('a malformed provenance line is refused', () async {
    final first = await start(
      primaryPolicy: policy(),
      runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
    );
    await send(first, 'first');
    final localId = first.sessionId;
    first.close();

    final entries = lines(localId);
    final provenance = entries.lastWhere(
      (line) => line['type'] == acp.AgyPrimarySessionProvenance.type,
    );
    provenance.remove('host');
    rewrite(localId, entries);

    final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
    final guarded = await start(
      primaryPolicy: policy(),
      resume: localId,
      runtime: runtime,
    );
    addTearDown(guarded.close);
    final result = await send(guarded, 'second');
    expect(result['is_error'], isTrue);
    expect('${result['result']}', contains('missing "host"'));
    expect(runtime.started, isEmpty);
  });

  test('a child conversation id is refused', () async {
    final first = await start(
      primaryPolicy: policy(),
      runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
    );
    await send(first, 'first');
    final localId = first.sessionId;
    first.close();

    final entries = lines(localId);
    final provenance = entries.lastWhere(
      (line) => line['type'] == acp.AgyPrimarySessionProvenance.type,
    );
    provenance['agySessionId'] = '11111111-1111-1111-1111-111111111111:child';
    rewrite(localId, entries);

    final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
    final guarded = await start(
      primaryPolicy: policy(),
      resume: localId,
      runtime: runtime,
    );
    addTearDown(guarded.close);
    final result = await send(guarded, 'second');
    expect(result['is_error'], isTrue);
    expect('${result['result']}', contains('child conversation'));
    expect(runtime.started, isEmpty);
  });

  test('a conversation off the recorded branch is refused', () async {
    final first = await start(
      primaryPolicy: policy(),
      runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
    );
    await send(first, 'first');
    final localId = first.sessionId;
    first.close();

    final entries = lines(localId);
    final synced = entries.lastWhere(
      (line) => line['type'] == acp.AgyTransportCore.syncType,
    )['syncedUuid'];
    expect(synced, isA<String>());
    rewrite(localId, [
      for (final entry in entries)
        if (entry['uuid'] != synced) entry,
    ]);

    final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
    final guarded = await start(
      primaryPolicy: policy(),
      resume: localId,
      runtime: runtime,
    );
    addTearDown(guarded.close);
    final result = await send(guarded, 'second');
    expect(result['is_error'], isTrue);
    expect('${result['result']}', contains('moved off the branch'));
    expect(runtime.started, isEmpty);
  });

  test(
    'a protected resume the runtime lost fails closed, without a new session',
    () async {
      final first = await start(
        primaryPolicy: policy(),
        runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
      );
      await send(first, 'first');
      final localId = first.sessionId;
      first.close();

      final agent = FixtureAgent('agy-main-1', resumeError: StateError('gone'));
      final runtime = FixtureRuntime(() => agent);
      final guarded = await start(
        primaryPolicy: policy(),
        resume: localId,
        runtime: runtime,
      );
      addTearDown(guarded.close);
      final result = await send(guarded, 'second');
      expect(result['is_error'], isTrue);
      expect('${result['result']}', contains('could not be resumed'));
      expect('${result['result']}', contains('no new session was started'));
      expect(agent.methods, contains('session/resume'));
      expect(agent.methods, isNot(contains('session/new')));
      expect(agent.methods, isNot(contains('session/load')));
    },
  );

  test('the policy is opt-in and survives the server JSON boundary', () {
    expect(acp.AgyLaunchOptions(cwd: project).primarySessionPolicy, isNull);
    final options = acp.AgyLaunchOptions(
      cwd: project,
      primarySessionPolicy: policy(),
    );
    final decoded = acp.AgyLaunchOptions.fromJson(options.toJson());
    expect(decoded.primarySessionPolicy?.host, 'abyss-host');
    expect(decoded.primarySessionPolicy?.project, project);
    expect(decoded.primarySessionPolicy?.runtime, '1.5.20');
    expect(decoded.primarySessionPolicy?.policyVersion, 'policy-1');
    expect(decoded.primarySessionPolicy?.workspaceDir, workspace);
    expect(decoded.primarySessionPolicy?.requireBranch, isTrue);
    expect(decoded.primarySessionPolicy?.dynamicMcpServers, isFalse);
  });

  test(
    'a guarded session injects no dynamic MCP servers, even when the app has '
    'some; an unguarded session still does',
    () async {
      final guardedAgent = FixtureAgent('agy-main-1');
      final guarded = await start(
        primaryPolicy: policy(),
        sdkServers: const ['abyss-team'],
        runtime: FixtureRuntime(() => guardedAgent),
      );
      await send(guarded, 'first');
      guarded.close();
      final guardedNew = guardedAgent.requests.firstWhere(
        (request) => request.$1 == 'session/new',
      );
      expect(guardedNew.$2['mcpServers'], isEmpty);

      final plainAgent = FixtureAgent('agy-main-2');
      final plain = await start(
        sdkServers: const ['abyss-team'],
        runtime: FixtureRuntime(() => plainAgent),
      );
      addTearDown(plain.close);
      await send(plain, 'first');
      final plainNew = plainAgent.requests.firstWhere(
        (request) => request.$1 == 'session/new',
      );
      final servers = plainNew.$2['mcpServers'];
      expect(servers, isA<List>());
      expect((servers as List).single['name'], 'abyss-team');
      expect(plainNew.$2['cwd'], project);
    },
  );

  test(
    'a protected session needs an ownership store before it starts',
    () async {
      final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
      await expectLater(
        acp.AgyTransportCore.start(
          acp.AgyLaunchOptions(cwd: project, primarySessionPolicy: policy()),
          runtime: runtime,
        ),
        throwsA(predicate((e) => '$e'.contains('ownership store'))),
      );
      expect(runtime.started, isEmpty);
    },
  );

  test(
    'a forged sync marker and provenance note without ownership are refused',
    () async {
      // A default conversation: a real agy session, no host ownership claim.
      final plainAgent = FixtureAgent('agy-main-1');
      final plain = await start(runtime: FixtureRuntime(() => plainAgent));
      await send(plain, 'first');
      final localId = plain.sessionId;
      plain.close();

      // Forge both the sync marker and the provenance note onto the file.
      final leaf = lines(localId)
          .lastWhere((line) => line['uuid'] != null)['uuid'];
      rewrite(localId, [
        ...lines(localId),
        {
          'type': acp.AgyTransportCore.syncType,
          'sessionId': localId,
          'agySessionId': 'forged-primary',
          'syncedUuid': leaf,
        },
        {
          'type': acp.AgyPrimarySessionProvenance.type,
          'sessionId': localId,
          'agySessionId': 'forged-primary',
          'host': 'abyss-host',
          'project': project,
          'runtime': '1.5.20',
          'policyVersion': 'policy-1',
          'branch': leaf,
        },
      ]);

      final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
      final guarded = await start(
        primaryPolicy: policy(),
        resume: localId,
        runtime: runtime,
        store: FixtureOwnership(), // never recorded this conversation
      );
      addTearDown(guarded.close);
      final result = await send(guarded, 'second');
      expect(result['is_error'], isTrue);
      expect(
        '${result['result']}',
        contains('never recorded this conversation as owning'),
      );
      expect(runtime.started, isEmpty, reason: 'nothing was forwarded');
    },
  );

  test(
    'a returned id already owned by another conversation is refused',
    () async {
      final firstAgent = FixtureAgent('agy-main-1');
      final first = await start(
        primaryPolicy: policy(),
        runtime: FixtureRuntime(() => firstAgent),
      );
      await send(first, 'first');
      first.close();
      expect(ownership.claims.single.agySessionId, 'agy-main-1');

      // A different conversation whose runtime hands back the same id.
      final secondRuntime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
      final second = await start(
        primaryPolicy: policy(),
        runtime: secondRuntime,
      );
      addTearDown(second.close);
      final result = await send(second, 'second');
      expect(result['is_error'], isTrue);
      expect('${result['result']}', contains('already owned by another'));
      expect(secondRuntime.started, isNotEmpty);
    },
  );

  test('a plain-UUID child id is refused without an ownership claim', () async {
    final first = await start(
      primaryPolicy: policy(),
      runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
    );
    await send(first, 'first');
    final localId = first.sessionId;
    first.close();

    // A child id that is an ordinary UUID: the structural check cannot see it.
    const childId = '33333333-3333-3333-3333-333333333333';
    expect(acp.AgyPrimarySessionProvenance.isChildSessionId(childId), isFalse);
    final entries = lines(localId);
    for (final entry in entries) {
      if (entry['type'] == acp.AgyPrimarySessionProvenance.type ||
          entry['type'] == acp.AgyTransportCore.syncType) {
        entry['agySessionId'] = childId;
      }
    }
    rewrite(localId, entries);

    final runtime = FixtureRuntime(() => FixtureAgent('agy-main-1'));
    final guarded = await start(
      primaryPolicy: policy(),
      resume: localId,
      runtime: runtime,
    );
    addTearDown(guarded.close);
    final result = await send(guarded, 'second');
    expect(result['is_error'], isTrue);
    expect(
      '${result['result']}',
      contains('never recorded this conversation as owning'),
    );
    expect(runtime.started, isEmpty);
  });

  test(
    'a guarded session refuses extra directories, broad approval, modes',
    () async {
      await expectLater(
        start(
          primaryPolicy: policy(),
          directories: [home.path],
          runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
        ),
        throwsA(predicate((e) => '$e'.contains('extra directories'))),
      );
      await expectLater(
        start(
          primaryPolicy: policy(),
          approvesAll: true,
          runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
        ),
        throwsA(predicate((e) => '$e'.contains('approve every tool'))),
      );
      await expectLater(
        start(
          primaryPolicy: policy(),
          permissionMode: 'bypassPermissions',
          runtime: FixtureRuntime(() => FixtureAgent('agy-main-1')),
        ),
        throwsA(predicate((e) => '$e'.contains('cannot run in'))),
      );
    },
  );

  test(
    'without a policy the default project cwd and resume path are kept',
    () async {
      final plainAgent = FixtureAgent('agy-main-1');
      final plain = await start(runtime: FixtureRuntime(() => plainAgent));
      await send(plain, 'first');
      final localId = plain.sessionId;
      plain.close();

      // The default path never leaves the project folder or records provenance.
      expect(plainAgent.methods, isNot(contains('session/load')));
      expect(
        lines(
          localId,
        ).where((line) => line['type'] == acp.AgyPrimarySessionProvenance.type),
        isEmpty,
      );

      // A lost session still becomes a new one, told all of it: unchanged.
      final fallbackAgent = FixtureAgent(
        'agy-main-2',
        resumeError: StateError('gone'),
      );
      final runtime = FixtureRuntime(() => fallbackAgent);
      final again = await start(resume: localId, runtime: runtime);
      addTearDown(again.close);
      final result = await send(again, 'second');
      expect(result['is_error'], isFalse);
      expect(runtime.startCwds.single, project);
      expect(
        fallbackAgent.methods,
        containsAllInOrder(['session/resume', 'session/new']),
      );
      final created = fallbackAgent.requests.firstWhere(
        (request) => request.$1 == 'session/new',
      );
      expect(created.$2['cwd'], project);
    },
  );
}
