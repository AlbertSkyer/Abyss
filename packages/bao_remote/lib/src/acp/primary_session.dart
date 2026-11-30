import 'package:path/path.dart' as p;

/// The ACP error code reported when a protected primary session is refused.
///
/// Distinct from [AcpError.closedCode] so the kernel shows it as a plain
/// failure instead of a dropped process.
const agyPrimarySessionRejectedCode = -32001;

/// Why a protected ACP primary session was refused.
enum AgyPrimarySessionRejectionKind {
  /// The conversation carries no provenance recorded by this host.
  unowned,

  /// A provenance line exists but cannot be read as one.
  malformed,

  /// The id belongs to a native child conversation, not a primary session.
  child,

  /// The id was issued to another conversation and cannot be re-used.
  ownedElsewhere,

  /// The provenance was recorded for another host, project, runtime, policy,
  /// or conversation.
  crossBound,

  /// The conversation has moved off the branch the session was registered on.
  branch,

  /// The provenance could not be written durably before the first prompt.
  unrecorded,

  /// The host-managed workspace for the ACP process is unusable.
  workspace,
}

/// A [AgyPrimarySessionPolicy] violation, thrown before any `session/resume`
/// (or `session/new`) is forwarded to the runtime.
class AgyPrimarySessionRejection implements Exception {
  const AgyPrimarySessionRejection(this.kind, this.message);

  final AgyPrimarySessionRejectionKind kind;
  final String message;

  int get code => agyPrimarySessionRejectedCode;

  @override
  String toString() =>
      'AgyPrimarySession rejected (${kind.name}): $message';
}

/// Host-side ownership policy for an Abyss-controlled ACP primary session.
///
/// Injected opt-in: a transport without one keeps BaoCode's existing behaviour
/// unchanged. When present it binds every primary session to an exact host,
/// project (the conversation's own identity, `AgyLaunchOptions.cwd`), verified
/// runtime version, and policy revision, and keeps the ACP process and its
/// `session/new` / `session/resume` working directory in a separate
/// host-managed [workspaceDir].
class AgyPrimarySessionPolicy {
  const AgyPrimarySessionPolicy({
    required this.host,
    required this.project,
    required this.runtime,
    required this.policyVersion,
    required this.workspaceDir,
    this.requireBranch = true,
    this.dynamicMcpServers = false,
  });

  factory AgyPrimarySessionPolicy.fromJson(Map<String, Object?> json) {
    String need(String key) {
      final value = json[key];
      if (value is! String || value.trim().isEmpty) {
        throw FormatException('primarySessionPolicy.$key is missing');
      }
      return value;
    }

    final requireBranch = json['requireBranch'];
    final dynamicMcpServers = json['dynamicMcpServers'];
    return AgyPrimarySessionPolicy(
      host: need('host'),
      project: need('project'),
      runtime: need('runtime'),
      policyVersion: need('policyVersion'),
      workspaceDir: need('workspaceDir'),
      requireBranch: requireBranch is bool ? requireBranch : true,
      dynamicMcpServers: dynamicMcpServers is bool && dynamicMcpServers,
    );
  }

  /// Who runs the session (an Abyss installation identity).
  final String host;

  /// The conversation's project identity, equal to `AgyLaunchOptions.cwd`.
  final String project;

  /// The exact Antigravity runtime version the policy was verified against.
  final String runtime;

  /// The policy revision the session was registered under.
  final String policyVersion;

  /// The isolated working directory given to the ACP process and to
  /// `session/new` / `session/resume`; never the user's project folder.
  final String workspaceDir;

  /// Whether the conversation must still be on the branch the session was
  /// registered on. On by default.
  final bool requireBranch;

  /// Whether the app's MCP servers may be injected dynamically into
  /// `session/new` / `session/resume`.
  ///
  /// Off by default for a protected session: the caller predeclares its
  /// endpoint (for example in the plugin's `mcp_config.json`), so a turn can
  /// never attach an endpoint the session was not issued with. Set only when a
  /// guarded session intentionally wants core's dynamic injection.
  final bool dynamicMcpServers;

