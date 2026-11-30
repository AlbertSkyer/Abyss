import 'dart:async';

import 'abyss_acp_release_policy.dart';

/// What the host has verified about the shared Abyss ACP runtime before a
/// product session may be offered.
///
/// The service never derives these values itself: login, install, guard
/// provisioning and the exact upstream build are the host's evidence. The
/// release policy still decides whether that evidence is enough.
final class AbyssAcpProductReadiness {
  const AbyssAcpProductReadiness({
    required this.runtimeVersion,
    required this.policyVersion,
    this.setupVerified = false,
  });

  /// The exact upstream runtime version, compared literally.
  final String runtimeVersion;

  /// The exact Abyss policy revision the host verified against.
  final String policyVersion;

  /// Whether the host proved setup (guard and isolated runtime) is ready.
  final bool setupVerified;
}

/// Supplies the host's current readiness. It may touch storage or ask the
/// runtime, so the service calls it only after the cheap policy checks pass.
typedef AbyssAcpProductReadinessProbe =
    Future<AbyssAcpProductReadiness> Function();

/// Everything the host's launch callback may rely on. It is only built for a
/// decision that names a usable session ([AbyssAcpReleaseDecision.canUseSession]).
final class AbyssAcpProductLaunch {
  const AbyssAcpProductLaunch({
    required this.context,
    required this.readiness,
    required this.decision,
  });

  /// The context the session is being opened in.
  final AbyssAcpReleaseContext context;

  /// The exact readiness the policy evaluated.
  final AbyssAcpProductReadiness readiness;

  /// The policy's answer; [AbyssAcpReleaseDecision.canUseSession] is true.
  final AbyssAcpReleaseDecision decision;
}

/// A launched session and the lifetime that ends it.
typedef AbyssAcpProductLaunched<T> = ({T session, Future<void> exited});

/// Starts the host-owned session for [request]. The request is opaque to the
/// service, so the host binds its conversation, guard, ownership, ledger,
/// approval and worker dependencies here instead of in this module.
///
/// Throw an ordinary error only if no lifetime escaped cleanup. Throw
/// [AbyssAcpProductDrainFailure] when cleanup cannot prove this, so the host
/// permanently refuses new leases instead of starting a second session.
typedef AbyssAcpProductLauncher<Request, T> =
    Future<AbyssAcpProductLaunched<T>> Function(
      Request request,
      AbyssAcpProductLaunch launch,
    );

/// Shuts one session down. It returns true only once the old lifetime is
/// proven drained (the process and every dependency it started have ended).
///
/// Returning false, or throwing, keeps the lease owned by the service and
/// refuses every later acquire: a new session may never overlap an old one
/// whose end cannot be proven.
typedef AbyssAcpProductStopper<T> = Future<bool> Function(T session);

/// The Flutter-independent answer for a status query or a failed acquire.
final class AbyssAcpProductStatus {
  const AbyssAcpProductStatus({
    required this.decision,
    required this.leased,
    required this.closed,
    required this.drainFailed,
  });

  /// What the release policy says for the queried context.
  final AbyssAcpReleaseDecision decision;

  /// Whether a lease is currently held.
  final bool leased;

  /// Whether the service has been closed.
  final bool closed;

  /// Whether a shutdown could not prove an old lifetime drained.
  final bool drainFailed;

  /// Whether setup may be offered while the host is operational.
  bool get canSetUp => !closed && !drainFailed && decision.canSetUp;

  /// Whether a new protected session may acquire the host lease now.
  bool get canUseSession => !leased && canSetUp && decision.canUseSession;
}

/// The single primary session the host currently owns.
///
/// A lease is released by [release], by the service's [close], or
/// automatically when [exited] completes. Only a proven drain sets
/// [isReleased]; see [AbyssAcpProductStopper].
final class AbyssAcpProductLease<T> {
  AbyssAcpProductLease._(this._record);

  final _LeaseRecord<T> _record;

  /// The host session object returned by the launcher.
  T get session => _record.session;

  /// The decision that authorized this lease.
  AbyssAcpReleaseDecision get decision => _record.decision;

  /// Completes when the launched process lives no longer.
  Future<void> get exited => _record.exited;

  /// Whether a shutdown proved this lease's lifetime drained.
  bool get isReleased => _record.released;

  /// Whether a shutdown failed to prove the drain.
  bool get drainFailed => _record.drainFailed;

  /// Ends this lease, running the injected shutdown at most once.
  ///
  /// Repeated calls return the same answer. Returns true only when the drain
  /// was proven; on false the service keeps the lease and refuses reacquire.
  Future<bool> release() => _record.release();
}

