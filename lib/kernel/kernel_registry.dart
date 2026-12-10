import 'package:flutter/material.dart';

import 'agent_kernel.dart';
import 'antigravity/abyss_acp_desktop_host.dart';
import 'antigravity/abyss_acp_preview_host.dart';
import 'antigravity/abyss_acp_preview_settings.dart';
import 'claude_code/agent_task_ledger.dart';
import 'claude_code/claude_code_kernel.dart';
import 'dsh/dsh_preview.dart';
import '../remote/remote_claude.dart';

/// The kernels the user can pick from. Another kernel is an adapter and a
/// line here.
abstract final class KernelRegistry {
  static final KernelDescriptor claudeCode = KernelDescriptor(
    id: 'claude-code',
    label: 'Claude Code',
    icon: Icons.auto_awesome_rounded,
    description: 'Anthropic’s coding agent',
    create: (context) => _createClaude(context, AbyssAcpDesktopHost.production),
    catalog: const ClaudeCatalog(),
  );

  @visibleForTesting
  static ClaudeCodeKernel createClaude(
    KernelContext context, {
    required AbyssAcpDesktopHost abyssAcp,
    required Future<AgentTaskLedger> taskLedger,
  }) => _createClaude(context, abyssAcp, taskLedger: taskLedger);

  static ClaudeCodeKernel _createClaude(
    KernelContext context,
    AbyssAcpDesktopHost? abyssAcp, {
    Future<AgentTaskLedger>? taskLedger,
  }) => ClaudeCodeKernel(
    claudeCode,
    context,
    abyssAcpHost: abyssAcp,
    abyssAcpPreview: abyssAcp == null && AbyssAcpPreviewSettings.supported
        ? AbyssAcpPreviewHost.instance
        : null,
    taskLedger: taskLedger,
    // Normal transports never handle an Abyss ACP selection.
    // On the project's host: this machine, or a remote one's.
    start: startClaude,
    readHistory: readClaudeHistory,
    readHistoryPage: readClaudeHistoryPage,
    readHistoryUntil: (session, {required turns, before, required until}) =>
        readClaudeHistoryPage(
          session,
          turns: turns,
          before: before,
          until: until,
        ),
    searchEarlierHistory: searchClaudeEarlierHistory,
    readGoal: readClaudeGoal,
    forkSession: forkClaudeSession,
    usageOffBy: () => claudeUsageOffByAt(context.cwd),
    rejectTooOld: rejectTooOldClaude,
  );

  static List<KernelDescriptor> _all = [claudeCode, ?dshPreview];

  static List<KernelDescriptor> get all => _all;

  /// Replaces the kernels on offer, e.g. with mock ones under test.
  static void use(List<KernelDescriptor> kernels) => _all = kernels;
}
