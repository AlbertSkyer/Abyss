import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show newUuid;
import 'package:path/path.dart' as p;

import '../../models/launch_environment.dart';
import '../../models/model_runtime_io.dart' show grantTeamWorkerModel;
import 'abyss_team_dispatch.dart';
import 'abyss_team_worker.dart' show AbyssTeamWorkerCancelled;
import 'abyss_team_worker_provider.dart';
import 'claude_code_transport.dart';
import 'control_channel.dart';
import 'process_transport_io.dart';

/// Practical-mode team worker for Abyss ACP standalone preview.
///
/// Unlike the strict text-only [AbyssTeamWorker] scaffold, this worker keeps
/// standard Claude Code workspace tools enabled in [AbyssTeamWork.cwd] (the
/// project, or the member's own git worktree when it is isolated) so
/// persistent team members can inspect files, search code, and perform work in
/// the actual project directory while still routing models through a scoped
/// per-run host proxy grant (never exposing upstream API keys).
final class AbyssPreviewTeamWorker {
  const AbyssPreviewTeamWorker({
    required this.root,
    required this.executable,
    this.permissionMode = 'acceptEdits',
    this.grant = _grantWithTools,
    this.turnTimeout = const Duration(minutes: 10),
    this.onStep,
  });

  static Future<WorkerProxyGrant?> _grantWithTools(
    String provider,
    String model,
  ) => grantTeamWorkerModel(provider, model, allowTools: true);

  final Directory root;
  final String executable;
  final String permissionMode;
  final Future<WorkerProxyGrant?> Function(String provider, String model) grant;
  final Duration turnTimeout;

  /// Reports each tool call as it streams, e.g. `Read lib/foo.dart`, and a
  /// `Denied …` step when a tool is refused by the permission mode.
  final void Function(String step)? onStep;

  static const _readOnlyTools = <String>{
    'Read',
    'Glob',
    'Grep',
    'LS',
    'WebSearch',
    'WebFetch',
    'TodoRead',
    'TodoWrite',
  };

  static const _editTools = <String>{
    ..._readOnlyTools,
    'Edit',
    'Write',
    'MultiEdit',
    'NotebookEdit',
  };

  Future<String> execute(
    AbyssTeamWork work,
    Future<void> cancelled, {
    void Function(String step)? onStep,
  }) async {
    WorkerProxyGrant? lease;
    var open = true;
    try {
      final provider = AbyssTeamWorkerProvider(
        authorize: (providerId, modelId) async {
          if (!open) return null;
          final existing = lease;
          if (existing != null) return existing.endpoint;
          final next = await grant(providerId, modelId);
          if (!open) {
            next?.revoke();
            return null;
          }
          lease = next;
          return next?.endpoint;
        },
      );
      final route = await provider.route(work.model);
      final memberHome = await Directory(
        p.join(root.path, _safeDirName(work.member)),
      ).create(recursive: true);
      final configDir = await Directory(
        p.join(memberHome.path, 'claude'),
      ).create(recursive: true);
      final tmpDir = await Directory(
        p.join(memberHome.path, 'tmp'),
      ).create(recursive: true);

      final launch = ClaudeLaunch(
        cwd: work.cwd,
        resume: work.resume ? work.session : null,
        newSessionId: work.resume ? null : work.session,
        persist: true,
        model: route.model,
        permissionMode: permissionMode,
      );

      final env = <String, String>{
        for (final key in [
          'SYSTEMROOT',
          'WINDIR',
          'COMSPEC',
          'PATHEXT',
          'PATH',
          'Path',
          'GIT_EXEC_PATH',
          'SSL_CERT_FILE',
          'SSL_CERT_DIR',
        ])
          key: ?Platform.environment[key],
        'HOME': memberHome.path,
        'USERPROFILE': memberHome.path,
        'APPDATA': memberHome.path,
        'LOCALAPPDATA': memberHome.path,
        'CLAUDE_CONFIG_DIR': configDir.path,
        'TEMP': tmpDir.path,
        'TMP': tmpDir.path,
        'ANTHROPIC_BASE_URL': route.endpoint.baseUrl,
        'ANTHROPIC_AUTH_TOKEN': route.endpoint.token,
        'ANTHROPIC_API_KEY': '',
        'ANTHROPIC_MODEL': route.model,
        'ANTHROPIC_DEFAULT_OPUS_MODEL': route.model,
        'ANTHROPIC_DEFAULT_SONNET_MODEL': route.model,
        'ANTHROPIC_DEFAULT_HAIKU_MODEL': route.model,
        'CLAUDE_CODE_SUBAGENT_MODEL': '',
        'CLAUDE_CODE_SUBAGENT_MODEL_FORCE': '',
        'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
        'DISABLE_TELEMETRY': '1',
        'DISABLE_ERROR_REPORTING': '1',
        'NO_PROXY': '127.0.0.1',
        'no_proxy': '127.0.0.1',
      };

      final process = await Process.start(
        executable,
        [
          ...launch.arguments,
          '--setting-sources',
          '',
          '--mcp-config',
          '{"mcpServers":{}}',
        ],
        workingDirectory: work.cwd,
        includeParentEnvironment: false,
        environment: env,
      );
      final transport = ProcessTransport.teamWorker(process, executable);
      return await runTurn(
        transport,
        work.prompt,
        cancelled,
        onStep: onStep ?? this.onStep,
      );
    } finally {
      open = false;
      lease?.revoke();
    }
  }

