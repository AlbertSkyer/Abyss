import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show newUuid;
import 'package:baocode/kernel/claude_code/abyss_team_configured_worker.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/process_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final exe = Platform.environment['ABYSS_WORKER_TEST_CLI'];
  test(
    'real CLI worker creates and resumes the exact reserved session over loopback',
    () async {
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final temp = await Directory.systemTemp.createTemp('abyss-worker-live-');
      addTearDown(() => temp.delete(recursive: true));
      final oldRegistry = ProcessTransport.registry;
      ProcessTransport.registry = ClaudeProcessRegistry(
        file: File(p.join(temp.path, 'processes.json')),
      );
      addTearDown(() async {
        await ProcessTransport.stopAll();
        ProcessTransport.registry = oldRegistry;
      });
      final project = await Directory(p.join(temp.path, 'project')).create();
      final root = await Directory(p.join(temp.path, 'workers')).create();
      final ledger = await AgentTaskLedger.open(
        path: p.join(temp.path, 'ledger.json'),
      );
      final workerId = newUuid();
      const providerId = 'fixture';
      const upstreamModel = 'abyss-local-model';
      final model = modelRef(providerId, upstreamModel);
      const marker = 'ABYSS_WORKER_PERSISTENCE_3Q2R';
      final seen = <String>[];
      var resumedWithContext = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        try {
          final body = await utf8.decoder.bind(request).join();
          if (request.uri.path.endsWith('/count_tokens')) {
            request.response.headers.contentType = ContentType.json;
            request.response.write('{"input_tokens":20}');
            return;
          }
          if (!request.uri.path.endsWith('/messages')) {
            request.response.statusCode = 404;
            return;
          }
          final data = jsonDecode(body) as Map;
          if (data['model'] != upstreamModel) {
            request.response.statusCode = 400;
            return;
          }
          final messages = jsonEncode(data['messages']);
          final isResume = messages.contains('repeat your remembered token');
          final result = isResume && !messages.contains(marker)
              ? 'CONTEXT_MISSING'
              : marker;
          resumedWithContext |= isResume && result == marker;
          seen.add(result);
          final msg = {
            'id': 'msg_${seen.length}',
            'type': 'message',
            'role': 'assistant',
            'model': upstreamModel,
            'content': [
              {'type': 'text', 'text': result},
            ],
            'stop_reason': 'end_turn',
            'stop_sequence': null,
            'usage': {'input_tokens': 10, 'output_tokens': 4},
          };
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(msg));
        } finally {
          await request.response.close();
        }
      });
      ledger.bindWorker(
        sessionId: 'main',
        memberId: 'member',
        cliSessionId: workerId,
        model: model,
        description: 'Synthetic text only',
      );
      final provider = ModelProvider(
        id: providerId,
        name: 'Fixture',
        protocol: ProviderProtocol.anthropic,
        baseUrl: 'http://127.0.0.1:${server.port}',
        models: const [ProviderModel(id: upstreamModel)],
      );
      final proxy = ModelProxy(
        provider: (id) => id == providerId ? provider : null,
        key: (_) async => 'fixture-only',
      );
      addTearDown(proxy.close);
      final host = AbyssTeamConfiguredWorker(
        ledger: ledger,
        root: root,
        executable: exe!,
        grant: (id, name) async => proxy.workerEndpoint(id, name),
      );
      for (final (index, resume) in [false, true].indexed) {
        final key = 'task-$index';
        ledger.recordStart(
          sessionId: 'main',
          toolUseId: key,
          memberId: 'member',
          taskId: key,
        );
        await ledger.flush();
        final reply = await host.execute((
          project: project.path,
          session: workerId,
          team: 'main',
          member: 'member',
          taskId: key,
          model: model,
          prompt: resume
              ? 'Please repeat your remembered token.'
              : 'Remember $marker.',
          resume: resume,
        ), Completer<void>().future);
        expect(reply, marker);
        ledger.recordEnd(
          'main',
          key,
          status: AgentTaskStatus.completed,
          result: reply,
        );
        await ledger.flush();
      }
      expect(seen, everyElement(marker));
      expect(resumedWithContext, isTrue);
    },
    skip: exe == null
        ? 'Set ABYSS_WORKER_TEST_CLI to an isolated official executable'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
