import 'dart:async';
import 'dart:io';

import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/antigravity/abyss_acp_desktop_host.dart';
import 'package:baocode/kernel/antigravity/abyss_acp_product.dart';
import 'package:baocode/kernel/antigravity/abyss_acp_release_policy.dart';
import 'package:baocode/kernel/antigravity/agy_runtime.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/kernel_registry.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show FakeCli;

class _NeverSetup implements AgyRuntime {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Session launch must not invoke account setup');
}

class _LiveFake extends FakeCli implements StopsHostedTeamWorkers {
  _LiveFake() : super(answers: {'initialize': const {}});

  final _exited = Completer<void>();
  final stopped = <String>[];

  @override
  Future<void> get exited => _exited.future;

  @override
  void close() {
    if (closed) return;
    super.close();
    _exited.complete();
  }

  @override
  bool stopWorker(String taskId) {
    stopped.add(taskId);
    return true;
  }
}

void main() {
  final ref = modelRef('fixture-acp', 'chosen');
  late Directory root;
  late AgentTaskLedger ledger;
  late ModelProviders providers;
  late ModelProviders previous;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('abyss-product-route-');
    DataDirectory.current = DataDirectory(root.path);
    ledger = await AgentTaskLedger.open(path: p.join(root.path, 'tasks.json'));
    previous = ModelProviders.current;
    providers = ModelProviders.memory(
      providers: [
        const ModelProvider(
          id: 'fixture-acp',
          name: 'ACP fixture',
          protocol: ProviderProtocol.agy,
          models: [
            ProviderModel(id: 'chosen'),
            ProviderModel(id: 'unsigned'),
          ],
          roles: ProviderRoles(main: 'chosen'),
        ),
      ],
    );
    ModelProviders.current = providers;
  });

  tearDown(() async {
    ModelProviders.current = previous;
    providers.dispose();
    await ledger.flush();
    await root.delete(recursive: true);
  });

  test(
    'production factory never substitutes CLI for a blocked ACP choice',
    () async {
      final kernel = KernelRegistry.claudeCode.create(
        KernelContext(
          cwd: root.path,
          settings: {KernelChoiceKind.model.name: ref},
        ),
      ) as ClaudeCodeKernel;
      addTearDown(kernel.dispose);
      expect(
        kernel.model.options.map((option) => option.id),
        isNot(contains(ref)),
      );
      kernel.send(const KernelTurn(id: 'blocked', text: 'synthetic'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(kernel.health.status, KernelHealthStatus.failed);
      expect(kernel.health.message, contains('Antigravity ACP'));
    },
    skip: !AppEdition.isAbyss,
  );

  test('real factory routes an explicitly chosen eligible model to the leased host', () async {
    final transport = _LiveFake();
    final entered = Completer<AbyssAcpDesktopRequest>();
    final service =
        AbyssAcpProductService<AbyssAcpDesktopRequest, ClaudeCodeTransport>(
          policy: const AbyssAcpReleasePolicy(
            reviewed: [
              AbyssAcpReviewedCompatibility(
                runtimeVersion: 'fixture',
                policyVersion: 'fixture-policy',
              ),
            ],
          ),
          readiness: () async => const AbyssAcpProductReadiness(
            runtimeVersion: 'fixture',
            policyVersion: 'fixture-policy',
            setupVerified: true,
          ),
          launch: (request, _) async {
            entered.complete(request);
            return (session: transport, exited: transport.exited);
          },
          shutdown: (session) async {
            session.close();
            await session.exited;
            return true;
          },
        );
    addTearDown(service.close);
    final host = AbyssAcpDesktopHost(
      service: service,
      setupRuntime: _NeverSetup(),
      canSetUp: true,
      isSignedInModel: (id, model) => id == 'fixture-acp' && model == 'chosen',
    );
    final kernel = KernelRegistry.createClaude(
      KernelContext(cwd: root.path),
      abyssAcp: host,
      taskLedger: Future.value(ledger),
    );
    addTearDown(kernel.dispose);
    expect(kernel.executionCore, ClaudeCore.cli.name);
    expect(kernel.model.options.map((entry) => entry.id), contains(ref));
    expect(
      kernel.model.options.map((entry) => entry.id),
      isNot(contains(modelRef('fixture-acp', 'unsigned'))),
    );
    kernel.model.select(ref);
    kernel.send(const KernelTurn(id: 'allowed', text: 'synthetic'));
    final request = await entered.future.timeout(const Duration(seconds: 3));
    expect(request.launch.agy, isTrue);
    expect(request.launch.model, 'chosen');
    expect(request.launch.resume, isNull);
    expect(request.launch.sdkServers, isEmpty);
    expect(request.ledger, same(ledger));
    for (var i = 0; i < 40 && transport.users.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(transport.users, hasLength(1));
    expect(kernel.executionCore, 'agy');
    expect(kernel.model.options.map((entry) => entry.id), [ref]);
    expect(kernel.mode.options.map((entry) => entry.id), [
      'agent',
      'ask',
      'plan',
    ]);
    expect(kernel.permission.options.map((entry) => entry.id), [
      'default',
      'acceptEdits',
      'dontAsk',
      'bypassPermissions',
    ]);
    kernel.permission.select('bypassPermissions');
    expect(kernel.permission.selected, 'bypassPermissions');
    kernel.model.select('default');
    expect(kernel.model.selected, ref);
  }, skip: !AppEdition.isAbyss);
}
