/// The workflow for this conversation, independent of the kernel's mode
/// and approval settings. Values are stored by name.
enum ChatExecutionMode {
  singleSession,
  multiSession,
  taskQueue;

  static const storageKey = 'executionMode';

  static ChatExecutionMode fromStored(Object? value) =>
      values.where((mode) => mode.name == value).firstOrNull ?? singleSession;

  String get _policy => switch (this) {
    singleSession =>
      'Execution mode is back to the default (single session). The previous '
          'execution workflow no longer applies. You may still use subagents '
          'or collaboration sessions when useful.',
    multiSession =>
      'Execution mode: multi-session collaboration. First clarify the plan '
          'with the user. Once execution begins, prefer collaboration sessions '
          'to split and delegate implementation and verification. Use '
          'session_new and session_send for delegation, and session_list, '
          'session_read, and session_changes to follow and review the work. '
          'The main session owns the architecture, coordination, integration, '
          'acceptance checks, and summary rather than doing all heavy work itself.',
    taskQueue =>
      'Execution mode: task queue, for large batches. First clarify the '
          'requirements with the user and write a task document covering one '
          'or more issues. Once the document is final, present a structured '
          'ticket list with titles, goals, repository paths, and acceptance '
          'criteria. Wait for the user to explicitly confirm the proposed '
          'tickets for enqueueing before calling dispatch_enqueue in batch '
          '(or guiding them to the queue if the tool is unavailable). A '
          'document approval alone is not enqueue approval. Do not enqueue '
          'without that confirmation or execute the batch in this chat.',
  };

  String get _followUp => switch (this) {
    singleSession => '',
    multiSession =>
      'Multi-session collaboration: clarify the plan first, then prefer '
          'session_new / session_send for execution; coordinate, review, and '
          'verify in the main session.',
    taskQueue =>
      'Task queue: finalize the task document, show the ticket list, and '
          'wait for explicit user confirmation before dispatch_enqueue. '
          'Do not execute the batch in this chat.',
  };
}

/// Remembers what workflow was last sent in this run. A restored non-default
/// mode sends its full policy again on the first turn.
class ChatExecutionReminder {
  ChatExecutionMode _lastSent = ChatExecutionMode.singleSession;

  String? next(ChatExecutionMode mode) {
    final text = mode == _lastSent ? mode._followUp : mode._policy;
    _lastSent = mode;
    return text.isEmpty ? null : '<system-reminder>$text</system-reminder>';
  }
}