  Map<String, Object?> toJson() => {
    'host': host,
    'project': project,
    'runtime': runtime,
    'policyVersion': policyVersion,
    'workspaceDir': workspaceDir,
    'requireBranch': requireBranch,
    'dynamicMcpServers': dynamicMcpServers,
  };
}

/// Whether [a] and [b] name the same project folder.
bool samePrimaryProject(String a, String b) {
  try {
    return p.equals(p.normalize(p.absolute(a)), p.normalize(p.absolute(b)));
  } on Object {
    return false;
  }
}

/// The exact binding a protected session must prove: which ACP session id this
/// conversation owns, under which host, project, runtime and policy.
///
/// Held by [AgyPrimarySessionOwnership] outside the conversation file, so the
/// conversation's own sync marker and provenance note alone can never
/// authorize a resume.
class AgyPrimarySessionClaim {
  const AgyPrimarySessionClaim({
    required this.localSessionId,
    required this.agySessionId,
    required this.host,
    required this.project,
    required this.runtime,
    required this.policyVersion,
    this.branch,
  });

  factory AgyPrimarySessionClaim.of(
    AgyPrimarySessionPolicy policy, {
    required String localSessionId,
    required String agySessionId,
    String? branch,
  }) => AgyPrimarySessionClaim(
    localSessionId: localSessionId,
    agySessionId: agySessionId,
    host: policy.host,
    project: policy.project,
    runtime: policy.runtime,
    policyVersion: policy.policyVersion,
    branch: branch,
  );

  /// The conversation (Claude Code session id) that owns the binding.
  final String localSessionId;

  /// The ACP primary session id the runtime issued through `session/new`.
  final String agySessionId;

  final String host;
  final String project;
  final String runtime;
  final String policyVersion;

  /// The conversation's chain leaf when the binding was recorded.
  final String? branch;

  /// Whether [other] binds this conversation to the same session under the
  /// same host, project, runtime and policy. The branch is checked by the
  /// caller against the conversation, not by the store.
  bool sameBinding(AgyPrimarySessionClaim other) =>
      localSessionId == other.localSessionId &&
      agySessionId == other.agySessionId &&
      host == other.host &&
      samePrimaryProject(project, other.project) &&
      runtime == other.runtime &&
      policyVersion == other.policyVersion;

  Map<String, Object?> toJson() => {
    'localSessionId': localSessionId,
    'agySessionId': agySessionId,
    'host': host,
    'project': project,
    'runtime': runtime,
    'policyVersion': policyVersion,
    if (branch != null) 'branch': branch,
  };

  factory AgyPrimarySessionClaim.fromJson(Map<String, Object?> json) {
    String need(String key) {
      final value = json[key];
      if (value is! String || value.isEmpty) {
        throw FormatException('primarySessionClaim.$key is missing');
      }
      return value;
    }

    final branch = json['branch'];
    return AgyPrimarySessionClaim(
      localSessionId: need('localSessionId'),
      agySessionId: need('agySessionId'),
      host: need('host'),
      project: need('project'),
      runtime: need('runtime'),
      policyVersion: need('policyVersion'),
      branch: branch is String && branch.isNotEmpty ? branch : null,
    );
  }
}

/// The host's own, authoritative record of which ACP primary sessions each
/// conversation owns.
///
/// A protected session is only started or resumed when this store both records
/// and confirms the exact [AgyPrimarySessionClaim]. The conversation's JSONL
/// note is a hint, never the authority: a forged sync marker and provenance
/// line cannot make [owns] true, and a session id the runtime returns that is
/// already claimed by another conversation is refused by [claim].
///
/// Implementations must persist durably and be safe across restarts (the
/// desktop binds this to its own storage). Methods may throw; the transport
/// treats an error or a false result as a refusal.
abstract interface class AgyPrimarySessionOwnership {
  /// Records [claim] for this conversation. Returns false (or throws) when the
  /// session id is already owned by another conversation, so a re-used id can
  /// never silently take over.
  Future<bool> claim(AgyPrimarySessionClaim claim);

  /// Whether [claim] is exactly what this host recorded, independent of the
  /// conversation's own note.
  Future<bool> owns(AgyPrimarySessionClaim claim);
}

