import 'dart:async';

import 'claude_code_transport.dart';
import 'control_channel.dart';

/// A request for one text-only task by an Abyss team member.
///
/// The host allocates [sessionId] and persists it in its ledger before the
/// worker starts (or reuses the member's existing one), chooses
/// [workspace], and binds [model]. Nothing here is derived from model
/// output.
final class AbyssTeamWorkerRequest {
  const AbyssTeamWorkerRequest({
    required this.teamId,
    required this.memberId,
    required this.workspace,
    required this.model,
    required this.sessionId,
    this.resume = true,
    this.cancelled,
  });

  final String teamId;
  final String memberId;

  /// The folder the worker runs in, chosen by the host. The resolved launch
  /// must use the same folder, so it cannot silently move the worker.
  final String workspace;

  /// The exact, already-resolved CLI model id the host bound the member to.
  /// Aliases such as `default`, `opus` or `sonnet` are refused.
  final String model;

  /// The host-allocated UUID, persisted before launch, or the member's
  /// existing UUID from the ledger. See [AbyssTeamWorkerSession] for how it
  /// relates to the CLI's own session id.
  final String sessionId;
  final bool resume;

  /// Completing it cancels the run and closes the process.
  final Future<void>? cancelled;
}

/// The host-owned CLI session and settings a worker may run with.
///
/// [launch] must use [cliSessionId], by explicit creation or exact resume
/// according to the host's decision. The resolver must check ownership and
/// ensure fresh IDs have never been used in the isolated CLI store.
final class AbyssTeamWorkerSession {
  const AbyssTeamWorkerSession({
    required this.launch,
    required this.cliSessionId,
  });

  /// Settings from the host's session setting resolver. A worker validates
  /// them before any input (see [AbyssTeamWorker.run]).
  final ClaudeLaunch launch;

  /// The CLI session the host owns and has recorded for this member.
  final String cliSessionId;
}

/// Resolves the host-owned session and settings for a worker request.
///
/// The resolver is the ownership authority: it must return only a session
/// its host owns and has recorded. It must not mint a new CLI session.
abstract interface class AbyssTeamWorkerSessionResolver {
  Future<AbyssTeamWorkerSession> resolve(AbyssTeamWorkerRequest request);
}

/// A result accepted only after the CLI confirmed the owned session and
/// model, and the result message itself was checked.
final class AbyssTeamWorkerResult {
  const AbyssTeamWorkerResult({
    required this.hostSessionId,
    required this.sessionId,
    required this.model,
    required this.text,
  });

  /// The host's UUID from [AbyssTeamWorkerRequest.sessionId].
  final String hostSessionId;

  /// The CLI session id it confirmed in `system/init` and in `result`.
  final String sessionId;

  final String model;

  /// The CLI's `result.result` text, checked to be present and not an
  /// error. This scaffold does not parse or execute it.
  final String text;
}

/// Optional lifecycle callbacks, for wiring before the host polls results.
///
/// They are informational: nothing they do changes a fail-closed decision,
/// and the worker does not wait on them.
abstract interface class AbyssTeamWorkerListener {
  /// The CLI confirmed the owned session and model, before any result.
  void sessionConfirmed({
    required String hostSessionId,
    required String cliSessionId,
    required String model,
  });

  /// A verified result was accepted; [AbyssTeamWorker.run] returns it too.
  void resultAccepted(AbyssTeamWorkerResult result);
}

/// Bounds on every wait. No phase waits for ever, and [shutdown] bounds
/// closing a process that will not go.
final class AbyssTeamWorkerTimeouts {
  const AbyssTeamWorkerTimeouts({
    this.resolve = const Duration(seconds: 15),
    this.start = const Duration(seconds: 30),
    this.initialize = const Duration(seconds: 30),
    this.sessionInit = const Duration(seconds: 30),
    this.result = const Duration(minutes: 5),
    this.shutdown = const Duration(seconds: 5),
  });

  final Duration resolve;
  final Duration start;
  final Duration initialize;

  /// How long the post-input `system/init` may take.
  final Duration sessionInit;

  /// How long the model's one `result` may take.
  final Duration result;
  final Duration shutdown;
}