  Future<String> runTurn(
    ClaudeCodeTransport transport,
    String prompt,
    Future<void> cancelled, {
    void Function(String step)? onStep,
  }) async {
    final control = ControlChannel(transport.write);
    final emitStep = onStep ?? this.onStep;
    final result = Completer<String>();
    final textParts = <String>[];
    var settled = false;

    void finish(String value) {
      if (settled) return;
      settled = true;
      result.complete(value);
    }

    void fail(Object error) {
      if (settled) return;
      settled = true;
      result.completeError(error);
    }

    final sub = transport.messages.listen(
      (message) {
        if (control.receive(message)) return;
        switch (message['type']) {
          case 'control_request':
            _handleControl(control, message, onStep: emitStep);
          case 'assistant':
            final body = message['message'];
            if (body is Map && body['content'] is List) {
              for (final block in body['content'] as List) {
                if (block case {'type': 'text', 'text': final String text}
                    when text.trim().isNotEmpty) {
                  textParts.add(text);
                }
              }
              for (final step in assistantStepsOf(body)) {
                emitStep?.call(step);
              }
            }
          case 'result':
            final isError = message['is_error'] == true;
            final text = switch (message['result']) {
              final String s when s.trim().isNotEmpty => s.trim(),
              _ => textParts.join('\n\n').trim(),
            };
            if (isError) {
              fail(
                StateError(
                  text.isEmpty ? 'The worker reported an error.' : text,
                ),
              );
            } else {
              finish(text);
            }
          case ClaudeExit.type:
            if (!settled) {
              final stderr = '${message['stderr'] ?? ''}'.trim();
              fail(
                StateError(
                  stderr.isEmpty
                      ? 'The worker exited before returning a result.'
                      : stderr,
                ),
              );
            }
        }
      },
      onError: fail,
      onDone: () {
        if (!settled) {
          fail(StateError('The worker closed before returning a result.'));
        }
      },
    );

    unawaited(
      cancelled.then<void>((_) {
        if (!settled) {
          fail(const AbyssTeamWorkerCancelled());
          transport.close();
        }
      }),
    );

    try {
      await control
          .request('initialize', const {'promptSuggestions': false})
          .timeout(const Duration(seconds: 30));
      if (settled) return await result.future;
      transport.write({
        'type': 'user',
        'uuid': newUuid(),
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': prompt},
          ],
        },
      });
      return await result.future.timeout(turnTimeout);
    } finally {
      await sub.cancel();
      transport.close();
      await transport.exited.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
    }
  }

  void _handleControl(
    ControlChannel control,
    Map<String, Object?> message, {
    void Function(String step)? onStep,
  }) {
    final id = message['request_id'] as String?;
    final request = message['request'];
    if (id == null || request is! Map) return;
    final subtype = request['subtype'];
    if (subtype == 'can_use_tool') {
      final toolName = '${request['tool_name'] ?? ''}';
      final input = request['input'];
      final allowed = switch (permissionMode) {
        'bypassPermissions' || 'dontAsk' => true,
        'acceptEdits' => _editTools.contains(toolName),
        'plan' => _readOnlyTools.contains(toolName),
        _ => _readOnlyTools.contains(toolName),
      };
      if (allowed) {
        control.respond(id, {
          'behavior': 'allow',
          'updatedInput': input ?? const <String, Object?>{},
        });
      } else {
        control.respond(id, {
          'behavior': 'deny',
          'message':
              'Tool "$toolName" is not auto-approved in background worker mode ($permissionMode).',
        });
        onStep?.call(_truncate('Denied ${toolUseStep(toolName, input)}', 120));
      }
      return;
    }
    control.refuse(id, 'Unsupported control request: $subtype');
  }

  /// One concise line per `tool_use` block in an `assistant` message's
  /// content, e.g. `Read lib/foo.dart` or `Bash git status`.
  static List<String> assistantStepsOf(Map<Object?, Object?> body) {
    final content = body['content'];
    if (content is! List) return const [];
    final steps = <String>[];
    for (final block in content) {
      if (block is! Map || block['type'] != 'tool_use') continue;
      steps.add(toolUseStep('${block['name'] ?? ''}', block['input']));
    }
    return steps;
  }

  /// A concise, human-readable line for one tool call, truncated to about
  /// 120 characters so a busy worker's steps stay scannable.
  static String toolUseStep(String toolName, Object? input) {
    final detail = switch (toolName) {
      'Read' || 'Edit' || 'Write' || 'MultiEdit' =>
        _firstOf(input, const ['file_path', 'path']),
      'NotebookEdit' => _firstOf(input, const ['notebook_path', 'file_path']),
      'Glob' => _firstOf(input, const ['pattern']),
      'Grep' => _quoted(_firstOf(input, const ['pattern'])),
      'Bash' => _firstOf(input, const ['command']),
      'LS' => _firstOf(input, const ['path']),
      'WebSearch' => _quoted(_firstOf(input, const ['query', 'searchTerm'])),
      'WebFetch' => _firstOf(input, const ['url']),
      'Agent' || 'Task' =>
        _quoted(_firstOf(input, const ['description', 'prompt'])),
      _ => _firstOf(input, const [
        'description',
        'file_path',
        'path',
        'url',
        'query',
        'pattern',
        'command',
      ]),
    };
    final label = detail == null ? toolName : '$toolName $detail';
    return _truncate(label, 120);
  }

  static String? _firstOf(Object? input, List<String> keys) {
    if (input is! Map) return null;
    for (final key in keys) {
      final value = input[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return null;
  }

  static String? _quoted(String? value) =>
      value == null ? null : '"${value.replaceAll('"', '\\"')}"';

  static String _truncate(String text, int length) => text.length <= length
      ? text
      : '${text.substring(0, length - 3).trimRight()}...';

  static String _safeDirName(String id) =>
      id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
}
