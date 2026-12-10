import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../models/launch_environment.dart' show ClaudeModelVariables;
import '../usage/usage_capture.dart' show UsageHeaders;
import 'dispatch_models.dart';
import 'dispatch_scheduler.dart';
import 'dispatch_store.dart';
import 'windows_job_process.dart';

/// A deliberately restricted Claude Code CLI Worker, not a security sandbox.
/// No interactive-session transport, SDK MCP bridge, shell or host tool runs
/// here. The caller admits a trusted native CLI build; launcher/protocol tests
/// do not certify arbitrary executables implementing the same JSON protocol.
final class ClaudeWorkerAdapter implements CancellableDispatchWorker {
  ClaudeWorkerAdapter({
    required this.executable,
    Directory? sandboxRoot,
    Map<String, String> providerEnvironment = const {},
    this.runTimeout = const Duration(hours: 2),
    this.exitTimeout = const Duration(seconds: 30),
  }) : sandboxRoot = sandboxRoot ??
           Directory(p.join(Directory.systemTemp.path, 'abyss-dispatch-workers')),
       providerEnvironment = Map.unmodifiable(providerEnvironment) {
    if (runTimeout <= Duration.zero || exitTimeout <= Duration.zero) {
      throw ArgumentError('Worker timeouts must be positive');
    }
    for (final entry in providerEnvironment.entries) {
      if (!_allowsProviderVariable(entry.key, entry.value) ||
          entry.value.contains('\u0000')) {
        throw ArgumentError('Only explicit provider variables are permitted');
      }
    }
  }

  final String executable;
  final Directory sandboxRoot;
  final Map<String, String> providerEnvironment;
  final Duration runTimeout;
  final Duration exitTimeout;
  final _runs = <(String, String), _Run>{};

  static const _tools = 'Read,Edit';
  static const _providerVariables = {
    ClaudeModelVariables.baseUrl,
    ClaudeModelVariables.authToken,
    ClaudeModelVariables.apiKey,
    ClaudeModelVariables.model,
    ClaudeModelVariables.opus,
    ClaudeModelVariables.sonnet,
    ClaudeModelVariables.haiku,
    ClaudeModelVariables.subagent,
    ClaudeModelVariables.subagentForce,
    ClaudeModelVariables.alwaysEnableEffort,
    ClaudeModelVariables.customHeadersVariable,
    UsageHeaders.gatewayHintsVariable,
    'NO_PROXY',
    'no_proxy',
  };
  static const _clearOnlyVariables = {
    'CLAUDE_CODE_USE_BEDROCK',
    'CLAUDE_CODE_USE_VERTEX',
    'CLAUDE_CODE_USE_FOUNDRY',
    'ANTHROPIC_SMALL_FAST_MODEL',
  };

  static bool _allowsProviderVariable(String key, String value) =>
      _providerVariables.contains(key) ||
      (key == ClaudeModelVariables.nonessentialTraffic && value == '1') ||
      (_clearOnlyVariables.contains(key) && value.isEmpty);