/// The session was refused before anything was launched.
final class AbyssAcpProductRefused implements Exception {
  const AbyssAcpProductRefused(this.decision);

  final AbyssAcpReleaseDecision decision;

  @override
  String toString() =>
      'AbyssAcpProductRefused(${decision.phase.name}, ${decision.reason.name})';
}

/// Another lease is held. The service never opens a fallback session.
final class AbyssAcpProductBusy implements Exception {
  const AbyssAcpProductBusy();

  @override
  String toString() => 'AbyssAcpProductBusy';
}

/// The service has been closed and starts no more sessions.
final class AbyssAcpProductClosed implements Exception {
  const AbyssAcpProductClosed();

  @override
  String toString() => 'AbyssAcpProductClosed';
}

/// An earlier session's end could not be proven, so no new one may start.
final class AbyssAcpProductDrainFailure implements Exception {
  const AbyssAcpProductDrainFailure();

  @override
  String toString() => 'AbyssAcpProductDrainFailure';
}

/// The host-owned product ACP service: one primary lease at a time, granted
/// only by the release policy and never by a fallback.
///
/// The production allowlist stays empty ([AbyssAcpReleasePolicy.production]),
/// so in a shipped build every context is refused and the readiness probe is
/// never run. Tests may inject reviewed records through the constructor; there
/// is deliberately no mutable global policy setter.
///
/// Setup, launch and shutdown are callbacks, so this module has no dependency
/// on the candidate, guard, ownership, worker, kernel or UI layers and no
/// Flutter import.
final class AbyssAcpProductService<Request, T> {
  AbyssAcpProductService({
    this.policy = AbyssAcpReleasePolicy.production,
    required AbyssAcpProductReadinessProbe readiness,
    required this.launch,
    required this.shutdown,
  }) : _probe = readiness;

  /// The injected release policy. Production leaves its allowlist empty.
  final AbyssAcpReleasePolicy policy;

  /// The host's launch callback; see [AbyssAcpProductLauncher].
  final AbyssAcpProductLauncher<Request, T> launch;

  /// The host's shutdown callback; see [AbyssAcpProductStopper].
  final AbyssAcpProductStopper<T> shutdown;

  final AbyssAcpProductReadinessProbe _probe;

  _LeaseRecord<T>? _active;
  bool _closed = false;
  bool _drainFailed = false;
  Future<void> _gate = Future<void>.value();

  /// Whether a lease is currently held.
  bool get isLeased => _active != null;

  /// Whether the service has been closed.
  bool get isClosed => _closed;

  /// Whether a shutdown could not prove an old lifetime drained.
  bool get isDrainFailed => _drainFailed;

  /// The policy's current answer for [context], without acquiring.
  ///
  /// When [readiness] is supplied it is used instead of the probe. The probe
  /// is never run when the context is ineligible or the policy has no reviewed
  /// records, so an empty production allowlist cannot touch storage or start
  /// anything.
  Future<AbyssAcpProductStatus> status({
    required AbyssAcpReleaseContext context,
    AbyssAcpProductReadiness? readiness,
  }) async {
    if (_closed) {
      return AbyssAcpProductStatus(
        decision: _notReviewed,
        leased: false,
        closed: true,
        drainFailed: _drainFailed,
      );
    }
    final preflight = await _decide(context, readiness);
    return AbyssAcpProductStatus(
      decision: preflight.decision,
      leased: isLeased,
      closed: _closed,
      drainFailed: _drainFailed,
    );
  }

  /// Takes the single primary lease for [request], or throws.
  ///
  /// Acquires are serialized. A second acquire while one is held throws
  /// [AbyssAcpProductBusy] after the first launch settles; a refused policy
  /// throws [AbyssAcpProductRefused] without calling [launch]; a close throws
  /// [AbyssAcpProductClosed]; and a service whose earlier drain could not be
  /// proven throws [AbyssAcpProductDrainFailure]. None of these fall back to
  /// another session.
  Future<AbyssAcpProductLease<T>> acquire(
    Request request, {
    required AbyssAcpReleaseContext context,
    AbyssAcpProductReadiness? readiness,
  }) => _serialized(() async {
    if (_closed) throw const AbyssAcpProductClosed();
    if (_drainFailed) throw const AbyssAcpProductDrainFailure();
    if (_active != null) throw const AbyssAcpProductBusy();
    final preflight = await _decide(context, readiness);
    if (!preflight.decision.canUseSession) {
      throw AbyssAcpProductRefused(preflight.decision);
    }
    final AbyssAcpProductLaunched<T> launched;
    try {
      launched = await launch(
        request,
        AbyssAcpProductLaunch(
          context: context,
          readiness: preflight.readiness,
          decision: preflight.decision,
        ),
      );
    } on AbyssAcpProductDrainFailure {
      _drainFailed = true;
      rethrow;
    }
    final record = _LeaseRecord<T>(
      launched.session,
      preflight.decision,
      launched.exited,
      shutdown,
      _markDrained,
      _markDrainFailed,
    );
    _active = record;
    unawaited(
      launched.exited
          .then<void>((_) {}, onError: (Object _, StackTrace _) {})
          .whenComplete(() {
            unawaited(record.release());
          }),
    );
    return AbyssAcpProductLease<T>._(record);
  });

