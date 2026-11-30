import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_guarded_acp_transport.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../tool/abyss_developer_harness.dart';

class _HarnessAgent implements acp.AcpTransport {
  _HarnessAgent() {
    _exit.future.ignore();
  }

  final _out = StreamController<Map<String, Object?>>.broadcast();
  final _exit = Completer<acp.AcpExit>();
  final requests = <(String, Map<String, Object?>)>[];

  List<String> get methods => [for (final (method, _) in requests) method];

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<acp.AcpExit> get exited => _exit.future;

  @override
  void write(Map<String, Object?> message) {
    final method = message['method'];
    if (method is! String) return;
    final params = (message['params'] as Map?)?.cast<String, Object?>() ?? {};
    requests.add((method, params));
    final id = message['id'];
    if (id == null) return;
    final result = switch (method) {
      'initialize' => <String, Object?>{'protocolVersion': 1},
      'authenticate' => <String, Object?>{},
      _ => <String, Object?>{},
    };
    _out.add({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  @override
  void close() {
    if (_exit.isCompleted) return;
    _exit.complete(const acp.AcpExit(0));
    unawaited(_out.close());
  }
}

class _Launcher implements AbyssAgyProcessLauncher {
  _Launcher(this.agent);

  final _HarnessAgent agent;
  int launches = 0;

  @override
  Future<acp.AcpTransport> start(AbyssAgyLaunchSpec spec) async {
    launches++;
    return agent;
  }
}

Future<Map<String, Object?>> _mcpCall(
  Uri uri,
  String method, [
  Map<String, Object?>? params,
]) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(uri);
    request.headers.contentType = ContentType.json;
    request.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': method,
        'params': ?params,
      }),
    );
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    return jsonDecode(await utf8.decoder.bind(response).join())
        as Map<String, Object?>;
  } finally {
    client.close(force: true);
  }
}

