import 'dart:async';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:path/path.dart' as p;

import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import '../claude_code/abyss_team_configured_worker.dart';
import '../claude_code/abyss_team_dispatch.dart' show AbyssTeamApprove;
import '../claude_code/agent_task_ledger.dart';
import '../claude_code/claude_code_transport.dart';
import 'abyss_acp_availability.dart';
import 'abyss_acp_product.dart';
import 'abyss_acp_release_policy.dart';
import 'abyss_agy_ownership.dart';
import 'abyss_guarded_acp_transport.dart';
import 'abyss_team_acp_candidate.dart';
import 'agy_runtime.dart';

typedef AbyssAcpDesktopRequest = ({
  String providerId,
  ClaudeLaunch launch,
  AgentTaskLedger ledger,
  AbyssTeamApprove approve,
  void Function() tasksChanged,
});

/// App-owned dependency shared by the model settings and the desktop kernel.
/// Absence is deliberate until a verified official execution policy exists.
final class AbyssAcpDesktopHost {
  const AbyssAcpDesktopHost({
    required this.service,
    required this.setupRuntime,
    required this.canSetUp,
    required this.isSignedInModel,
  });

  static const AbyssAcpDesktopHost? production = null;

  /// Composes the guarded runtime and worker with the product lease. The
  /// installer/login adapter must supply an already bound, verified profile.
  factory AbyssAcpDesktopHost.forPreparedProfile({
    required AgyRuntime setupRuntime,
    required AbyssAcpProductReadiness expected,
    required AbyssAcpProductReadinessProbe verifySetup,
    required Future<Uri> Function() retainedEndpoint,
    required Future<AbyssPreparedAgyRuntime> Function(String project, Uri uri)
    prepare,
    required Directory hostState,
    required ModelProviders providers,
    required Future<String> Function() workerExecutable,
    required bool Function(String providerId, String modelId) isSignedInModel,
    AbyssAcpReleasePolicy policy = AbyssAcpReleasePolicy.production,
  }) {
    final canSetUp = policy
        .evaluate(
          runtimeVersion: expected.runtimeVersion,
          policyVersion: expected.policyVersion,
          context: const AbyssAcpReleaseContext(),
        )
        .canSetUp;
    final ownership = AbyssAgyOwnership(p.join(hostState.path, 'primary.json'));
    final service =
        AbyssAcpProductService<AbyssAcpDesktopRequest, ClaudeCodeTransport>(
          policy: policy,
          readiness: () async {
            if (!canSetUp) return expected;
            final verified = await verifySetup();
            if (verified.runtimeVersion != expected.runtimeVersion ||
                verified.policyVersion != expected.policyVersion) {
              throw StateError('ACP profile revision changed');
            }
            return verified;
          },
          launch: (request, permission) async {
            final model = request.launch.model;
            if (model == null || !isSignedInModel(request.providerId, model)) {
              throw const ClaudeUnavailable(
                'Sign in to the selected ACP model again',
              );
            }
            final worker = AbyssTeamConfiguredWorker(
              ledger: request.ledger,
              root: Directory(p.join(hostState.path, 'workers')),
              executable: await workerExecutable(),
            );
            final candidate = await AbyssTeamAcpCandidate.start(
              launch: request.launch,
              retainedEndpoint: await retainedEndpoint(),
              provision: (uri) async {
                final runtime = await prepare(request.launch.cwd, uri);
                if (await runtime.version() !=
                    permission.readiness.runtimeVersion) {
                  throw StateError('ACP profile runtime changed');
                }
                return runtime;
              },
              policy: (runtime) => acp.AgyPrimarySessionPolicy(
                host: 'abyss-desktop',
                project: request.launch.cwd,
                workspaceDir: runtime.workspace,
                runtime: permission.readiness.runtimeVersion,
                policyVersion: permission.readiness.policyVersion,
              ),
              ownership: ownership,
              ledger: request.ledger,
              models: () => _workerModels(providers),
              approve: request.approve,
              execute: worker.execute,
              changed: request.tasksChanged,
            );
            return (session: candidate, exited: candidate.exited);
          },
          shutdown: (transport) async {
            transport.close();
            await transport.exited;
            return true;
          },
        );
    return AbyssAcpDesktopHost(
      service: service,
      setupRuntime: setupRuntime,
      canSetUp: canSetUp,
      isSignedInModel: isSignedInModel,
    );
  }

  static List<String> _workerModels(ModelProviders providers) => [
    for (final entry in providers.subagentPoolEntries)
      if ((entry.provider, entry.model) case (final provider?, final model?)
          when provider.enabled &&
              provider.connected &&
              model.enabled &&
              !model.missing &&
              !model.kind.generatesImages &&
              provider.protocolOf(model) != ProviderProtocol.agy &&
              provider.protocolOf(model) != ProviderProtocol.antigravity)
        entry.ref,
  ];

  final AbyssAcpProductService<AbyssAcpDesktopRequest, ClaudeCodeTransport>
  service;
  final AgyRuntime setupRuntime;
  final bool canSetUp;
  final bool Function(String providerId, String modelId) isSignedInModel;

  bool offers(
    ModelProvider provider,
    ProviderModel model,
    AbyssAcpReleaseContext context,
  ) =>
      canSetUp &&
      context.refusedReason == null &&
      provider.protocol == ProviderProtocol.agy &&
      provider.enabled &&
      provider.protocolOf(model) == ProviderProtocol.agy &&
      model.enabled &&
      !model.missing &&
      !model.kind.generatesImages &&
      isSignedInModel(provider.id, model.id);

  /// This is stricter than exposing a setup page: acquire independently checks
  /// the current readiness and drains the old session before a new one can start.
  Future<ClaudeCodeTransport> acquire(
    AbyssAcpDesktopRequest request,
    AbyssAcpReleaseContext context,
  ) async {
    final lease = await service.acquire(request, context: context);
    return _LeasedAcpTransport(lease);
  }
}

final class _LeasedAcpTransport
    implements ClaudeCodeTransport, StopsHostedTeamWorkers {
  _LeasedAcpTransport(this._lease) {
    _lease.exited
        .then<void>(
          (_) => close(),
          onError: (Object _, StackTrace _) {
            close();
          },
        )
        .ignore();
  }

  final AbyssAcpProductLease<ClaudeCodeTransport> _lease;
  final _drained = Completer<void>();
  bool _closing = false;
  ClaudeCodeTransport get _transport => _lease.session;

  @override
  Stream<Map<String, Object?>> get messages => _transport.messages;

  @override
  void write(Map<String, Object?> message) {
    if (_closing) throw StateError('The protected ACP session is closing');
    _transport.write(message);
  }

  @override
  Future<void> get exited => _drained.future;

  @override
  void close() {
    if (_closing) return;
    _closing = true;
    // Signal teardown completion even when the service has poisoned the
    // lease. Subsequent acquisitions will then give the drain-specific error.
    _drained.complete(_lease.release().then<void>((_) {}));
  }

  @override
  bool stopWorker(String taskId) => switch (_transport) {
    final StopsHostedTeamWorkers workers => workers.stopWorker(taskId),
    _ => false,
  };
}

/// A shared product predicate; a reviewed release without a wired host must
/// not advertise an install or sign-in action.
bool get abyssAcpSetupOffered =>
    AbyssAcpAvailability.canSetUp &&
    (AbyssAcpDesktopHost.production?.canSetUp ?? false);
