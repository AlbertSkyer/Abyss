import 'dart:async';

import 'package:baocode/kernel/antigravity/abyss_acp_product.dart';
import 'package:baocode/kernel/antigravity/abyss_acp_release_policy.dart';
import 'package:flutter_test/flutter_test.dart';

const _runtime = '1.5.20';
const _policyVersion = 'abyss-acp-1';
const _reviewed = AbyssAcpReviewedCompatibility(
  runtimeVersion: _runtime,
  policyVersion: _policyVersion,
);
const _reviewedPolicy = AbyssAcpReleasePolicy(reviewed: [_reviewed]);
const _eligible = AbyssAcpReleaseContext();

final class _Session {
  _Session(this.id);
  final String id;
  final Completer<void> exit = Completer<void>();
}

final class _Harness {
  _Harness({
    AbyssAcpReleasePolicy policy = _reviewedPolicy,
    this.setupVerified = true,
    this.drain = true,
    this.drainError,
  }) {
    service = AbyssAcpProductService<String, _Session>(
      policy: policy,
      readiness: () async {
        probes++;
        if (probeError != null) throw probeError!;
        return AbyssAcpProductReadiness(
          runtimeVersion: runtimeVersion,
          policyVersion: policyVersion,
          setupVerified: setupVerified,
        );
      },
      launch: (request, launch) async {
        launches++;
        requests.add(request);
        seen.add(launch);
        if (launchGate != null) await launchGate!.future;
        if (launchError != null) throw launchError!;
        final session = _Session('session-${sessions.length + 1}');
        sessions.add(session);
        return (session: session, exited: session.exit.future);
      },
      shutdown: (session) async {
        shutdowns++;
        drained.add(session);
        if (drainError != null) throw drainError!;
        return drain;
      },
    );
  }

  final bool setupVerified;
  final bool drain;
  final Object? drainError;

  Object? probeError;
  Object? launchError;
  Completer<void>? launchGate;
  String runtimeVersion = _runtime;
  String policyVersion = _policyVersion;

  int probes = 0;
  int launches = 0;
  int shutdowns = 0;
  final requests = <String>[];
  final seen = <AbyssAcpProductLaunch>[];
  final sessions = <_Session>[];
  final drained = <_Session>[];

  late final AbyssAcpProductService<String, _Session> service;
}