void main() {
  test('provisions a tracked guarded root and authenticates only on opt-in', () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final temp = await Directory.systemTemp.createTemp('abyss-harness-');
    addTearDown(() => temp.delete(recursive: true));
    final project = await Directory(p.join(temp.path, 'project')).create();
    final userHome = await Directory(p.join(temp.path, 'test-user')).create();
    final system = await Directory(p.join(temp.path, 'system')).create();
    final shell = await File(p.join(system.path, 'powershell.exe'))
        .writeAsString('fixture');
    final source = File(p.join(temp.path, 'agy.exe'))
      ..writeAsStringSync('pinned fixture');
    final build = acp.AgyBuild(
      version: AbyssAgyOfficialBuild.version,
      target: AbyssAgyOfficialBuild.target,
      url: AbyssAgyOfficialBuild.url,
      sha512: sha512.convert(await source.readAsBytes()).toString(),
    );
    final root = p.join(temp.path, 'guard');
    final statePath = p.join(temp.path, 'state.json');
    final pluginCalls = <List<String>>[];
    final pluginHomes = <String>[];

    AbyssAgyGuard guardFor({
      required String root,
      required String projectRoot,
      required AbyssAgyProposalIdentity proposalIdentity,
      required AbyssAgyMcpEndpoint mcpEndpoint,
    }) => AbyssAgyGuard(
      root: root,
      projectRoot: projectRoot,
      proposalIdentity: proposalIdentity,
      mcpEndpoint: mcpEndpoint,
      homeDirectory: userHome.path,
      parentEnvironment: {'SYSTEMROOT': system.path},
      powershellPath: shell.path,
      pinnedBuild: build,
      allowUnofficialBuild: true,
      isWindows: true,
      isAbyss: true,
    );

    Future<AbyssHarnessPluginResult> runPlugin({
      required String executable,
      required List<String> arguments,
      required Map<String, String> environment,
      required String workingDirectory,
      required Duration timeout,
    }) async {
      pluginCalls.add(arguments);
      pluginHomes.add(environment['HOME'] ?? '');
      final isList = arguments.length == 3 && arguments[1] == 'list';
      return (
        exitCode: 0,
        stdout: isList
            ? jsonEncode({
                'plugins': [
                  {'name': abyssHarnessPluginName, 'enabled': true},
                ],
              })
            : '',
        stderr: '',
      );
    }

    final agent = _HarnessAgent();
    final launcher = _Launcher(agent);
    final dependencies = AbyssHarnessDependencies(
      guardFactory: guardFor,
      pluginRunner: runPlugin,
      runtimeFactory: (guard) =>
          AbyssPreparedAgyRuntime(guard, launcher: launcher),
    );

    final provisioned = await provisionAbyssHarness(
      root: root,
      project: project.path,
      binarySource: source,
      statePath: statePath,
      dependencies: dependencies,
    );
    expect(File(statePath).existsSync(), isTrue);
    expect(provisioned.state.phase, 'provisioned');
    expect(provisioned.state.serverName, abyssHarnessIdentity.serverName);
    expect(provisioned.pluginCommands, hasLength(3));
    expect(pluginCalls.map((args) => args.take(2).join(' ')), [
      'plugin validate',
      'plugin install',
      'plugin list',
    ]);
    expect(pluginHomes, everyElement(p.join(root, 'home')));

    // guard.json tracks only host, port and a digest, never the secret path.
    final guardText = File(p.join(root, 'guard.json')).readAsStringSync();
    final guardJson = jsonDecode(guardText) as Map<String, Object?>;
    final tracked =
        (guardJson['mcp'] as Map<String, Object?>)['endpoint']
            as Map<String, Object?>;
    expect(
      tracked['urlSha256'],
      sha256.convert(utf8.encode(provisioned.state.endpointUrl)).toString(),
    );
    final secret = Uri.parse(provisioned.state.endpointUrl).pathSegments.single;
    expect(guardText, isNot(contains(secret)));

    // The tracked endpoint advertises the team surface and refuses every call.
    final endpoint = await acp.McpHttpServer.startPredeclared(
      abyssDeveloperHarnessMcpHandler,
      retainedEndpoint: Uri.parse(provisioned.state.endpointUrl),
    );
    addTearDown(endpoint.close);
    final list = await _mcpCall(endpoint.url, 'tools/list');
    final tools = ((list['result'] as Map)['tools'] as List)
        .map((tool) => (tool as Map)['name'])
        .toSet();
    expect(tools, {'request_dispatch', 'task_status', 'list_members'});
    final call = await _mcpCall(endpoint.url, 'tools/call', {
      'name': 'request_dispatch',
      'arguments': {'description': 'x', 'prompt': 'y'},
    });
    expect(call.containsKey('error'), isTrue);
    await endpoint.close();

    final status = await readAbyssHarnessStatus(
      state: await readAbyssHarnessState(statePath),
      dependencies: dependencies,
    );
    expect(status.verified, isTrue);
    expect(status.guardHome, p.join(root, 'home'));

    // No --oauth: no process, no state change.
    await expectLater(
      loginAbyssHarness(
        state: await readAbyssHarnessState(statePath),
        statePath: statePath,
        oauth: false,
        dependencies: dependencies,
      ),
      throwsA(
        isA<AbyssHarnessException>().having(
          (error) => error.exitCode,
          'exitCode',
          2,
        ),
      ),
    );
    expect(launcher.launches, 0);
    expect(agent.requests, isEmpty);

    final notices = <String>[];
    final loggedIn = await loginAbyssHarness(
      state: await readAbyssHarnessState(statePath),
      statePath: statePath,
      oauth: true,
      dependencies: dependencies,
      log: notices.add,
    );
    expect(loggedIn.authenticated, isTrue);
    expect(loggedIn.browserNoticePrinted, isTrue);
    expect(loggedIn.browserOpenedByHarness, isFalse);
    expect(loggedIn.modelPromptSent, isFalse);
    expect(notices.join('\n'), contains('BROWSER NOTICE'));
    expect(notices.join('\n'), contains('does not open a browser'));
    expect(launcher.launches, 1);
    expect(agent.methods, ['initialize', 'authenticate']);
    expect(agent.requests.last.$2['methodId'], 'oauth-personal');
    expect(agent.methods, isNot(contains('session/new')));
    expect(agent.methods, isNot(contains('session/prompt')));
    expect((await readAbyssHarnessState(statePath)).phase, 'authenticated');

    final output = StringBuffer();
    final errors = StringBuffer();
    expect(
      await runAbyssDeveloperHarness(
        ['prompt'],
        dependencies: dependencies,
        out: output.write,
        err: errors.write,
      ),
      2,
    );
    expect(errors.toString(), contains('separate action'));
    expect(output.toString(), isEmpty);
  });
}