  /// Closes the service and ends any live lease.
  ///
  /// Further acquires throw [AbyssAcpProductClosed]. A close queued behind an
  /// in-flight launch waits for it and then drains it, so a late launch cannot
  /// escape the closure.
  Future<void> close() => _serialized(() async {
    if (_closed) {
      if (_drainFailed) throw const AbyssAcpProductDrainFailure();
      return;
    }
    _closed = true;
    final active = _active;
    if (_drainFailed || (active != null && !await active.release())) {
      throw const AbyssAcpProductDrainFailure();
    }
  });

  Future<_Preflight> _decide(
    AbyssAcpReleaseContext context,
    AbyssAcpProductReadiness? supplied,
  ) async {
    final early = _earlyRefusal(context);
    if (early != null) return _Preflight(_emptyReadiness, early);
    AbyssAcpProductReadiness available;
    if (supplied != null) {
      available = supplied;
    } else {
      try {
        available = await _probe();
      } on Object {
        return _Preflight(_emptyReadiness, _notReviewed);
      }
    }
    final decision = policy.evaluate(
      runtimeVersion: available.runtimeVersion,
      policyVersion: available.policyVersion,
      context: context,
      setupVerified: available.setupVerified,
    );
    return _Preflight(available, decision);
  }

  /// Refusals that need no probe: an ineligible context, or a policy whose
  /// allowlist is empty (production). This mirrors the policy's own order.
  AbyssAcpReleaseDecision? _earlyRefusal(AbyssAcpReleaseContext context) {
    final refused = context.refusedReason;
    if (refused != null) {
      return AbyssAcpReleaseDecision(
        phase: AbyssAcpReleasePhase.unsupported,
        reason: refused,
      );
    }
    if (policy.reviewed.isEmpty) return _notReviewed;
    return null;
  }

  void _markDrained(_LeaseRecord<T> record) {
    if (identical(_active, record)) _active = null;
  }

  void _markDrainFailed(_LeaseRecord<T> record) {
    _drainFailed = true;
  }

  /// Runs [action] after every earlier acquire/close has settled, so two
  /// callers can never both pass the lease check.
  Future<R> _serialized<R>(Future<R> Function() action) {
    final previous = _gate;
    final next = Completer<void>();
    _gate = next.future;
    return previous.then((_) => action()).whenComplete(next.complete);
  }

  static const _emptyReadiness = AbyssAcpProductReadiness(
    runtimeVersion: '',
    policyVersion: '',
  );

  static const _notReviewed = AbyssAcpReleaseDecision(
    phase: AbyssAcpReleasePhase.unsupported,
    reason: AbyssAcpReleaseReason.notReviewed,
  );
}

/// One held lease, with at-most-once shutdown and proven-drain bookkeeping.
final class _LeaseRecord<T> {
  _LeaseRecord(
    this.session,
    this.decision,
    this.exited,
    this._shutdown,
    this._drained,
    this._failed,
  );

  final T session;
  final AbyssAcpReleaseDecision decision;
  final Future<void> exited;
  final AbyssAcpProductStopper<T> _shutdown;
  final void Function(_LeaseRecord<T>) _drained;
  final void Function(_LeaseRecord<T>) _failed;

  Future<bool>? _release;
  bool released = false;
  bool drainFailed = false;

  Future<bool> release() => _release ??= _run();

  Future<bool> _run() async {
    bool drained;
    try {
      drained = await _shutdown(session);
    } on Object {
      drained = false;
    }
    if (drained) {
      released = true;
      _drained(this);
    } else {
      drainFailed = true;
      _failed(this);
    }
    return drained;
  }
}

final class _Preflight {
  const _Preflight(this.readiness, this.decision);

  final AbyssAcpProductReadiness readiness;
  final AbyssAcpReleaseDecision decision;
}
