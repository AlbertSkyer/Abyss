import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/abyss_agy_ownership.dart';
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_guarded_acp_transport.dart';
import 'package:baocode/kernel/antigravity/abyss_team_acp_candidate.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'acp_abyss_primary_session_test.dart' show FixtureAgent;

class _Launcher implements AbyssAgyProcessLauncher {
  _Launcher(this.agent);
  final FixtureAgent agent;
  int launches = 0;
  @override
  Future<acp.AcpTransport> start(AbyssAgyLaunchSpec spec) async {
    launches++;
    return agent;
  }
}

Future<Map> _call(
  Uri uri,
  String method, [
  Map<String, Object?>? params,
]) async {
  final io = HttpClient();
  try {
    final request = await io.postUrl(uri);
    request.headers.contentType = ContentType.json;
    request.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': method,
        'params': ?params,
      }),
    );
    final result = await request.close();
    expect(result.statusCode, HttpStatus.ok);
    return jsonDecode(await utf8.decoder.bind(result).join()) as Map;
  } finally {
    io.close(force: true);
  }
}

void main() {
  test('integrated candidate binds the predeclared MCP to a guarded primary and team', () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final root = await Directory.systemTemp.createTemp('abyss-acp-candidate-');
    addTearDown(() => root.delete(recursive: true));
    final project = await Directory(p.join(root.path, 'project')).create();
    final userHome = await Directory(p.join(root.path, 'test-user')).create();
    ClaudeEnvironment.use({
      'HOME': userHome.path,
      'CLAUDE_CONFIG_DIR': p.join(userHome.path, '.claude'),
    });
    addTearDown(() => ClaudeEnvironment.use(null));
    final system = await Directory(p.join(root.path, 'system')).create();
    final shell = await File(p.join(system.path, 'powershell.exe'))
        .writeAsString('fixture');
    final source = await File(p.join(root.path, 'agy.exe'))
        .writeAsString('pinned fixture');
    final build = acp.AgyBuild(
      version: AbyssAgyOfficialBuild.version,
      target: AbyssAgyOfficialBuild.target,
      url: AbyssAgyOfficialBuild.url,
      sha512: sha512.convert(await source.readAsBytes()).toString(),
    );
    final owner = AbyssAgyOwnership(p.join(root.path, 'claims.json'));
    final ledger = await AgentTaskLedger.open(
      path: p.join(root.path, 'ledger.json'),
    );
    final native = FixtureAgent('082e9de4-1f75-4f5d-99d7-78465c5fcf0a');
    final launcher = _Launcher(native);
    late Uri url;
    var approval = ApprovalDecision.deny;
    var starts = 0;
    var asks = 0;
    Future<AbyssTeamAcpCandidate> open(_Launcher launcher, {String? resume}) =>
        AbyssTeamAcpCandidate.start(
          launch: ClaudeLaunch(cwd: project.path, agy: true, resume: resume),
          retainedEndpoint: resume == null ? null : url,
          ownership: owner,
          ledger: ledger,
          provision: (uri) async {
            url = uri;
            final guard = AbyssAgyGuard(
              root: p.join(root.path, 'guard'),
              projectRoot: project.path,
              proposalIdentity: const AbyssAgyProposalIdentity(
                pluginName: 'abyss-fixture',
                serverKey: 'team',
              ),
              homeDirectory: userHome.path,
              parentEnvironment: {'SYSTEMROOT': system.path},
              powershellPath: shell.path,
              pinnedBuild: build,
              allowUnofficialBuild: true,
              isWindows: true,
              mcpEndpoint: AbyssAgyMcpEndpoint(uri),
            );
            await guard.prepare(binarySource: resume == null ? source : null);
            return AbyssPreparedAgyRuntime(guard, launcher: launcher);
          },
          policy: (runtime) => acp.AgyPrimarySessionPolicy(
            host: 'test-host',
            project: project.path,
            runtime: AbyssAgyOfficialBuild.version,
            policyVersion: 'test-1',
            workspaceDir: runtime.workspace,
          ),
          models: () => ['fixture-model'],
          changed: () {},
          approve: (_, request, _) async {
            asks++;
            return ApprovalAnswer(approval, model: request.model);
          },
          execute: (_, _) async {
            starts++;
            return 'fixture output';
          },
        );
    final candidate = await open(launcher);
    addTearDown(candidate.close);
    final body = {
      'name': 'request_dispatch',
      'arguments': {'description': 'Echo', 'prompt': 'Echo a marker'},
    };
    expect((await _call(url, 'tools/call', body)).containsKey('error'), isTrue);
    Future<Map<String, Object?>> send(String id, String text) {
      final result = candidate.messages.firstWhere(
        (m) => m['type'] == 'result',
      );
      candidate.write({
        'type': 'user',
        'uuid': id,
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': text},
          ],
        },
      });
      return result;
    }

    expect((await send('blocked', '/swarm echo'))['is_error'], isTrue);
    expect(launcher.launches, 0);
    native.onPrompt = (agent, primaryId) async {
      final own = {
        ...body,
        '_meta': {'antigravity.google/conversation_id': primaryId},
      };
      expect(
        (await _call(url, 'tools/call', own)).containsKey('error'),
        isTrue,
      );
      final permissionRequest = <String, Object?>{
        'sessionId': primaryId,
        'toolCall': {
          'title': 'MCP Tool request_dispatch',
          'rawInput': {
            'ServerName': 'abyss-fixture_team',
            'ToolName': 'request_dispatch',
            'Arguments': body['arguments'],
          },
        },
        'options': [
          {'kind': 'allow_once', 'optionId': 'allow'},
          {'kind': 'reject_once', 'optionId': 'reject'},
        ],
      };
      final permission = await agent.askHost(
        'session/request_permission',
        permissionRequest,
      );
      expect(
        (permission['result'] as Map)['outcome'],
        containsPair('optionId', 'allow'),
      );
      for (final foreign in [
        body,
        {
          ...body,
          '_meta': {'antigravity.google/conversation_id': 'foreign-fixture'},
        },
      ]) {
        expect(
          (await _call(url, 'tools/call', foreign)).containsKey('error'),
          isTrue,
        );
      }
      final changedArguments = {
        ...own,
        'arguments': {'description': 'Echo', 'prompt': 'Different'},
      };
      expect(
        (await _call(url, 'tools/call', changedArguments)).containsKey('error'),
        isTrue,
      );
      final reply = await _call(url, 'tools/call', own);
      final repeat = await agent.askHost(
        'session/request_permission',
        permissionRequest,
      );
      expect(
        (repeat['result'] as Map)['outcome'],
        containsPair('optionId', 'reject'),
      );
      expect(
        (await _call(url, 'tools/call', own)).containsKey('error'),
        isTrue,
      );
      expect(
        (reply['result'] as Map)['isError'] == true,
        approval == ApprovalDecision.deny,
      );
    };
    expect((await send('first', 'a synthetic task'))['is_error'], isFalse);
    expect(starts, 0);
    approval = ApprovalDecision.allowOnce;
    expect((await send('second', 'a synthetic task'))['is_error'], isFalse);
    expect(starts, 1);
    expect(asks, 2);
    final params = native.requests
        .singleWhere((row) => row.$1 == 'session/new')
        .$2;
    expect(params['cwd'], isNot(project.path));
    expect(params['mcpServers'], isEmpty);
    expect(native.methods, isNot(contains('session/load')));
    await ledger.flush();
    final hostId = candidate.hostSessionId;
    candidate.close();
    await candidate.exited;
    await candidate.endpointClosed;
    final resumed = FixtureAgent(null);
    final reopened = await open(_Launcher(resumed), resume: hostId);
    addTearDown(reopened.close);
    final result = reopened.messages.firstWhere((m) => m['type'] == 'result');
    reopened.write({
      'type': 'user',
      'uuid': 'reopened',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'Continue the original primary chat.'},
        ],
      },
    });
    expect((await result)['is_error'], isFalse);
    expect(resumed.methods, contains('session/resume'));
    expect(resumed.methods, isNot(contains('session/new')));
  }, skip: !AppEdition.isAbyss);
}
