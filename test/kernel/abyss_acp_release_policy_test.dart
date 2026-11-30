import 'package:baocode/kernel/antigravity/abyss_acp_release_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const reviewed = AbyssAcpReviewedCompatibility(
    runtimeVersion: '1.5.20',
    policyVersion: 'abyss-acp-1',
  );
  const context = AbyssAcpReleaseContext();

  AbyssAcpReleaseDecision evaluate({
    AbyssAcpReleasePolicy policy = const AbyssAcpReleasePolicy(
      reviewed: [reviewed],
    ),
    String runtimeVersion = '1.5.20',
    String policyVersion = 'abyss-acp-1',
    AbyssAcpReleaseContext context = const AbyssAcpReleaseContext(),
    bool setupVerified = false,
  }) => policy.evaluate(
    runtimeVersion: runtimeVersion,
    policyVersion: policyVersion,
    context: context,
    setupVerified: setupVerified,
  );

  test('production allowlist is empty and refuses the official build', () {
    expect(AbyssAcpReleasePolicy.production.reviewed, isEmpty);
    final decision = evaluate(policy: AbyssAcpReleasePolicy.production);
    expect(decision.phase, AbyssAcpReleasePhase.unsupported);
    expect(decision.reason, AbyssAcpReleaseReason.notReviewed);
    expect(decision.canSetUp, isFalse);
    expect(decision.canUseSession, isFalse);
  });

  test('a reviewed exact build is setup available, then session ready', () {
    final setup = evaluate();
    expect(setup.phase, AbyssAcpReleasePhase.setupAvailable);
    expect(setup.reason, AbyssAcpReleaseReason.setupRequired);
    expect(setup.canSetUp, isTrue);
    expect(setup.canUseSession, isFalse);

    final ready = evaluate(setupVerified: true);
    expect(ready.phase, AbyssAcpReleasePhase.sessionReady);
    expect(ready.reason, AbyssAcpReleaseReason.ready);
    expect(ready.canSetUp, isTrue);
    expect(ready.canUseSession, isTrue);
  });

  test('the exact runtime version is required', () {
    for (final version in ['1.5.2', '1.5.200', '1.5.20 ', 'v1.5.20', '']) {
      final decision = evaluate(runtimeVersion: version, setupVerified: true);
      expect(
        decision.phase,
        AbyssAcpReleasePhase.unsupported,
        reason: 'runtime "$version" must not match',
      );
      expect(decision.canSetUp, isFalse);
    }
  });

  test('the exact policy revision is required', () {
    for (final policyVersion in [
      'abyss-acp-2',
      'ABYSS-ACP-1',
      'abyss-acp-1 ',
      '',
    ]) {
      final decision = evaluate(
        policyVersion: policyVersion,
        setupVerified: true,
      );
      expect(
        decision.phase,
        AbyssAcpReleasePhase.unsupported,
        reason: 'policy "$policyVersion" must not match',
      );
      expect(decision.canSetUp, isFalse);
    }
  });

  test('an unreviewed exact build stays unsupported even after setup', () {
    final decision = evaluate(
      policy: const AbyssAcpReleasePolicy(
        reviewed: [
          AbyssAcpReviewedCompatibility(
            runtimeVersion: '1.5.20',
            policyVersion: 'other-policy',
          ),
        ],
      ),
      setupVerified: true,
    );
    expect(decision.phase, AbyssAcpReleasePhase.unsupported);
    expect(decision.reason, AbyssAcpReleaseReason.notReviewed);
  });

  test('nonlocal, chat-only, nonpersistent, and approves-all fail closed', () {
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
    for (final (badContext, reason) in cases) {
      final decision = evaluate(context: badContext, setupVerified: true);
      expect(decision.phase, AbyssAcpReleasePhase.unsupported);
      expect(decision.reason, reason);
      expect(decision.canSetUp, isFalse);
      expect(decision.canUseSession, isFalse);
    }
  });

  test('an upstream-blocked review never offers setup or a session', () {
    const blocked = AbyssAcpReviewedCompatibility(
      runtimeVersion: '1.5.20',
      policyVersion: 'abyss-acp-1',
      upstreamBlocked: true,
    );
    for (final setupVerified in [false, true]) {
      final decision = evaluate(
        policy: const AbyssAcpReleasePolicy(reviewed: [blocked]),
        setupVerified: setupVerified,
      );
      expect(decision.phase, AbyssAcpReleasePhase.upstreamBlocked);
      expect(decision.reason, AbyssAcpReleaseReason.upstreamBlocked);
      expect(decision.canSetUp, isFalse);
      expect(decision.canUseSession, isFalse);
    }
  });

  test('only an exact record among several is selected', () {
    const policy = AbyssAcpReleasePolicy(
      reviewed: [
        AbyssAcpReviewedCompatibility(
          runtimeVersion: '1.5.21',
          policyVersion: 'abyss-acp-1',
        ),
        AbyssAcpReviewedCompatibility(
          runtimeVersion: '1.5.20',
          policyVersion: 'abyss-acp-2',
        ),
        reviewed,
      ],
    );
    expect(
      evaluate(policy: policy, runtimeVersion: '1.5.21').phase,
      AbyssAcpReleasePhase.setupAvailable,
    );
    expect(
      evaluate(policy: policy, policyVersion: 'abyss-acp-2').phase,
      AbyssAcpReleasePhase.setupAvailable,
    );
    expect(
      evaluate(policy: policy, setupVerified: true).phase,
      AbyssAcpReleasePhase.sessionReady,
    );
  });

  test('the default context is eligible', () {
    expect(context.refusedReason, isNull);
  });
}
