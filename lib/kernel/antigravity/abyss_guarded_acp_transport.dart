import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:path/path.dart' as p;

import '../../platform/app_edition.dart';
import '../claude_code/claude_code_transport.dart';
import 'abyss_agy_runtime.dart';
import 'agy_transport_io.dart';

/// Explicit development entry point. It is not registered as the default
/// runtime, nor exposed by the provider picker. The caller owns the pinned
/// runtime and the life of its predeclared MCP endpoint.
Future<AgyTransport> startAbyssGuardedAcp(
  ClaudeLaunch launch, {
  required AbyssPreparedAgyRuntime runtime,
  required acp.AgyPrimarySessionPolicy policy,
  required acp.AgyPrimarySessionOwnership ownership,
}) {
  if (!AppEdition.isAbyss ||
      !launch.agy ||
      !launch.persist ||
      launch.userServers ||
      launch.approvesAll ||
      launch.sdkServers.isNotEmpty ||
      launch.directories.isNotEmpty ||
      policy.dynamicMcpServers ||
      !policy.requireBranch ||
      !acp.samePrimaryProject(runtime.workspace, policy.workspaceDir) ||
      !acp.samePrimaryProject(runtime.guard.projectRoot, launch.cwd)) {
    throw const acp.AgyUnavailable(
      'The protected ACP configuration is not available',
    );
  }
  return AgyTransport.start(
    launch,
    runtime: runtime,
    primarySessionPolicy: policy,
    ownership: ownership,
    protectedMcpServer: runtime.guard.proposalIdentity.serverName,
    brainDir: p.join(runtime.geminiDir, 'antigravity-cli', 'brain'),
  );
}

/// Only capability is starting the prepared, independently isolated process.
/// No login, install, deletion, spare runtime or ordinary-system fallback.
final class AbyssPreparedAgyRuntime implements acp.AgyRuntime {
  AbyssPreparedAgyRuntime(this.guard, {this.launcher});

  final AbyssAgyGuard guard;
  final AbyssAgyProcessLauncher? launcher;
  final Set<acp.AcpTransport> _processes = {};
  Completer<void>? _starting;
  bool _closed = false;
  String get workspace => guard.workspacePath;
  String get geminiDir => guard.geminiDirectory;

  @override
  Future<String> version() async => guard.pinnedBuild.version;

  @override
  Future<acp.AcpTransport> start(String cwd) async {
    if (_closed ||
        _starting != null ||
        _processes.isNotEmpty ||
        !acp.samePrimaryProject(cwd, workspace)) {
      throw const acp.AgyUnavailable(
        'The protected Antigravity process is unavailable',
      );
    }
    final starting = _starting = Completer<void>();
    try {
      final prepared = await guard.prepare();
      final steps = prepared.mcpInstallSteps;
      if (steps == null || _closed) {
        throw const acp.AgyUnavailable('No predeclared team MCP is prepared');
      }
      if (launcher == null) {
        await _verifyHookRuns(
          prepared.spec,
          guard.powershellPath,
          steps.serverName,
        );
        await _verifyPluginRegistration(steps);
      }
      if (_closed) {
        throw const acp.AgyUnavailable(
          'The protected Antigravity runtime has ended',
        );
      }
      final process = await prepared.start(launcher: launcher);
      // Track even a process created concurrently with stopAll. The shutdown
      // waits for this start to settle before deciding the runtime drained.
      _processes.add(process);
      process.exited.then<void>((_) => _processes.remove(process)).ignore();
      if (_closed) {
        process.close();
        throw const acp.AgyUnavailable(
          'The protected Antigravity runtime has ended',
        );
      }
      return process;
    } finally {
      _starting = null;
      starting.complete();
    }
  }