/// The durable record, kept beside the conversation, that a primary ACP
/// session was issued by the runtime through `session/new`.
///
/// It is written only from the `sessionId` the runtime returned, never from a
/// sync marker, session listing, tool message, or subagent transcript.
class AgyPrimarySessionProvenance {
  const AgyPrimarySessionProvenance({
    required this.agySessionId,
    required this.host,
    required this.project,
    required this.runtime,
    required this.policyVersion,
    this.branch,
  });

  /// The line's `type` in the conversation file.
  static const type = 'abyss-acp-primary-session';

  /// A child conversation id starts with a conversation UUID and a separator;
  /// it is never a primary session id.
  static final _childConversation = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[:/_]',
  );

  /// A transcript line naming a child conversation.
  static final _conversationMarker = RegExp(
    r'conversation_?id["\s:=]+[0-9a-fA-F-]{36}',
    caseSensitive: false,
  );

  /// Whether [id] is structurally a native child conversation id.
  static bool isChildSessionId(String id) =>
      _childConversation.hasMatch(id) || _conversationMarker.hasMatch(id);

  /// The session id the runtime issued, from its `session/new` response.
  final String agySessionId;
  final String host;
  final String project;
  final String runtime;
  final String policyVersion;

  /// The conversation's chain leaf when the session was registered; null when
  /// the conversation was still empty.
  final String? branch;

  /// The latest provenance line in [extras] for [localSessionId].
  ///
  /// Returns null when none exists. Throws a [malformed] or [crossBound]
  /// rejection when a line exists but is broken or belongs to another
  /// conversation.
  static AgyPrimarySessionProvenance? latest(
    Iterable<Map<String, Object?>> extras, {
    required String localSessionId,
  }) {
    for (final entry in extras.toList().reversed) {
      if (entry['type'] != type) continue;
      final owner = entry['sessionId'];
      if (owner is! String || owner != localSessionId) {
        throw const AgyPrimarySessionRejection(
          AgyPrimarySessionRejectionKind.crossBound,
          'The Antigravity session was recorded for another conversation.',
        );
      }
      String need(String key) {
        final value = entry[key];
        if (value is! String || value.trim().isEmpty) {
          throw AgyPrimarySessionRejection(
            AgyPrimarySessionRejectionKind.malformed,
            'The Antigravity session record is missing "$key".',
          );
        }
        return value;
      }

      final branch = entry['branch'];
      return AgyPrimarySessionProvenance(
        agySessionId: need('agySessionId'),
        host: need('host'),
        project: need('project'),
        runtime: need('runtime'),
        policyVersion: need('policyVersion'),
        branch: branch is String && branch.isNotEmpty ? branch : null,
      );
    }
    return null;
  }

  /// Null when this record is exactly bound to [policy]; otherwise the reason
  /// it may not be resumed.
  AgyPrimarySessionRejection? bindingRejection(
    AgyPrimarySessionPolicy policy,
  ) {
    if (isChildSessionId(agySessionId)) {
      return const AgyPrimarySessionRejection(
        AgyPrimarySessionRejectionKind.child,
        'A native child conversation cannot be resumed as the primary session.',
      );
    }
    if (host != policy.host) {
      return const AgyPrimarySessionRejection(
        AgyPrimarySessionRejectionKind.crossBound,
        'The Antigravity session was registered by a different host.',
      );
    }
    if (!samePrimaryProject(project, policy.project)) {
      return const AgyPrimarySessionRejection(
        AgyPrimarySessionRejectionKind.crossBound,
        'The Antigravity session belongs to a different project.',
      );
    }
    if (runtime != policy.runtime) {
      return const AgyPrimarySessionRejection(
        AgyPrimarySessionRejectionKind.crossBound,
        'The Antigravity session was registered under a different runtime version.',
      );
    }
    if (policyVersion != policy.policyVersion) {
      return const AgyPrimarySessionRejection(
        AgyPrimarySessionRejectionKind.crossBound,
        'The Antigravity session was registered under a different policy.',
      );
    }
    return null;
  }
}