void main() {
  test('production default refuses without probing or launching', () async {
    final h = _Harness(policy: AbyssAcpReleasePolicy.production);

    final status = await h.service.status(context: _eligible);
    expect(status.decision.phase, AbyssAcpReleasePhase.unsupported);
    expect(status.decision.reason, AbyssAcpReleaseReason.notReviewed);
    expect(status.canSetUp, isFalse);
    expect(status.canUseSession, isFalse);
    expect(status.leased, isFalse);
    expect(status.closed, isFalse);

    await expectLater(
      h.service.acquire('conversation', context: _eligible),
      throwsA(isA<AbyssAcpProductRefused>()),
    );
    expect(h.probes, 0, reason: 'the empty allowlist must not run readiness');
    expect(h.launches, 0);
    expect(h.service.isLeased, isFalse);
  });

  test('an ineligible context refuses before readiness is probed', () async {
    final cases = <(AbyssAcpReleaseContext, AbyssAcpReleaseReason)>[
      (
        const AbyssAcpReleaseContext(local: false),
        AbyssAcpReleaseReason.nonLocal,
      ),
      (
        const AbyssAcpReleaseContext(chatOnly: true),
        AbyssAcpReleaseReason.chatOnly,
      ),
      (
        const AbyssAcpReleaseContext(persistent: false),
        AbyssAcpReleaseReason.nonPersistent,
      ),
      (
        const AbyssAcpReleaseContext(approvesAll: true),
        AbyssAcpReleaseReason.approvesAll,
      ),
    ];
    for (final (context, reason) in cases) {
      final h = _Harness();
      final status = await h.service.status(context: context);
      expect(status.decision.phase, AbyssAcpReleasePhase.unsupported);
      expect(status.decision.reason, reason);
      expect(h.probes, 0, reason: '$context must be refused cheaply');
      await expectLater(
        h.service.acquire('conversation', context: context),
        throwsA(
          isA<AbyssAcpProductRefused>().having(
            (e) => e.decision.reason,
            'reason',
            reason,
          ),
        ),
      );
      expect(h.probes, 0);
      expect(h.launches, 0);
    }
  });

  test('a failing readiness probe fails closed', () async {
    final h = _Harness()..probeError = StateError('probe failed');

    final status = await h.service.status(context: _eligible);
    expect(status.decision.phase, AbyssAcpReleasePhase.unsupported);
    expect(status.decision.reason, AbyssAcpReleaseReason.notReviewed);
    await expectLater(
      h.service.acquire('conversation', context: _eligible),
      throwsA(isA<AbyssAcpProductRefused>()),
    );
    expect(h.probes, 2);
    expect(h.launches, 0);
    expect(h.shutdowns, 0);
  });

  test('a reviewed build without verified setup offers setup only', () async {
    final h = _Harness(setupVerified: false);

    final status = await h.service.status(context: _eligible);
    expect(status.decision.phase, AbyssAcpReleasePhase.setupAvailable);
    expect(status.canSetUp, isTrue);
    expect(status.canUseSession, isFalse);

    await expectLater(
      h.service.acquire('conversation', context: _eligible),
      throwsA(
        isA<AbyssAcpProductRefused>().having(
          (e) => e.decision.canUseSession,
          'canUseSession',
          isFalse,
        ),
      ),
    );
    expect(h.launches, 0);
  });

  test('the exact runtime and policy revisions are required', () async {
    for (final (runtime, policy) in [
      ('1.5.21', _policyVersion),
      (_runtime, 'abyss-acp-2'),
      ('', ''),
    ]) {
      final h = _Harness()
        ..runtimeVersion = runtime
        ..policyVersion = policy;
      final status = await h.service.status(context: _eligible);
      expect(
        status.decision.phase,
        AbyssAcpReleasePhase.unsupported,
        reason: '$runtime/$policy must not match',
      );
      expect(status.decision.reason, AbyssAcpReleaseReason.notReviewed);
      await expectLater(
        h.service.acquire('conversation', context: _eligible),
        throwsA(isA<AbyssAcpProductRefused>()),
      );
      expect(h.launches, 0);
    }
  });

  test('acquire binds the opaque request and the policy decision', () async {
    final h = _Harness();
    final lease = await h.service.acquire(
      'conversation-42',
      context: _eligible,
    );

    expect(h.requests, ['conversation-42']);
    final seen = h.seen.single;
    expect(identical(seen.context, _eligible), isTrue);
    expect(seen.decision.phase, AbyssAcpReleasePhase.sessionReady);
    expect(seen.decision.canUseSession, isTrue);
    expect(seen.readiness.runtimeVersion, _runtime);
    expect(seen.readiness.setupVerified, isTrue);
    expect(lease.session.id, 'session-1');
    expect(lease.decision.canUseSession, isTrue);
    expect(h.service.isLeased, isTrue);

    final status = await h.service.status(context: _eligible);
    expect(status.leased, isTrue);

    await lease.release();
    expect(h.shutdowns, 1);
  });

  test('a second acquire is busy and never opens a fallback session', () async {
    final h = _Harness();
    final lease = await h.service.acquire('first', context: _eligible);
    await expectLater(
      h.service.acquire('second', context: _eligible),
      throwsA(isA<AbyssAcpProductBusy>()),
    );
    expect(h.launches, 1);
    expect(h.requests, ['first']);
    expect(lease.session.id, 'session-1');
    expect(h.sessions, hasLength(1));
    await lease.release();
  });

  test('concurrent acquires are serialized to one lease', () async {
    final h = _Harness();
    final first = h.service.acquire('first', context: _eligible);
    final second = h.service.acquire('second', context: _eligible);
    final secondCheck = expectLater(
      second,
      throwsA(isA<AbyssAcpProductBusy>()),
    );
    final lease = await first;
    await secondCheck;

    expect(h.launches, 1);
    expect(h.sessions, hasLength(1));
    expect(lease.session.id, 'session-1');
    await lease.release();
  });

  test('process exit auto-releases and allows one reacquire', () async {
    final h = _Harness();
    final lease = await h.service.acquire('first', context: _eligible);
    h.sessions.single.exit.complete();
    await pumpEventQueue();

    expect(lease.isReleased, isTrue);
    expect(h.shutdowns, 1);
    expect(h.service.isLeased, isFalse);

    final again = await h.service.acquire('second', context: _eligible);
    expect(again.session.id, 'session-2');
    expect(h.launches, 2);
    await again.release();
  });

  test('an errored exit still drains exactly once', () async {
    final h = _Harness();
    final lease = await h.service.acquire('first', context: _eligible);
    h.sessions.single.exit.completeError(StateError('crashed'));
    await pumpEventQueue();

    expect(lease.isReleased, isTrue);
    expect(h.shutdowns, 1);
    expect(h.service.isLeased, isFalse);
  });

  test('release is idempotent and runs shutdown once', () async {
    final h = _Harness();
    final lease = await h.service.acquire('first', context: _eligible);

    final results = await Future.wait([lease.release(), lease.release()]);
    expect(results, [isTrue, isTrue]);
    expect(await lease.release(), isTrue);
    expect(h.shutdowns, 1);
    expect(lease.isReleased, isTrue);
  });

  test('an unproven drain keeps the lease and refuses reacquire', () async {
    final h = _Harness(drain: false);
    final lease = await h.service.acquire('first', context: _eligible);

    expect(await lease.release(), isFalse);
    expect(lease.isReleased, isFalse);
    expect(lease.drainFailed, isTrue);
    expect(h.service.isLeased, isTrue);
    expect(h.service.isDrainFailed, isTrue);

    final status = await h.service.status(context: _eligible);
    expect(status.leased, isTrue);
    expect(status.drainFailed, isTrue);

    await expectLater(
      h.service.acquire('second', context: _eligible),
      throwsA(isA<AbyssAcpProductDrainFailure>()),
    );
    expect(h.launches, 1);
    expect(h.shutdowns, 1);
  });

  test('a throwing shutdown keeps the lease and refuses reacquire', () async {
    final h = _Harness(drainError: StateError('shutdown failed'));
    final lease = await h.service.acquire('first', context: _eligible);

    expect(await lease.release(), isFalse);
    expect(lease.isReleased, isFalse);
    expect(lease.drainFailed, isTrue);
    expect(h.service.isLeased, isTrue);
    await expectLater(
      h.service.acquire('second', context: _eligible),
      throwsA(isA<AbyssAcpProductDrainFailure>()),
    );
    expect(h.launches, 1);
  });

  test('close drains the live lease and refuses later acquires', () async {
    final h = _Harness();
    final lease = await h.service.acquire('first', context: _eligible);

    await h.service.close();
    expect(h.shutdowns, 1);
    expect(lease.isReleased, isTrue);
    expect(h.service.isClosed, isTrue);
    expect(h.service.isLeased, isFalse);

    final status = await h.service.status(context: _eligible);
    expect(status.closed, isTrue);
    expect(status.leased, isFalse);

    await expectLater(
      h.service.acquire('second', context: _eligible),
      throwsA(isA<AbyssAcpProductClosed>()),
    );
    expect(h.launches, 1);
  });

  test('close queued behind an in-flight launch drains that launch', () async {
    final h = _Harness();
    final gate = h.launchGate = Completer<void>();
    final acquiring = h.service.acquire('first', context: _eligible);
    final closing = h.service.close();
    gate.complete();

    final lease = await acquiring;
    await closing;
    expect(lease.isReleased, isTrue);
    expect(h.shutdowns, 1);
    expect(h.service.isClosed, isTrue);
    await expectLater(
      h.service.acquire('second', context: _eligible),
      throwsA(isA<AbyssAcpProductClosed>()),
    );
  });

  test('a failed launch leaves no lease and does not poison', () async {
    final h = _Harness()..launchError = StateError('launch failed');
    await expectLater(
      h.service.acquire('first', context: _eligible),
      throwsA(isA<StateError>()),
    );
    expect(h.service.isLeased, isFalse);
    expect(h.service.isDrainFailed, isFalse);
    expect(h.shutdowns, 0);

    h.launchError = null;
    final lease = await h.service.acquire('first', context: _eligible);
    expect(lease.session.id, 'session-1');
    expect(h.launches, 2);
    await lease.release();
  });

  test('uncertain startup cleanup poisons subsequent acquisitions', () async {
    final h = _Harness()..launchError = const AbyssAcpProductDrainFailure();
    for (var attempt = 0; attempt < 2; attempt++) {
      await expectLater(
        h.service.acquire('session', context: _eligible),
        throwsA(isA<AbyssAcpProductDrainFailure>()),
      );
    }
    expect(h.launches, 1);
    final status = await h.service.status(context: _eligible);
    expect(status.canUseSession, isFalse);
    expect(status.drainFailed, isTrue);
    await expectLater(
      h.service.close(),
      throwsA(isA<AbyssAcpProductDrainFailure>()),
    );
  });

  test('supplied readiness is used without running the probe', () async {
    final h = _Harness();
    const readiness = AbyssAcpProductReadiness(
      runtimeVersion: _runtime,
      policyVersion: _policyVersion,
      setupVerified: true,
    );

    final status = await h.service.status(
      context: _eligible,
      readiness: readiness,
    );
    expect(status.canUseSession, isTrue);
    expect(h.probes, 0);

    final lease = await h.service.acquire(
      'first',
      context: _eligible,
      readiness: readiness,
    );
    expect(h.probes, 0);
    expect(h.launches, 1);
    await lease.release();
  });

  test('a refusal does not poison later acquisition', () async {
    final h = _Harness(setupVerified: false);
    await expectLater(
      h.service.acquire('first', context: _eligible),
      throwsA(isA<AbyssAcpProductRefused>()),
    );
    expect(h.launches, 0);

    const ready = AbyssAcpProductReadiness(
      runtimeVersion: _runtime,
      policyVersion: _policyVersion,
      setupVerified: true,
    );
    final lease = await h.service.acquire(
      'first',
      context: _eligible,
      readiness: ready,
    );
    expect(h.launches, 1);
    await lease.release();
  });
}
