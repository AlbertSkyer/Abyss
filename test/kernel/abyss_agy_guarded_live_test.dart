import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_guarded_acp_transport.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final exe = Platform.environment['ABYSS_GUARD_TEST_AGY'];
  test(
    'official pinned runtime starts with its isolated hook and plugin, without model traffic',
    () async {
      final root = await Directory.systemTemp.createTemp('abyss-guard-live-');
      addTearDown(() => root.delete(recursive: true));
      final workspace = await Directory(p.join(root.path, 'project')).create();
      var lists = 0;
      final endpoint = await acp.McpHttpServer.startPredeclared((
        message,
      ) async {
        final method = message['method'];
        if (method == 'tools/list') lists++;
        return {
          'jsonrpc': '2.0',
          'id': message['id'],
          'result': switch (method) {
            'initialize' => {
              'protocolVersion': '2025-03-26',
              'capabilities': {'tools': <String, Object?>{}},
              'serverInfo': {'name': 'abyss-test', 'version': '1'},
            },
            'tools/list' => {
              'tools': [
                {
                  'name': 'list_members',
                  'description': 'Synthetic marker only',
                  'inputSchema': {'type': 'object'},
                },
              ],
            },
            _ => <String, Object?>{},
          },
        };
      });
      addTearDown(endpoint.close);
      final guard = AbyssAgyGuard(
        root: p.join(root.path, 'guard'),
        projectRoot: workspace.path,
        proposalIdentity: const AbyssAgyProposalIdentity(
          pluginName: 'abyss-team-smoke',
          serverKey: 'team',
        ),
        mcpEndpoint: AbyssAgyMcpEndpoint(endpoint.url),
      );
      final prepared = await guard.prepare(binarySource: File(exe!));
      final steps = prepared.mcpInstallSteps!;
      for (final arguments in [
        steps.validateArguments,
        steps.installArguments,
      ]) {
        final result = await Process.run(
          steps.executable,
          arguments,
          environment: steps.environment,
          includeParentEnvironment: false,
          workingDirectory: steps.workingDirectory,
        ).timeout(const Duration(seconds: 30));
        expect(
          result.exitCode,
          0,
          reason: 'The official plugin command must accept the host fixture',
        );
      }
      final runtime = AbyssPreparedAgyRuntime(guard);
      addTearDown(runtime.stopAll);
      expect(
        Directory(p.join(guard.configDirectory, 'plugins')).existsSync(),
        isTrue,
      );
      Future<acp.AcpConnection> start() async {
        final native = await runtime.start(runtime.workspace);
        final client = acp.AcpConnection(
          native,
          onRequest: (_, _) async =>
              throw const acp.AcpError(-32601, 'Not available'),
          onNotification: (_, _) {},
        );
        addTearDown(client.close);
        final handshake = await client
            .request('initialize', acp.agyHello)
            .timeout(const Duration(seconds: 15));
        expect(handshake['protocolVersion'], 1);
        return client;
      }

      final client = await start();
      // Some builds can allocate a session and report a static model catalog
      // before login. Neither success nor an authentication challenge tests
      // which account a model prompt would use; this fixture never prompts.
      final params = {'cwd': runtime.workspace, 'mcpServers': <Object>[]};
      final Map<String, Object?> opened;
      try {
        opened = await client
            .request('session/new', params)
            .timeout(const Duration(seconds: 20));
      } on acp.AcpError catch (err) {
        expect(err.message.toLowerCase(), contains('authentication'));
        markTestSkipped(
          'This official build requires login before creating a session.',
        );
        return;
      }
      final id = opened['sessionId'];
      expect(id, isA<String>());
      expect(lists, greaterThan(0));
      final beforeResume = lists;
      client.close();
      await client.exited.timeout(const Duration(seconds: 8));
      final resumed = await start();
      final result = await resumed
          .request('session/resume', {...params, 'sessionId': id})
          .timeout(const Duration(seconds: 20));
      expect(result['sessionId'] ?? id, id);
      expect(result, contains('models'));
      expect(lists, greaterThan(beforeResume));
    },
    skip: !AppEdition.isAbyss || !Platform.isWindows || exe == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