  /// Project a trusted provider launch environment onto the worker profile.
  /// Unknown settings are ignored; malformed allowed values still fail closed.
  static Map<String, String> filterProviderEnvironment(
    Map<String, String> environment,
  ) => {
    for (final MapEntry(:key, :value) in environment.entries)
      if (_allowsProviderVariable(key, value)) key: value,
  };

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    _validate(task);
    final attempt = task.activeAttemptId!;
    final key = (task.taskId, attempt);
    if (_runs.containsKey(key)) throw StateError('Attempt already owned');
    // Reserve synchronously, before any filesystem await. cancel() can see a
    // pending start, and a duplicate can never replace its process owner.
    final run = _Run(task, report, _uuid());
    _runs[key] = run;
    try {
      // A cancelled reservation must never create files or a process.
      if (run.cancelled) {
        await _uncertain(run, 'cancelled before any filesystem change');
        _forget(key, run);
        return;
      }
      await sandboxRoot.create(recursive: true);
      // Never reuse an old config/TEMP directory or a path based on task IDs.
      // An old CLI could have written settings or hooks there.
      final prefix = '${task.taskId}-$attempt-'.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
      final root = await sandboxRoot.createTemp(prefix);
      run.directory = root;
      final config = await Directory(p.join(root.path, 'config')).create();
      final tmp = await Directory(p.join(root.path, 'tmp')).create();
      final mcp = File(p.join(config.path, 'empty-mcp.json'));
      final settings = File(p.join(config.path, 'managed-settings.json'));
      await mcp.writeAsString('{"mcpServers":{}}', flush: true);
      await settings.writeAsString(
        '{"disableAllHooks":true,"hooks":{}}',
        flush: true,
      );
      if (run.cancelled) {
        await _uncertain(run, 'cancelled before native launch');
        _forget(key, run);
        return;
      }
      final process = WindowsJobProcess.start(
        executable: executable,
        arguments: [
          ...managedArguments(mcp.path),
          '--settings', settings.path,
          '--session-id', run.sessionId,
        ],
        workingDirectory: task.projectPath,
        environment: _environment(config.path, tmp.path),
        captureStandardIo: true,
      );
      run.process = process;
      // Start draining immediately, including while the durable started
      // callback is awaited. No input is sent until that callback succeeds.
      run.output = _consume(run);
      run.output!.ignore();
      final accepted = await _report(run, DispatchEventKind.started,
        detail: 'pid=${process.pid};creationTime100ns=${process.creationTime100ns}',
      );
      if (!accepted) {
        run.failure ??= 'start identity report rejected';
        await _stopTree(run);
      } else if (!run.cancelled) {
        await process.writeStandardInput(
          utf8.encode('${jsonEncode(managedInput(task, sessionId: run.sessionId))}\n'),
        ).timeout(exitTimeout);
        await process.closeStandardInput();
      }
    } on Object catch (error) {
      run.failure ??= 'managed start failed: ${error.runtimeType}';
      if (run.process == null) {
        await _uncertain(run, run.failure!);
        _forget(key, run);
      } else {
        await _stopTree(run);
      }
    } finally {
      run.prepared.complete();
      if (run.process != null) {
        // This future contains every error and owns all post-launch cleanup.
        unawaited(_supervise(key, run));
      } else if (!run.done.isCompleted) {
        run.done.complete();
      }
    }
  }

  /// Cancellation sets a synchronous fence against further results. Only the
  /// supervisor disposes handles, so cancel and natural exit cannot race the
  /// exit-code read. Failure to prove tree exit retains the run for retry.
  @override
  Future<void> cancel(String taskId, String attemptId) async {
    final run = _runs[(taskId, attemptId)];
    if (run == null || run.completed) return;
    run.cancelled = true;
    await run.prepared.future;
    if (run.process == null) return;
    await _stopTree(run);
    if (!run.treeStopped) {
      await _uncertain(run, run.failure ?? 'cancel tree exit unconfirmed');
      return; // Keep ownership; never wait an entire run timeout on cancel.
    }
    await run.done.future;
    // A failed supervision pass leaves ownership intact and may be retried.
    if (!run.completed && run.treeStopped) {
      await _supervise((taskId, attemptId), run);
    }
  }

  Future<void> _stopTree(_Run run) async {
    if (run.process == null || run.completed || run.treeStopped) return;
    if (run.stopping != null) return run.stopping;
    final operation = () async {
      try {
        await run.process!.terminateTree(timeout: exitTimeout);
        run.treeStopped = true;
      } on Object catch (error) {
        run.failure ??= 'tree termination unconfirmed: ${error.runtimeType}';
      }
    }();
    run.stopping = operation;
    await operation;
    run.stopping = null;
  }

  Future<void> _supervise((String, String) key, _Run run) async {
    if (run.supervising || run.completed) return;
    run.supervising = true;
    try {
      final process = run.process!;
      try {
        await process.waitForTreeExit(timeout: runTimeout);
      } on Object catch (error) {
        run.failure ??= 'tree exit unconfirmed: ${error.runtimeType}';
        await _uncertain(run, run.failure!);
        await _stopTree(run);
        if (!run.treeStopped) return;
      }
      await run.stopping;
      // The only disposal owner reads this while the process handle is open.
      final code = process.rootExitCode;
      try {
        await run.output!.timeout(exitTimeout);
      } on Object catch (error) {
        run.failure ??= 'protocol interrupted: ${error.runtimeType}';
      }
      if (run.cancelled) {
        // Mark unknown FIRST: a previously accepted result must not combine
        // with this cancellation exit and unlock the repository as success.
        await _uncertain(run, 'cancelled; full Job tree exit confirmed');
        await _report(run, DispatchEventKind.exited,
          detail: 'pid=${process.pid};creationTime100ns=${process.creationTime100ns};cancelled',
        );
      } else if (run.failure != null || run.result == null || code != 0) {
        await _uncertain(run,
          run.failure ?? 'missing result or unexpected root exit code ($code)',
        );
      } else {
        await _report(run, DispatchEventKind.exited,
          detail: 'pid=${process.pid};creationTime100ns=${process.creationTime100ns};exitCode=$code',
        );
      }
      await process.dispose();
      run.completed = true;
      _forget(key, run);
    } on Object catch (error) {
      run.failure ??= 'supervision failed: ${error.runtimeType}';
      await _uncertain(run, run.failure!);
      await _stopTree(run);
      // Keep the run reachable unless disposal itself confirms empty.
      if (run.treeStopped) {
        try {
          await run.process!.dispose();
          run.completed = true;
          _forget(key, run);
        } on Object { /* retain ownership for explicit cancellation retry */ }
      }
    } finally {
      run.supervising = false;
      if (!run.done.isCompleted) run.done.complete();
    }
  }

  Future<bool> _report(_Run run, DispatchEventKind kind, {
    String? detail, DispatchResult? result,
  }) async {
    try {
      return await run.report((
        attemptId: run.task.activeAttemptId,
        kind: kind, detail: detail, result: result,
      ));
    } on Object {
      // A persistence/callback error is not exit evidence. Never log the
      // exception text: it may contain an explicitly supplied provider token.
      run.failure ??= 'report callback failed';
      return false;
    }
  }

  Future<void> _uncertain(_Run run, String reason) async {
    if (run.uncertainReported) return;
    if (await _report(run, DispatchEventKind.uncertain, detail: reason)) {
      run.uncertainReported = true;
    }
  }

  Future<void> _consume(_Run run) => Future.wait([
    _stdout(run),
    // Stderr is drained but deliberately not retained (may contain secrets).
    run.process!.standardError.drain<void>(),
  ], eagerError: true).then((_) {}).catchError((Object error) async {
    run.failure ??= 'protocol interrupted: ${error.runtimeType}';
    await _uncertain(run, run.failure!);
    await _stopTree(run);
  });

  Future<void> _stdout(_Run run) async {
    await for (final line in run.process!.standardOutput
        .transform(utf8.decoder).transform(const LineSplitter())) {
      if (run.cancelled || run.failure != null) continue;
      if (line.trim().isEmpty) continue;
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected protocol object');
      }
      if (decoded['type'] == 'system' && decoded['subtype'] == 'init') {
        if (run.initialized || decoded['session_id'] != run.sessionId ||
            decoded['mcp_servers'] is! List ||
            (decoded['mcp_servers'] as List).isNotEmpty ||
            decoded['tools'] is! List ||
            (decoded['tools'] as List).toSet().difference({'Read', 'Edit'}).isNotEmpty) {
          throw const FormatException('Unapproved CLI initialization');
        }
        run.initialized = true;
      } else if (decoded['type'] == 'result') {
        if (!run.initialized || run.result != null ||
            decoded['session_id'] != run.sessionId ||
            decoded['is_error'] is! bool ||
            decoded['result'] is! String ||
            decoded['subtype'] != 'success') {
          throw const FormatException('Untrusted CLI result');
        }
        final isError = decoded['is_error'] as bool;
        run.result = (
          outcome: isError ? DispatchOutcome.failure : DispatchOutcome.success,
          error: isError ? 'Claude reported a failed result' : null,
          commitHash: null,
        );
        if (!await _report(run, DispatchEventKind.result, result: run.result)) {
          run.failure ??= 'result report rejected';
        }
      } else if (decoded['type'] == 'control_request') {
        // No SDK tool or host callback is executed. Unsupported interactive
        // control is an interruption, not a synthetic successful result.
        throw const FormatException('Interactive control is not admitted');
      }
    }
  }

  void _validate(DispatchTask task) {
    if (!Platform.isWindows) throw UnsupportedError('Windows worker only');
    if (!p.windows.isAbsolute(executable) ||
        !executable.toLowerCase().endsWith('.exe') ||
        executable.contains('\u0000') ||
        !File(executable).existsSync() ||
        {'cmd.exe', 'powershell.exe', 'pwsh.exe', 'bash.exe', 'wscript.exe',
          'cscript.exe', 'dart.exe', 'node.exe'}.contains(p.windows.basename(executable).toLowerCase())) {
      throw ArgumentError('Expected an absolute native Claude CLI, not a shell');
    }
    if (!p.windows.isAbsolute(task.projectPath) ||
        !Directory(task.projectPath).existsSync() ||
        !p.windows.isAbsolute(sandboxRoot.path) ||
        task.activeAttemptId == null || task.activeAttemptId!.isEmpty) {
      throw ArgumentError('Expected absolute project/config paths and attempt');
    }
  }

  static List<String> managedArguments(String emptyMcpConfigPath) => [
    '-p', '--input-format', 'stream-json', '--output-format', 'stream-json',
    '--verbose', '--strict-mcp-config', '--mcp-config', emptyMcpConfigPath,
    '--setting-sources', '', '--tools', _tools,
    '--permission-mode', 'acceptEdits', '--no-session-persistence',
  ];

  static String managedPrompt(DispatchTask task) => [
    if (task.spec case final spec?) spec.toMarkdown(), task.prompt,
  ].join('\n\n');

  static Map<String, Object?> managedInput(DispatchTask task, {
    String sessionId = '',
  }) => {
    'type': 'user', 'session_id': sessionId, 'parent_tool_use_id': null,
    'message': {'role': 'user', 'content': [
      {'type': 'text', 'text': managedPrompt(task)},
    ]},
  };

  Map<String, String> _environment(String config, String tmp) {
    final windows = Platform.environment['SYSTEMROOT'] ?? r'C:\Windows';
    return {
      'SystemRoot': windows, 'WINDIR': windows,
      'PATH': '$windows\\System32', 'PATHEXT': '.EXE',
      'HOME': config, 'USERPROFILE': config, 'APPDATA': config,
      'LOCALAPPDATA': config, 'CLAUDE_CONFIG_DIR': config,
      'TEMP': tmp, 'TMP': tmp,
      'ANTHROPIC_API_KEY': '', 'ANTHROPIC_AUTH_TOKEN': '', 'ANTHROPIC_BASE_URL': '',
      'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
      'DISABLE_TELEMETRY': '1', 'DISABLE_ERROR_REPORTING': '1',
      ...providerEnvironment,
    };
  }

  void _forget((String, String) key, _Run run) {
    if (identical(_runs[key], run)) _runs.remove(key);
  }

  static String _uuid() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }
}

final class _Run {
  _Run(this.task, this.report, this.sessionId);
  final DispatchTask task;
  final DispatchReport report;
  final String sessionId;
  final prepared = Completer<void>();
  final done = Completer<void>();
  WindowsJobProcess? process;
  Directory? directory;
  Future<void>? output;
  Future<void>? stopping;
  DispatchResult? result;
  String? failure;
  bool cancelled = false;
  bool initialized = false;
  bool supervising = false;
  bool treeStopped = false;
  bool completed = false;
  bool uncertainReported = false;
}