/// A worker failed, or refused to run, before a verified result existed.
class AbyssTeamWorkerException implements Exception {
  const AbyssTeamWorkerException(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message ($detail)';
}

/// The resolved settings are not safe enough for a text-only worker.
final class AbyssTeamWorkerUnsafeLaunch extends AbyssTeamWorkerException {
  const AbyssTeamWorkerUnsafeLaunch(super.message, {super.detail});
}

/// The CLI did not confirm the owned session, model, hooks or result.
final class AbyssTeamWorkerRefused extends AbyssTeamWorkerException {
  const AbyssTeamWorkerRefused(super.message, {super.detail});
}

final class AbyssTeamWorkerCancelled extends AbyssTeamWorkerException {
  const AbyssTeamWorkerCancelled() : super('Abyss team worker cancelled.');
}

final class AbyssTeamWorkerTimeout extends AbyssTeamWorkerException {
  AbyssTeamWorkerTimeout(this.phase, this.limit)
    : super('Abyss team worker timed out waiting for $phase.');

  final String phase;
  final Duration limit;
}

/// Starts one host-owned, text-only Claude Code CLI worker.
///
/// Ordering note, checked against `tool/verify_cli_agent_hook.dart` and
/// `docs/abyss-product-acceptance.md`: in
/// `claude -p --input-format stream-json --output-format stream-json` the
/// CLI sends `system/init` only after the first `user` message, not in the
/// `initialize` control response. The worker therefore cannot observe the
/// CLI's session id and model before its first model input.
///
/// The host fixes the identity with an explicit CLI session ID before any
/// input. The post-input `system/init` is a mandatory postcondition: its
/// session id and model must match, or the worker discards the answer.
///
/// The host-allocated UUID ([AbyssTeamWorkerRequest.sessionId]) is the
/// ledger key. It may differ from the CLI session id only if the resolver
/// deliberately maps them; the worker verifies the CLI session it resumed,
/// never a value taken from model output. A fresh UUID that has never been
/// an owned CLI session cannot be verified before input.
///
/// Safety rules, all fail-closed:
/// - the hooks are applied before the first input (`hooks_applied: true`);
/// - no built-in tools, MCP servers, extra models or subagent models;
/// - default (asking) permissions, no pre-approved rules, no automatic
///   approvals;
/// - the worker's own system prompt, and no folder instructions;
/// - a CLI tool request is denied and an unsupported control request is
///   refused;
/// - one input, one accepted result, no retry and no fallback;
/// - every wait is bounded, and cancellation closes the process.
///
/// This is a text-only fixture-safe scaffold, not a claim of general
/// execution. It makes no model call by itself: the injected
/// [ClaudeTransportFactory] decides what the transport is.
final class AbyssTeamWorker {
  AbyssTeamWorker({
    required this.resolver,
    required this.startTransport,
    this.timeouts = const AbyssTeamWorkerTimeouts(),
    this.listener,
  });

  final AbyssTeamWorkerSessionResolver resolver;

  /// Starts the CLI (or a fixture transport in tests).
  final ClaudeTransportFactory startTransport;
  final AbyssTeamWorkerTimeouts timeouts;

  /// Optional lifecycle callbacks; never awaited and never consulted for
  /// fail-closed decisions.
  final AbyssTeamWorkerListener? listener;

  /// The callback id in the PreToolUse hook sent at initialize.
  static const denyHookId = 'abyss-team-deny-tools';

  /// Why a tool request is denied, in the CLI's own messages.
  static const denyReason =
      'Abyss team workers are text-only and may not use tools.';

  /// Runs [text] as the only input and returns the verified result.
  ///
  /// [AbyssTeamWorkerRequest.cancelled] stops the run and closes the
  /// process. [messageId] identifies the single user message; the host
  /// should pass a unique value per run.
  Future<AbyssTeamWorkerResult> run({
    required AbyssTeamWorkerRequest request,
    required String text,
    String? messageId,
  }) => _WorkerRun(
    worker: this,
    request: request,
    text: text,
    messageId: messageId,
  ).execute();

  static Map<String, Object?> get _hooks => {
    'PreToolUse': [
      {
        'matcher': '.*',
        'hookCallbackIds': const [denyHookId],
        // An unanswered callback must not let a tool through.
        'onFailure': 'block',
        'timeout': 10,
      },
    ],
  };
}

final class _WorkerRun {
  _WorkerRun({
    required this.worker,
    required this.request,
    required this.text,
    this.messageId,
  }) {
    // These are failed from the stream listener, which may run before or
    // after the corresponding await. Mark them handled so a failure in a
    // phase no longer awaited is not an unhandled future error.
    _init.future.ignore();
    _result.future.ignore();
  }

