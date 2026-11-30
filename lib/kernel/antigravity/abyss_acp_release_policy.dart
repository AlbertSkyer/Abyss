/// The explicit release phases of the shared Abyss ACP runtime.
enum AbyssAcpReleasePhase {
  /// No reviewed release policy covers this build and policy revision.
  unsupported,

  /// The exact upstream build is reviewed, but upstream blocks its use.
  upstreamBlocked,

  /// The reviewed build and policy may be set up in this context.
  setupAvailable,

  /// Setup is verified and a protected session may be used.
  sessionReady,
}

/// Why the release policy returned its phase.
enum AbyssAcpReleaseReason {
  /// The exact runtime version and policy revision are not reviewed.
  notReviewed,

  /// The ACP session would not run on the local machine.
  nonLocal,

  /// Chat-only conversations cannot use the protected ACP session.
  chatOnly,

  /// A nonpersistent conversation cannot own a protected session.
  nonPersistent,

  /// A conversation that approves every request cannot use the guard.
  approvesAll,

  /// The reviewed upstream build is blocked.
  upstreamBlocked,

  /// The reviewed build may be set up; session setup is not verified yet.
  setupRequired,

  /// The reviewed build is set up and the session is ready.
  ready,
}

/// A reviewed compatibility record for one exact upstream runtime build and
/// one exact Abyss policy revision.
///
/// Production ships no records. Tests may inject synthetic metadata; there is
/// deliberately no runtime or environment override.
final class AbyssAcpReviewedCompatibility {
  const AbyssAcpReviewedCompatibility({
    required this.runtimeVersion,
    required this.policyVersion,
    this.upstreamBlocked = false,
  });

  /// The exact upstream runtime version, compared literally.
  final String runtimeVersion;

  /// The exact policy revision, compared literally.
  final String policyVersion;

  /// Whether upstream blocks use of this reviewed build.
  final bool upstreamBlocked;
}

/// The context in which the protected ACP session would run.
final class AbyssAcpReleaseContext {
  const AbyssAcpReleaseContext({
    this.local = true,
    this.persistent = true,
    this.chatOnly = false,
    this.approvesAll = false,
  });

  /// Whether the session runs locally, not through a remote host.
  final bool local;

  /// Whether the conversation is persistent.
  final bool persistent;

  /// Whether the conversation is chat-only.
  final bool chatOnly;

  /// Whether the conversation approves every request without asking.
  final bool approvesAll;

  /// The first reason this context is refused, or null when it is eligible.
  AbyssAcpReleaseReason? get refusedReason {
    if (!local) return AbyssAcpReleaseReason.nonLocal;
    if (chatOnly) return AbyssAcpReleaseReason.chatOnly;
    if (!persistent) return AbyssAcpReleaseReason.nonPersistent;
    if (approvesAll) return AbyssAcpReleaseReason.approvesAll;
    return null;
  }
}

/// The release policy's answer: an explicit phase and its reason.
final class AbyssAcpReleaseDecision {
  const AbyssAcpReleaseDecision({required this.phase, required this.reason});

  final AbyssAcpReleasePhase phase;
  final AbyssAcpReleaseReason reason;

  /// Whether setup may be offered. Only reviewed, unblocked, eligible
  /// contexts qualify.
  bool get canSetUp =>
      phase == AbyssAcpReleasePhase.setupAvailable ||
      phase == AbyssAcpReleasePhase.sessionReady;

  /// Whether a protected session may be used.
  bool get canUseSession => phase == AbyssAcpReleasePhase.sessionReady;
}

/// The shared Abyss ACP release policy.
///
/// The default (production) allowlist is empty: no upstream build, including
/// the official 1.5.20, has an execution policy here. Every lookup compares the
/// exact runtime version and policy revision literally, and any context that
/// is nonlocal, chat-only, nonpersistent, or approves all requests fails
/// closed before setup is offered.
final class AbyssAcpReleasePolicy {
  const AbyssAcpReleasePolicy({this.reviewed = const []});

  /// The production policy. Its allowlist is deliberately empty.
  static const production = AbyssAcpReleasePolicy();

  /// Reviewed compatibility records. Production must leave this empty; tests
  /// may pass synthetic records explicitly.
  final List<AbyssAcpReviewedCompatibility> reviewed;

  /// Evaluates one exact runtime build and policy revision in [context].
  ///
  /// [setupVerified] is the caller's evidence that the guard and its isolated
  /// runtime were prepared. It is only consulted after every fail-closed
  /// check, so an unreviewed or ineligible release never becomes ready.
  AbyssAcpReleaseDecision evaluate({
    required String runtimeVersion,
    required String policyVersion,
    required AbyssAcpReleaseContext context,
    bool setupVerified = false,
  }) {
    final refused = context.refusedReason;
    if (refused != null) {
      return AbyssAcpReleaseDecision(
        phase: AbyssAcpReleasePhase.unsupported,
        reason: refused,
      );
    }
    if (runtimeVersion.isEmpty || policyVersion.isEmpty) {
      return const AbyssAcpReleaseDecision(
        phase: AbyssAcpReleasePhase.unsupported,
        reason: AbyssAcpReleaseReason.notReviewed,
      );
    }
    AbyssAcpReviewedCompatibility? match;
    for (final entry in reviewed) {
      if (entry.runtimeVersion == runtimeVersion &&
          entry.policyVersion == policyVersion) {
        match = entry;
        break;
      }
    }
    if (match == null) {
      return const AbyssAcpReleaseDecision(
        phase: AbyssAcpReleasePhase.unsupported,
        reason: AbyssAcpReleaseReason.notReviewed,
      );
    }
    if (match.upstreamBlocked) {
      return const AbyssAcpReleaseDecision(
        phase: AbyssAcpReleasePhase.upstreamBlocked,
        reason: AbyssAcpReleaseReason.upstreamBlocked,
      );
    }
    if (!setupVerified) {
      return const AbyssAcpReleaseDecision(
        phase: AbyssAcpReleasePhase.setupAvailable,
        reason: AbyssAcpReleaseReason.setupRequired,
      );
    }
    return const AbyssAcpReleaseDecision(
      phase: AbyssAcpReleasePhase.sessionReady,
      reason: AbyssAcpReleaseReason.ready,
    );
  }
}
