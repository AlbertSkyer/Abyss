import 'dart:io';

import '../../models/launch_environment.dart';
import '../../models/model_runtime_io.dart' show grantTeamWorkerModel;
import 'abyss_team_dispatch.dart';
import 'abyss_team_worker_launch.dart';
import 'abyss_team_worker_provider.dart';
import 'agent_task_ledger.dart';

/// Binds a selected model to the lifetime of a single approved worker turn.
/// A grant is never shared with the ACP coordinator or another run.
final class AbyssTeamConfiguredWorker {
  const AbyssTeamConfiguredWorker({
    required this.ledger,
    required this.root,
    required this.executable,
    this.grant = grantTeamWorkerModel,
  });

  final AgentTaskLedger ledger;
  final Directory root;
  final String executable;
  final Future<WorkerProxyGrant?> Function(String provider, String model) grant;

  Future<String> execute(AbyssTeamWork work, Future<void> cancelled) async {
    WorkerProxyGrant? lease;
    var open = true;
    try {
      final worker = AbyssTeamWorkerLaunch.proxied(
        ledger: ledger,
        root: root,
        executable: executable,
        provider: AbyssTeamWorkerProvider(
          authorize: (provider, model) async {
            if (!open) return null;
            final existing = lease;
            if (existing != null) return existing.endpoint;
            final next = await grant(provider, model);
            if (!open) {
              next?.revoke();
              return null;
            }
            lease = next;
            return next?.endpoint;
          },
        ),
      );
      return await worker.execute(work, cancelled);
    } finally {
      open = false;
      lease?.revoke();
    }
  }
}