  static Future<void> _verifyHookRuns(
    AbyssAgyLaunchSpec spec,
    String shell,
    String server,
  ) async {
    await _verifyHookDecision(spec, shell, const {
      'name': 'invoke_subagent',
      'args': <String, Object?>{},
    }, AbyssAgyHookPolicy.denyJson);
    await _verifyHookDecision(spec, shell, {
      'name': 'call_mcp_tool',
      'args': {
        'ServerName': server,
        'ToolName': 'list_members',
        'Arguments': <String, Object?>{},
      },
    }, AbyssAgyHookPolicy.allowJson);
  }

  static Future<void> _verifyHookDecision(
    AbyssAgyLaunchSpec spec,
    String shell,
    Map<String, Object?> call,
    String expected,
  ) async {
    final process = await Process.start(
      shell,
      [
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-File',
        spec.hookScriptPath,
      ],
      workingDirectory: spec.workingDirectory,
      environment: spec.environment,
      includeParentEnvironment: false,
    );
    final stdout = process.stdout.expand((c) => c).take(4096).toList();
    final stderr = process.stderr.drain<void>();
    try {
      process.stdin.writeln(jsonEncode({'toolCall': call}));
      await process.stdin.close();
      final code = await process.exitCode.timeout(const Duration(seconds: 8));
      final bytes = await stdout.timeout(const Duration(seconds: 2));
      await stderr.timeout(const Duration(seconds: 2));
      if (code != 0 || String.fromCharCodes(bytes).trim() != expected) {
        throw const acp.AgyUnavailable(
          'The protected ACP hook did not produce the expected decision',
        );
      }
    } finally {
      process.kill();
    }
  }

  static Future<void> _verifyPluginRegistration(
    AbyssAgyMcpInstallSteps steps,
  ) async {
    // A guarded root is provisioned separately. Never install a plugin into
    // a random or existing login profile as a side effect of opening chat.
    final proc = await Process.start(
      steps.executable,
      steps.listArguments,
      workingDirectory: steps.workingDirectory,
      environment: steps.environment,
      includeParentEnvironment: false,
    );
    final output = proc.stdout
        .expand((chunk) => chunk)
        .take(128 * 1024)
        .toList();
    final stderr = proc.stderr.drain<void>();
    try {
      final code = await proc.exitCode.timeout(const Duration(seconds: 15));
      final bytes = await output.timeout(const Duration(seconds: 2));
      await stderr.timeout(const Duration(seconds: 2));
      if (code != 0 ||
          bytes.length >= 128 * 1024 ||
          !String.fromCharCodes(bytes)
              .contains('"${steps.identity.pluginName}"')) {
        throw const acp.AgyUnavailable(
          'The prepared team MCP plugin is not registered',
        );
      }
    } finally {
      proc.kill();
    }
  }

  @override
  Future<void> stopAll() async {
    _closed = true;
    await _starting?.future.timeout(const Duration(seconds: 25));
    final processes = _processes.toList();
    for (final process in processes) {
      process.close();
    }
    await Future.wait(processes.map((item) => item.exited))
        .timeout(const Duration(seconds: 5));
  }

  @override
  void warm() {}

  Never _unavailable() => throw const acp.AgyUnavailable(
    'This action is unavailable in the guarded development runtime',
  );

  @override
  Future<String> latestVersion() async => _unavailable();
  @override
  Future<void> install({void Function(double progress)? onProgress}) async =>
      _unavailable();
  @override
  Future<List<acp.AgyModel>> models({bool refresh = false}) async =>
      _unavailable();
  @override
  List<acp.AgyModel>? get cachedModels => null;
  @override
  String? get signedInAccount => null;
  @override
  acp.AgyQuota? get cachedQuota => null;
  @override
  Future<acp.AgyQuota> quota({bool refresh = false}) async => _unavailable();
  @override
  Future<void> signIn({Future<void>? cancel}) async => _unavailable();
  @override
  Future<void> signOut() async => _unavailable();
  @override
  Future<void> deleteSession(String sessionId) async => _unavailable();
}