  final AbyssTeamWorker worker;
  final AbyssTeamWorkerRequest request;
  final String text;
  final String? messageId;

  AbyssTeamWorkerTimeouts get timeouts => worker.timeouts;

  final Completer<void> _init = Completer<void>();
  final Completer<Map<String, Object?>> _result =
      Completer<Map<String, Object?>>();

  ControlChannel? _control;
  ClaudeCodeTransport? _transport;
  StreamSubscription<Map<String, Object?>>? _subscription;

  late final AbyssTeamWorkerSession _session;
  late final String _expectedSessionId;
  late final String _expectedModel;

  bool _failed = false;
  bool _initConfirmed = false;

  Future<AbyssTeamWorkerResult> execute() async {
    if (request.teamId.trim().isEmpty ||
        request.memberId.trim().isEmpty ||
        request.workspace.trim().isEmpty ||
        request.model.trim().isEmpty ||
        request.sessionId.trim().isEmpty) {
      throw const AbyssTeamWorkerRefused(
        'The worker request is incomplete.',
        detail:
            'teamId, memberId, workspace, model and sessionId are required.',
      );
    }
    if (request.model == 'default') {
      throw const AbyssTeamWorkerUnsafeLaunch(
        'The worker model is an alias.',
        detail: 'The host must bind an exact, resolved model id.',
      );
    }
    if (text.trim().isEmpty) {
      throw const AbyssTeamWorkerRefused(
        'The worker input is empty.',
        detail: 'No model input was sent.',
      );
    }
    if (messageId != null && messageId!.trim().isEmpty) {
      throw const AbyssTeamWorkerRefused(
        'The worker message id is empty.',
        detail: 'No model input was sent.',
      );
    }

    _session = await _bounded(
      worker.resolver.resolve(request),
      timeouts.resolve,
      'session settings',
    );
    _validateSession();
    _expectedSessionId = _session.cliSessionId;
    _expectedModel = request.model;

    ClaudeCodeTransport? transport;
    try {
      transport = await _start(_session.launch);
      _transport = transport;
      final control = _control = ControlChannel(transport.write);
      _subscription = transport.messages.listen(
        _receive,
        onError: (Object error, StackTrace stack) {
          _fail(
            AbyssTeamWorkerRefused(
              'The Claude Code worker stream failed.',
              detail: '$error',
            ),
          );
        },
      );
      // A transport that ends without its exit message (or with one this
      // listener missed) still cannot leave the run waiting.
      unawaited(
        transport.exited
            .then<void>((_) {
              if (!_result.isCompleted) {
                _fail(
                  const AbyssTeamWorkerRefused(
                    'Claude Code exited before a verified result.',
                  ),
                );
              }
            })
            .catchError((Object _) {}),
      );

      final Map<String, Object?> initialized;
      try {
        initialized = await _bounded(
          control.request('initialize', {
            'promptSuggestions': false,
            'hooks': AbyssTeamWorker._hooks,
          }),
          timeouts.initialize,
          'hooks',
        );
      } on AbyssTeamWorkerException {
        rethrow;
      } on Object catch (error) {
        throw AbyssTeamWorkerRefused(
          'Claude Code did not accept the worker hooks.',
          detail: '$error',
        );
      }

      // No user message before the hooks are acknowledged.
      if (initialized['hooks_applied'] != true) {
        throw const AbyssTeamWorkerRefused(
          'Claude Code did not apply the worker hooks.',
          detail: 'No model input was sent.',
        );
      }
      if (initialized['current_permission_mode'] case final String mode
          when mode != 'default') {
        throw AbyssTeamWorkerRefused(
          'Claude Code started in the wrong permission mode.',
          detail: 'Expected default, got $mode. No model input was sent.',
        );
      }

      try {
        transport.write({
          'type': 'user',
          'uuid':
              messageId ?? 'abyss-team-${request.teamId}-${request.memberId}',
          'session_id': _expectedSessionId,
          'parent_tool_use_id': null,
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': text},
            ],
          },
        });
      } on Object catch (error) {
        throw AbyssTeamWorkerRefused(
          'The worker input could not be sent.',
          detail: '$error',
        );
      }

