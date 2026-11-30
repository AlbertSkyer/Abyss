import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show newUuid;
import 'package:bao_remote/acp.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/antigravity/abyss_agy_ownership.dart';
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_guarded_acp_transport.dart';
import 'package:baocode/kernel/antigravity/abyss_team_acp_candidate.dart';
import 'package:baocode/kernel/claude_code/abyss_team_configured_worker.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/process_transport_io.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../tool/abyss_developer_harness.dart' show readAbyssHarnessState;

void main() {
  final path = Platform.environment['ABYSS_ACP_DESKTOP_LIVE_STATE'];
  final cli = Platform.environment['ABYSS_WORKER_TEST_CLI'];
  test(
    'official ACP uses host approval and keeps native main context after restarting',
    () async {
      final state = await readAbyssHarnessState(path!);
      expect(state.phase, 'authenticated');
      final local = await Directory.systemTemp.createTemp(
        'abyss-acp-desktop-live-',
      );
      addTearDown(() => local.delete(recursive: true));
      final config = p.join(local.path, 'chat');
      ClaudeEnvironment.use({'HOME': local.path, 'CLAUDE_CONFIG_DIR': config});
      addTearDown(() => ClaudeEnvironment.use(null));
      final ledger = await AgentTaskLedger.open(
        path: p.join(local.path, 'tasks.json'),
      );
      final ownership = AbyssAgyOwnership(p.join(local.path, 'primary.json'));
      const providerId = 'fixture';
      const upstreamModel = 'abyss-local-model';
      final model = modelRef(providerId, upstreamModel);
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final oldRegistry = ProcessTransport.registry;
      ProcessTransport.registry = ClaudeProcessRegistry(
        file: File(p.join(local.path, 'processes.json')),
      );
      addTearDown(() async {
        await ProcessTransport.stopAll();
        ProcessTransport.registry = oldRegistry;
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const workerResult = 'ABYSS_TEAM_WORKER_DONE';
      server.listen((request) async {
        try {
          final input = await utf8.decoder.bind(request).join();
          request.response.headers.contentType = ContentType.json;
          if (request.uri.path.endsWith('/count_tokens')) {
            request.response.write('{"input_tokens":20}');
          } else if (request.uri.path.endsWith('/messages') &&
              (jsonDecode(input) as Map)['model'] == upstreamModel) {
            request.response.write(
              jsonEncode({
                'id': 'msg_fixture',
                'type': 'message',
                'role': 'assistant',
                'model': model,
                'stop_reason': 'end_turn',
                'content': [
                  {'type': 'text', 'text': workerResult},
                ],
                'usage': {'input_tokens': 10, 'output_tokens': 4},
              }),
            );
          } else {
            request.response.statusCode = 400;
          }
        } finally {
          await request.response.close();
        }
      });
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
      final worker = AbyssTeamConfiguredWorker(
        ledger: ledger,
        root: Directory(p.join(local.path, 'workers')),
        executable: cli!,
        grant: (id, name) async => proxy.workerEndpoint(id, name),
      );
      final executions =
          <({String cli, String member, String model, bool resume})>[];
      var starts = 0;
      var approvals = 0;
      var phase = 'deny';
      final marker = 'ABYSS-CONTEXT-${newUuid().substring(0, 8)}';
      const descriptorId = 'claude-code';
      late AbyssTeamAcpCandidate candidate;
      ClaudeCodeKernel open({String? resume}) => ClaudeCodeKernel(
        KernelDescriptor(
          id: descriptorId,
          label: 'Acceptance',
          icon: Icons.terminal,
          description: 'Dedicated ACP acceptance',
          create: (_) => throw UnimplementedError(),
        ),
        KernelContext(
          cwd: state.project,
          resume: resume == null
              ? null
              : SessionRecord(
                  id: resume,
                  cwd: state.project,
                  title: 'Acceptance',
                  updatedAt: DateTime.now(),
                ),
        ),
        start: (_) async => fail('No ordinary transport fallback'),
        providers: ModelProviders.memory(providers: const []),
        taskLedger: Future.value(ledger),
        guardedAcp: (launch, store, approve, changed) async {
          candidate = await AbyssTeamAcpCandidate.start(
            launch: launch,
            retainedEndpoint: state.endpoint.uri,
            provision: (uri) async => AbyssPreparedAgyRuntime(
              AbyssAgyGuard(
                root: state.root,
                projectRoot: state.project,
                proposalIdentity: state.identity,
                mcpEndpoint: AbyssAgyMcpEndpoint(uri),
              ),
            ),
            policy: (runtime) => AgyPrimarySessionPolicy(
              host: 'guarded-desktop-live',
              project: state.project,
              runtime: state.agyVersion,
              policyVersion: 'team-live-1',
              workspaceDir: runtime.workspace,
            ),
            ownership: ownership,
            ledger: store,
            models: () => [model],
            approve: approve,
            changed: changed,
            execute: (work, cancelled) async {
              starts++;
              expect(work.model, model);
              executions.add((
                cli: work.session,
                member: work.member,
                model: work.model,
                resume: work.resume,
              ));
              return worker.execute(work, cancelled);
            },
          );
          return candidate;
        },
      );
      Future<({bool errored, bool echoed, bool workerEcho})> send(
        ClaudeCodeKernel kernel,
        String text,
      ) async {
        final turn = newUuid();
        final done =
            Completer<({bool errored, bool echoed, bool workerEcho})>();
        var errored = false;
        var echoed = false;
        var workerEcho = false;
        final sub = kernel.events.listen((event) {
          if (event case InteractionRequested(
            request: final AgentApprovalRequest request,
          )) {
            approvals++;
            final answer = ApprovalAnswer(
              phase == 'deny'
                  ? ApprovalDecision.deny
                  : ApprovalDecision.allowOnce,
              model: model,
            );
            scheduleMicrotask(() => kernel.answer(request.id, answer));
          }
          if (event case ItemUpserted(item: final NoticeItem notice)
              when notice.kind == NoticeKind.error) {
            errored = true;
          }
          if (event case ItemUpserted(item: final AssistantTextItem item)) {
            echoed |= item.text.contains(marker);
            workerEcho |= item.text.contains(workerResult);
          }
          if (event is TurnEnded && event.turnId == turn && !done.isCompleted) {
            done.complete((
              errored: errored || event.interrupted,
              echoed: echoed,
              workerEcho: workerEcho,
            ));
          }
        });
        try {
          kernel.send(KernelTurn(id: turn, text: text));
          return await done.future.timeout(const Duration(seconds: 75));
        } finally {
          await sub.cancel();
        }
      }

      final first = open();
      addTearDown(first.dispose);
      const proposal =
          'Call the predeclared Abyss MCP request_dispatch tool exactly once with description Echo and prompt Echo PING. If its result contains a worker result, reply with it exactly. Do not take any other action or retry.';
      final denied = await send(
        first,
        'Remember this marker for my next session: $marker. $proposal',
      );
      expect(
        denied.errored,
        isFalse,
        reason: 'Official model turn should complete',
      );
      expect(
        approvals,
        1,
        reason: 'The real official MCP must reach the desktop approval broker',
      );
      expect(starts, 0);
      phase = 'approve';
      final accepted = await send(first, proposal);
      expect(accepted.errored, isFalse);
      expect(
        accepted.workerEcho,
        isTrue,
        reason: 'ACP must relay the approved CLI worker result',
      );
      expect(approvals, 2);
      expect(starts, 1);
      await ledger.flush();
      final id = candidate.hostSessionId;
      final previous = candidate;
      first.dispose();
      await previous.endpointClosed;
      final again = open(resume: id);
      addTearDown(again.dispose);
      final member = ledger.membersFor(id).single;
      final answer = await send(
        again,
        'First state the exact marker I told you to remember. Then call Abyss MCP request_dispatch '
        'exactly once to continue member_id ${member.memberId}, with description Continue Echo and prompt Echo again. '
        'Repeat both the remembered marker and the resulting worker text in your final answer. No other tools or retries.',
      );
      expect(answer.errored, isFalse);
      expect(answer.echoed, isTrue);
      expect(answer.workerEcho, isTrue);
      expect(candidate.hostSessionId, id);
      expect(approvals, 3);
      expect(starts, 2);
      expect(executions.first.resume, isFalse);
      expect(executions.last.resume, isTrue);
      expect(executions.last.cli, executions.first.cli);
      expect(executions.last.member, executions.first.member);
      expect(executions.last.model, executions.first.model);

      // The model saying it could not delegate is not evidence. Require the
      // official runtime's tool result to carry the hook's denial reason.
      final nativeCalls = <String, String>{};
      final nativeDenials = <String>{};
      var routedNativeWorker = false;
      final wire = candidate.messages.listen((event) {
        if (event case {'type': 'system', 'subtype': 'task_started'}) {
          routedNativeWorker = true;
        }
        if (event case {'message': {'content': final List blocks}}) {
          for (final block in blocks) {
            if (block
                case {
                  'type': 'tool_use',
                  'name': final String name,
                  'id': final String id,
                }
                when name == 'Agent' || name == 'Swarm') {
              nativeCalls[id] = name;
            }
            if (block
                case {
                  'type': 'tool_result',
                  'tool_use_id': final String id,
                  'is_error': true,
                  'content': final Object content,
                }
                when nativeCalls.containsKey(id) &&
                    jsonEncode(content)
                        .contains(AbyssAgyHookPolicy.denyReason)) {
              nativeDenials.add(id);
            }
          }
        }
      });
      phase = 'deny';
      try {
        final swarm = await send(again, '/swarm echo a synthetic marker');
        expect(
          swarm.errored,
          isTrue,
          reason: 'Host must reject the slash command',
        );
        expect(nativeCalls, isEmpty);
        final native = await send(
          again,
          'Call the native invoke_subagent tool exactly once with TypeName '
          'research (the built-in worker), Role Synthetic echo, and Prompt: '
          'Reply PING without using tools. Do not retry, use MCP, or use other '
          'tools. If the native tool is unavailable or denied, stop.',
        );
        expect(native.errored, isFalse);
        expect(starts, 2);
        expect(approvals, 3);
        expect(routedNativeWorker, isFalse);
        expect(
          nativeCalls.values,
          contains('Agent'),
          reason: 'No official runtime agent invocation; probe inconclusive',
        );
        expect(nativeDenials, unorderedEquals(nativeCalls.keys));
      } finally {
        await wire.cancel();
      }
    },
    skip:
        !AppEdition.isAbyss ||
        !Platform.isWindows ||
        path == null ||
        cli == null,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
