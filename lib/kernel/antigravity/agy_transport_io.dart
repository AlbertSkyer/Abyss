import 'dart:async';

import 'package:bao_remote/acp.dart' as acp;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_environment.dart';
import 'agy_runtime.dart';
import 'agy_runtime_io.dart' show LocalAgyRuntime;

/// Desktop adapter wrapping [acp.AgyTransportCore] as a [ClaudeCodeTransport].
class AgyTransport implements ClaudeCodeTransport {
  AgyTransport._(this.launch, this._core);

  final ClaudeLaunch launch;
  final acp.AgyTransportCore _core;

  /// How the session is noted beside the conversation.
  static const syncType = acp.AgyTransportCore.syncType;

  /// How long agy is kept once a turn is over.
  static const idleFor = acp.AgyTransportCore.idleFor;

  // ignore_for_file: invalid_use_of_visible_for_testing_member

  @visibleForTesting
  static Duration get botIdleFor => acp.AgyTransportCore.botIdleFor;
  @visibleForTesting
  static set botIdleFor(Duration value) =>
      acp.AgyTransportCore.botIdleFor = value;

  @visibleForTesting
  static int get maxLiveProcesses => acp.AgyTransportCore.maxLiveProcesses;
  @visibleForTesting
  static set maxLiveProcesses(int value) =>
      acp.AgyTransportCore.maxLiveProcesses = value;

  @visibleForTesting
  static Duration get stallAfter => acp.AgyTransportCore.stallAfter;
  @visibleForTesting
  static set stallAfter(Duration value) =>
      acp.AgyTransportCore.stallAfter = value;

  @visibleForTesting
  static Duration get backgroundStallAfter =>
      acp.AgyTransportCore.backgroundStallAfter;
  @visibleForTesting
  static set backgroundStallAfter(Duration value) =>
      acp.AgyTransportCore.backgroundStallAfter = value;

  @visibleForTesting
  static Duration get checkEvery => acp.AgyTransportCore.checkEvery;
  @visibleForTesting
  static set checkEvery(Duration value) =>
      acp.AgyTransportCore.checkEvery = value;

  @visibleForTesting
  static Duration get cancelGrace => acp.AgyTransportCore.cancelGrace;
  @visibleForTesting
  static set cancelGrace(Duration value) =>
      acp.AgyTransportCore.cancelGrace = value;

  @visibleForTesting
  static Duration get subagentPollInterval =>
      acp.AgyTransportCore.subagentPollInterval;
  @visibleForTesting
  static set subagentPollInterval(Duration value) =>
      acp.AgyTransportCore.subagentPollInterval = value;

  @visibleForTesting
  static int get subagentIdlePollsToStop =>
      acp.AgyTransportCore.subagentIdlePollsToStop;
  @visibleForTesting
  static set subagentIdlePollsToStop(int value) =>
      acp.AgyTransportCore.subagentIdlePollsToStop = value;

  @visibleForTesting
  static int get subagentMissingPollsToStop =>
      acp.AgyTransportCore.subagentMissingPollsToStop;
  @visibleForTesting
  static set subagentMissingPollsToStop(int value) =>
      acp.AgyTransportCore.subagentMissingPollsToStop = value;

  @visibleForTesting
  static Duration get bgTaskPollInterval =>
      acp.AgyTransportCore.bgTaskPollInterval;
  @visibleForTesting
  static set bgTaskPollInterval(Duration value) =>
      acp.AgyTransportCore.bgTaskPollInterval = value;

  @visibleForTesting
  static Duration get bgBlockIdleFlushDelay =>
      acp.AgyTransportCore.bgBlockIdleFlushDelay;
  @visibleForTesting
  static set bgBlockIdleFlushDelay(Duration value) =>
      acp.AgyTransportCore.bgBlockIdleFlushDelay = value;

  @visibleForTesting
  int get activeSubagentWatchCount => _core.activeSubagentWatchCount;

  static Future<void> forget(
    String sessionId,
    String configDir, {
    acp.AgyRuntime? runtime,
  }) => acp.AgyTransportCore.forget(
    sessionId,
    configDir,
    runtime: runtime ?? AgyRuntime.local,
  );

  /// Starts an `agy acp` session for [launch].
  ///
  /// [standalonePreview] is Abyss's independent Antigravity preview: it needs
  /// [runtime], [primarySessionPolicy] and [ownership] (the core checks the
  /// latter two), takes no [protectedMcpServer], and is only text in a fixed
  /// conversation-only mode. Omitting it keeps BaoCode and the Abyss team
  /// path exactly as they are.
  static Future<AgyTransport> start(
    ClaudeLaunch launch, {
    acp.AgyRuntime? runtime,
    String? brainDir,
    acp.AgyPrimarySessionPolicy? primarySessionPolicy,
    acp.AgyPrimarySessionOwnership? ownership,
    String? protectedMcpServer,
    bool standalonePreview = false,
  }) async {
    if (primarySessionPolicy != null && runtime == null) {
      throw const acp.AgyUnavailable(
        'A protected ACP session needs an isolated runtime',
      );
    }
    // The independent preview is a distinct mode: it always needs the primary
    // binding and ownership checked by the core, an isolated runtime, and
    // never the team endpoint.
    if (standalonePreview && runtime == null) {
      throw const acp.AgyUnavailable(
        'The independent preview needs an isolated runtime',
      );
    }
    if (standalonePreview && protectedMcpServer != null) {
      throw const acp.AgyUnavailable(
        'The independent preview has no protected MCP server',
      );
    }
    final resolvedRuntime = runtime ?? AgyRuntime.local;
    final resolvedBrainDir =
        brainDir ??
        (resolvedRuntime is LocalAgyRuntime
            ? p.join(resolvedRuntime.home, 'antigravity-cli', 'brain')
            : null);
    final base = await ClaudeEnvironment.of();
    final environment = {...base, ...ClaudeEnvironment.stateDirectory(base)};
    final core = await acp.AgyTransportCore.start(
      acp.AgyLaunchOptions(
        cwd: launch.cwd,
        resume: launch.resume,
        model: launch.model,
        permissionMode: launch.permissionMode,
        effort: launch.effort,
        autocompact: launch.autocompact,
        persist: launch.persist,
        directories: launch.directories,
        folderInstructions: launch.folderInstructions,
        instructions: launch.instructions,
        ownPrompt: launch.ownPrompt,
        approvesAll: launch.approvesAll,
        sdkServers: launch.sdkServers,
        flagSettings: launch.settings,
        baseEnvironment: environment,
        brainDir: resolvedBrainDir,
        primarySessionPolicy: primarySessionPolicy,
        standalonePreview: standalonePreview,
        // Only the app's servers then, as the CLI's --strict-mcp-config.
        strictMcpConfig: launch.tools != null && !launch.userServers,
        appendedSystemPrompt: ClaudeLaunch.appendedSystemPrompt,
      ),
      runtime: resolvedRuntime,
      brainDir: resolvedBrainDir,
      ownership: ownership,
      protectedMcpServer: protectedMcpServer,
    );
    return AgyTransport._(launch, core);
  }

  /// The host conversation ID, not the ACP runtime's internal ID.
  String get hostSessionId => _core.sessionId;

  bool consumeProtectedMcpCall(
    Object? conversationId,
    String server,
    Object? tool,
    Object? arguments,
  ) => _core.consumeProtectedMcpCall(conversationId, server, tool, arguments);

  @override
  Stream<Map<String, Object?>> get messages => _core.messages;

  @override
  Future<void> get exited => _core.exited;

  @override
  void write(Map<String, Object?> message) => _core.write(message);

  @override
  void close() => _core.close();
}