      // The CLI reports its identity only after the input above. It must
      // match the owned session before any result is accepted.
      await _bounded(_init.future, timeouts.sessionInit, 'system/init');
      final message = await _bounded(_result.future, timeouts.result, 'result');
      final result = AbyssTeamWorkerResult(
        hostSessionId: request.sessionId,
        sessionId: message['session_id']! as String,
        model: _expectedModel,
        text: message['result']! as String,
      );
      _notify(worker.listener, (listener) => listener.resultAccepted(result));
      return result;
    } finally {
      await _shutdown();
    }
  }

  Future<ClaudeCodeTransport> _start(ClaudeLaunch launch) async {
    final starting = worker.startTransport(launch);
    try {
      return await _bounded(starting, timeouts.start, 'process start');
    } on Object {
      // Cancelled, timed out, or failed: a transport that arrives after
      // this run gave up is closed, never used.
      unawaited(
        starting.then<void>((late) {
          try {
            late.close();
          } on Object {
            // Already gone.
          }
          late.exited.ignore();
        }, onError: (Object _) {}),
      );
      rethrow;
    }
  }

  Future<T> _bounded<T>(Future<T> operation, Duration limit, String phase) {
    final done = Completer<T>();
    final timer = Timer(limit, () {
      if (!done.isCompleted) {
        done.completeError(AbyssTeamWorkerTimeout(phase, limit));
      }
    });
    void cancel() {
      if (!done.isCompleted) {
        done.completeError(const AbyssTeamWorkerCancelled());
      }
    }

    operation.then<void>(
      (value) {
        if (!done.isCompleted) done.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      },
    );
    request.cancelled?.then<void>(
      (_) => cancel(),
      onError: (Object _) => cancel(),
    );
    return done.future.whenComplete(timer.cancel);
  }

  void _validateSession() {
    final launch = _session.launch;

    Never unsafe(String why) => throw AbyssTeamWorkerUnsafeLaunch(
      'The worker launch is not safe.',
      detail: why,
    );

    if (_session.cliSessionId.trim().isEmpty) {
      unsafe('The host-owned CLI session id is empty.');
    }
    if (launch.cwd != request.workspace) {
      unsafe('The launch cwd differs from the request workspace.');
    }
    final exactSession = request.resume
        ? launch.resume == _session.cliSessionId && launch.newSessionId == null
        : launch.resume == null &&
              launch.newSessionId == _session.cliSessionId &&
              request.sessionId == _session.cliSessionId;
    if (!exactSession || !launch.persist) {
      unsafe('The launch must keep the exact host-owned CLI session.');
    }
    if (launch.model != request.model) {
      unsafe('The launch model differs from the bound model.');
    }
    if (launch.tools == null || launch.tools!.isNotEmpty) {
      unsafe('The launch enables built-in tools.');
    }
    if (launch.userServers) {
      unsafe('The launch keeps the user MCP servers.');
    }
    if (launch.sdkServers.isNotEmpty) {
      unsafe('The launch adds MCP servers.');
    }
    if (launch.allowed.isNotEmpty || launch.readable.isNotEmpty) {
      unsafe('The launch pre-approves tools or folders.');
    }
    if (launch.models.isNotEmpty ||
        launch.additionalModels.isNotEmpty ||
        launch.subagentPool.isNotEmpty) {
      unsafe('The launch offers another model or subagent model.');
    }
    if (launch.directories.isNotEmpty || launch.skillsDirectory != null) {
      unsafe('The launch adds folders.');
    }
    if (launch.folderInstructions) {
      unsafe('The launch reads folder instructions.');
    }
    if (!launch.ownPrompt) {
      unsafe('The launch uses Claude Code\'s own system prompt.');
    }
    if (launch.approvesAll) {
      unsafe('The launch approves actions automatically.');
    }
    if (launch.permissionMode != 'default') {
      unsafe('The launch must start in the default permission mode.');
    }
    if (launch.settingsPath != null) {
      unsafe('The launch reads flag settings from an unverified file.');
    }
    if (launch.pluginId != null) {
      unsafe('The launch is a plugin session.');
    }
    if (launch.builtinCore) {
      unsafe('The launch is a built-in core session.');
    }
  }

  void _receive(Map<String, Object?> message) {
    final control = _control;
    if (control == null) return;
    if (control.receive(message)) return;
    switch (message['type']) {
      case 'control_request':
        _answerControlRequest(control, message);
      case 'system' when message['subtype'] == 'init':
        _acceptInit(message);
      case 'system' when message['subtype'] == 'model_refusal_fallback':
        _fail(
          const AbyssTeamWorkerRefused(
            'Claude Code tried to change models.',
            detail: 'The worker allows one exact model and no fallback.',
          ),
        );
      case 'system'
          when message['subtype'] == 'subagent_transcript' ||
              message['subtype'] == 'task_started' ||
              message['subtype'] == 'swarm_update':
        _fail(
          const AbyssTeamWorkerRefused(
            'Claude Code reported a subagent.',
            detail: 'The worker allows no nested agents.',
          ),
        );
      case 'assistant':
        if (_hasToolUse(message)) {
          _fail(
            const AbyssTeamWorkerRefused(
              'Claude Code tried to use a tool.',
              detail: 'The worker allows text only.',
            ),
          );
        }
      case 'result':
        _acceptResult(message);
      case ClaudeExit.type:
        if (_result.isCompleted) return;
        final code = message['code'];
        final stderr = message['stderr'];
        _fail(
          AbyssTeamWorkerRefused(
            'Claude Code exited before a verified result.',
            detail: stderr is String && stderr.trim().isNotEmpty
                ? 'exit $code: ${stderr.trim()}'
                : 'exit $code',
          ),
        );
    }
  }

  void _acceptInit(Map<String, Object?> message) {
    if (_failed) return;
    if (_init.isCompleted) {
      _fail(
        const AbyssTeamWorkerRefused(
          'Claude Code sent more than one session init.',
          detail: 'No second session is accepted.',
        ),
      );
      return;
    }
    final sessionId = message['session_id'];
    if (sessionId is! String || sessionId.isEmpty) {
      _fail(
        const AbyssTeamWorkerRefused(
          'Claude Code did not report a session id.',
        ),
      );
      return;
    }
    if (sessionId != _expectedSessionId) {
      _fail(
        AbyssTeamWorkerRefused(
          'Claude Code resumed another session.',
          detail: 'Expected $_expectedSessionId, got $sessionId.',
        ),
      );
      return;
    }
    final model = message['model'];
    if (model is! String || model.isEmpty) {
      _fail(
        const AbyssTeamWorkerRefused('Claude Code did not report a model.'),
      );
      return;
    }
    if (model != _expectedModel) {
      _fail(
        AbyssTeamWorkerRefused(
          'Claude Code runs on another model.',
          detail: 'Expected $_expectedModel, got $model.',
        ),
      );
      return;
    }
    if (_nonEmpty(message['tools'])) {
      _fail(
        const AbyssTeamWorkerRefused(
          'Claude Code reports built-in tools.',
          detail: 'The worker allows text only.',
        ),
      );
      return;
    }
    // The CLI advertises built-in agent definitions even with an empty
    // tools list. A definition is not runnable without Agent/Task access.
    // Actual nested activity, tool requests, or a nonempty tool list still
    // cause refusal; the launch also applies an all-tools deny hook.
    if (_nonEmpty(message['mcp_servers'])) {
      _fail(
        const AbyssTeamWorkerRefused(
          'Claude Code reports MCP servers.',
          detail: 'The worker allows no MCP servers.',
        ),
      );
      return;
    }
    if (message['permissionMode'] case final String mode
        when mode != 'default') {
      _fail(
        AbyssTeamWorkerRefused(
          'Claude Code reports the wrong permission mode.',
          detail: 'Expected default, got $mode.',
        ),
      );
      return;
    }
    _initConfirmed = true;
    _notify(
      worker.listener,
      (listener) => listener.sessionConfirmed(
        hostSessionId: request.sessionId,
        cliSessionId: sessionId,
        model: model,
      ),
    );
    _init.complete();
  }

  /// Calls [listener] for information only: a throwing listener cannot
  /// change the run or keep a verified result from returning.
  void _notify(
    AbyssTeamWorkerListener? listener,
    void Function(AbyssTeamWorkerListener) call,
  ) {
    if (listener == null) return;
    try {
      call(listener);
    } on Object {
      // Informational.
    }
  }

  bool _nonEmpty(Object? value) => switch (value) {
    final List<Object?> list => list.isNotEmpty,
    null => false,
    _ => true,
  };

  void _acceptResult(Map<String, Object?> message) {
    if (_failed || _result.isCompleted) return;
    if (!_initConfirmed) {
      _fail(
        const AbyssTeamWorkerRefused(
          'Claude Code returned a result before confirming its session.',
          detail: 'No result was accepted.',
        ),
      );
      return;
    }
    if (message['is_error'] != false) {
      final text = message['result'];
      _fail(
        AbyssTeamWorkerRefused(
          'Claude Code returned an error result.',
          detail: text is String && text.trim().isNotEmpty ? text.trim() : null,
        ),
      );
      return;
    }
    final text = message['result'];
    if (text is! String || text.trim().isEmpty) {
      _fail(
        const AbyssTeamWorkerRefused('Claude Code returned no result text.'),
      );
      return;
    }
    final sessionId = message['session_id'];
    if (sessionId is! String || sessionId != _expectedSessionId) {
      _fail(
        AbyssTeamWorkerRefused(
          'The result belongs to another session.',
          detail: 'Expected $_expectedSessionId, got $sessionId.',
        ),
      );
      return;
    }
    _result.complete(message);
  }

  void _answerControlRequest(
    ControlChannel control,
    Map<String, Object?> message,
  ) {
    final id = message['request_id'];
    if (id is! String) return;
    final request = (message['request'] as Map?)?.cast<String, Object?>();
    final subtype = request?['subtype'];
    switch (subtype) {
      case 'hook_callback':
        // Answered before the run is failed, so the CLI is not left
        // waiting on a callback for a worker that is going away.
        control.respond(id, const {
          'hookSpecificOutput': {
            'hookEventName': 'PreToolUse',
            'permissionDecision': 'deny',
            'permissionDecisionReason': AbyssTeamWorker.denyReason,
          },
        });
        _fail(
          const AbyssTeamWorkerRefused(
            'Claude Code tried to use a tool.',
            detail: 'The worker allows text only.',
          ),
        );
      case 'can_use_tool':
        control.respond(id, const {
          'behavior': 'deny',
          'message': AbyssTeamWorker.denyReason,
        });
        _fail(
          const AbyssTeamWorkerRefused(
            'Claude Code tried to use a tool.',
            detail: 'The worker allows text only.',
          ),
        );
      case 'can_use_agent' || 'retry_agent':
        control.respond(id, const {
          'behavior': 'deny',
          'message': AbyssTeamWorker.denyReason,
        });
        _fail(
          const AbyssTeamWorkerRefused(
            'Claude Code tried to start a subagent.',
            detail: 'The worker allows no nested agents.',
          ),
        );
      case 'elicitation':
        control.respond(id, const {'action': 'decline'});
        _fail(
          const AbyssTeamWorkerRefused(
            'Claude Code asked the worker a question.',
            detail: 'A text-only worker does not answer elicitations.',
          ),
        );
      default:
        control.refuse(id, 'Abyss team workers do not support $subtype.');
        _fail(
          AbyssTeamWorkerRefused(
            'Claude Code sent an unsupported control request.',
            detail: 'Subtype: $subtype.',
          ),
        );
    }
  }

  bool _hasToolUse(Map<String, Object?> message) {
    final body = message['message'];
    if (body is! Map) return false;
    final content = body['content'];
    if (content is! List) return false;
    return content.any((block) => block is Map && block['type'] == 'tool_use');
  }

  void _fail(Object error) {
    if (_failed) return;
    _failed = true;
    if (!_init.isCompleted) _init.completeError(error);
    if (!_result.isCompleted) _result.completeError(error);
  }

  Future<void> _shutdown() async {
    final control = _control;
    _control = null;
    control?.failAll('Abyss team worker closed');

    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      try {
        await subscription.cancel().timeout(timeouts.shutdown);
      } on Object {
        // A stream that will not close must not hold the run open.
      }
    }

    final transport = _transport;
    _transport = null;
    if (transport == null) return;
    try {
      transport.close();
    } on Object {
      // Already gone.
    }
    try {
      await transport.exited.timeout(timeouts.shutdown);
    } on Object {
      // Bounded: the caller learns of a hung process from the phase
      // timeouts, not by waiting for ever here.
    }
  }
}
