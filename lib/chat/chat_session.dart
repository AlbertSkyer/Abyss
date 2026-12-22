import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../kernel/agent_kernel.dart';
import '../kernel/kernel_event.dart';
import '../kernel/kernel_registry.dart';
import '../kernel/kernel_types.dart';
import '../kernel/prompt_suggestions.dart';
import '../kernel/transcript.dart';
import '../platform/app_edition.dart';
import '../platform/native_path.dart';
import '../remote/remote_location.dart';
import '../swarm/swarm_model.dart';
import 'auto_keep_changes_setting.dart';
import 'chat_execution_mode.dart';
import 'chat_feed.dart';
import 'chat_models.dart';
import 'composer/composer_draft.dart';
import 'composer/paste_store.dart';
import 'mock_conversation.dart';
import 'open_editor.dart';
import 'reply_suggestions.dart';
import 'review/change_review.dart';
import 'review/review_store.dart';

/// Opens the review of a project's changes (see [ChangeReview.open]).
typedef ChangeReviewOpener = Future<ChangeReview?> Function(
  String root, {
  String? session,
});

/// A message submitted from the composer.
class ComposerMessage {
  const ComposerMessage({
    required this.text,
    this.mentions = const [],
    this.images = const [],
  });

  final String text;
  final List<String> mentions;
  final List<ImageAttachment> images;

  bool get isEmpty => text.trim().isEmpty && mentions.isEmpty && images.isEmpty;
}

/// Where the user writes to an agent from: told it, unseen, as that
/// changes (see [ChatSession.send]), for its replies to suit the screen
/// they are read on. Not its system prompt, which would break its cache.
enum UserPlace {
  /// The BaoCode app on their phone: replies read as chat bubbles.
  phone,

  /// The desktop app's composer.
  computer;

  /// What the agent is told when the user comes to write from here.
  String get note => switch (this) {
    phone =>
      '<system-reminder>The user is now writing to you from the BaoCode '
          'app on their phone, and reads your replies there as chat bubbles '
          'on a small screen. Reply as in a chat: plain, conversational text '
          'in short paragraphs, the outcome first. A little formatting is '
          'fine (bold, links, inline code, a short list); no headings, '
          'tables, long code blocks or wide layouts unless they ask for '
          'them. This holds until you are told they are back at their '
          'computer.</system-reminder>',
    computer =>
      '<system-reminder>The user is back at their computer, in the BaoCode '
          'desktop app: reply as you normally would there, Markdown and '
          'all.</system-reminder>',
  };

  /// What the agent is told with each message after the first from the
  /// phone: a word, that the way it replies there holds however long
  /// the conversation, whatever the model.
  static const stillOnPhone =
      '<system-reminder>Still on their phone: reply as in a chat, short, '
      'little formatting.</system-reminder>';
}

/// A choice a kernel offers (its model, its mode, the kernel itself): the
/// options, the one in effect, and how to pick another.
class KernelChoice {
  const KernelChoice({
    required this.options,
    required this.selected,
    required this.onSelected,
  });

  final List<KernelOption> options;
  final KernelOption selected;
  final ValueChanged<KernelOption> onSelected;
}

/// A setting picked beside a model, e.g. its effort (see [ModelSetting]).
class ModelSettingChoice {
  const ModelSettingChoice({
    required this.kind,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.toggle = false,
  });

  /// The kernel's setting it is; null for the app's own, shown beside them
  /// (`chat.resumeAfterLimitReset`, in the model picker).
  final KernelChoiceKind? kind;
  final List<KernelOption> options;

  /// What is in effect, or would stay so with the model picked; null
  /// while not known.
  final KernelOption? selected;

  /// Whether this setting is on or off, shown and picked as a switch: what
  /// it shows under an option is not a check but a switch, and picking it
  /// leaves the menu open (see [ComposerPicker]).
  final bool toggle;

  /// Picks the option, and the model with it.
  final ValueChanged<KernelOption> onSelected;
}

/// One agent conversation, as the UI sees it, over an [AgentKernel].
///
/// It keeps only these things:
/// - the [Transcript], the kernel's conversation as reported;
/// - which kernel runs it, and where ([KernelContext]);
/// - the review of what it changed in the project ([ChangeReview]), where
///   there is one;
/// - UI state the kernel never hears of (changes kept, what is typed and
///   not sent).
///
/// Everything else (the status row, tasks, pending changes, the question
/// waiting, the model in effect) is projected from those or read from the
/// kernel. The UI reaches what the kernel can do through the facets here,
/// null when the kernel does not declare it.
class ChatSession extends ChangeNotifier implements ChatFeed {
  ChatSession({
    KernelDescriptor? kernel,
    List<KernelDescriptor>? kernels,
    this.kernelContext = const KernelContext(),
    int historyCount = MockConversation.itemCount,
    List<FileChange> changes = const [],
    ContextUsage? usage,
    this.quietAfterText = const Duration(seconds: 5),
    ChangeReviewOpener? openReview,
    this._executionMode = ChatExecutionMode.singleSession,
  }) : kernels = kernels ?? KernelRegistry.all,
       _openReview =
           openReview ?? (reviewSupported ? ChangeReview.open : null) {
    _transcript = Transcript(
      historyCount: historyCount,
      history: historyCount > 0 ? MockConversation.itemAt : null,
      changes: changes,
      usage: usage ?? (historyCount > 0 ? MockConversation.usage : null),
      queuedInPlace: _queuedInPlace,
    );
    if (AutoKeepChangesSetting.current()) {
      _keptSeq = _transcript.lastSeq;
    }
    draft.addListener(_draftChanged);
    AutoKeepChangesSetting.changes?.addListener(_autoKeepChanged);
    _connect(kernel ?? this.kernels.first);
  }

  /// Whether its messages sent while the agent works show where they
  /// were sent ([KernelWorkspace.queuedInPlace]).
  bool get _queuedInPlace =>
      kernelContext.workspace?.call()?.queuedInPlace ?? false;

  /// Kernels this session may switch to before its first message.
  final List<KernelDescriptor> kernels;

  /// Where its kernel works, and the session it continues.
  final KernelContext kernelContext;

  /// How long the status row keeps hidden after the agent's text, with
  /// nothing new: the text is most often followed at once, by a tool or the
  /// turn's end, and the row would only flash.
  final Duration quietAfterText;

  /// What is typed in its composer and not sent, while another
  /// conversation shows.
  final ComposerDraft draft = ComposerDraft();

  ChatExecutionMode _executionMode;

  /// The workflow selected for this session, not a kernel permission mode.
  ChatExecutionMode get executionMode => _executionMode;
  set executionMode(ChatExecutionMode mode) {
    if (mode == _executionMode) return;
    _executionMode = mode;
    notifyListeners();
  }

  @override
  ({int index, ComposerDraft draft})? editing;

  List<KernelAgentMember> get agentMembers => switch (_kernel) {
    final ManagesAgentMembers kernel => kernel.agentMembers,
    _ => const [],
  };

  List<KernelAgentTask> get agentTasks => switch (_kernel) {
    final ReportsAgentTasks kernel => kernel.agentTasks,
    _ => const [],
  };

  Set<String> get deletedAgentTaskIds => switch (_kernel) {
    final ReportsAgentTasks kernel => kernel.deletedAgentTaskIds,
    _ => const {},
  };

  bool get loadingAgentTasks => switch (_kernel) {
    final ReportsAgentTasks kernel => kernel.loadingAgentTasks,
    _ => false,
  };

  String? get agentTasksError => switch (_kernel) {
    final ReportsAgentTasks kernel => kernel.agentTasksError,
    _ => null,
  };

  List<String>? agentTaskPath(KernelAgentTask task) {
    for (final entry in agentTree) {
      if (entry.depth == 0 &&
          (entry.agent.id == task.cardId || entry.agent.id == task.toolUseId)) {
        return entry.path;
      }
    }
    return null;
  }

  Future<void>? _agentTaskHistoryLoad;

  /// Reads bounded local history only; never launches a model or retries work.
  Future<void> loadAgentTaskHistory(
    KernelAgentTask task, {
    bool Function()? shouldContinue,
  }) async {
    if (_agentTaskHistoryLoad case final pending?) {
      await pending;
      return;
    }
    final reading = _loadAgentTaskHistory(task, shouldContinue);
    _agentTaskHistoryLoad = reading;
    try {
      await reading;
    } finally {
      _agentTaskHistoryLoad = null;
    }
  }

  Future<void> _loadAgentTaskHistory(
    KernelAgentTask task,
    bool Function()? shouldContinue,
  ) async {
    if (loadingHistory) {
      final ready = Completer<void>();
      void changed() {
        if (!loadingHistory && !ready.isCompleted) ready.complete();
      }

      addListener(changed);
      try {
        changed();
        await ready.future.timeout(const Duration(seconds: 15));
      } finally {
        removeListener(changed);
      }
    }
    for (
      var page = 0;
      page < 3 &&
          !_disposed &&
          (shouldContinue?.call() ?? true) &&
          agentTaskPath(task) == null &&
          hasEarlierHistory;
      page++
    ) {
      final before = prependedCount;
      await loadEarlier();
      if (prependedCount == before) {
        if (hasEarlierHistory) {
          throw StateError('History reader made no progress');
        }
        break;
      }
    }
  }

  Future<void> deleteAgentMember(String id) async {
    if (_kernel case final ManagesAgentMembers kernel) {
      await kernel.deleteAgentMember(id);
      return;
    }
    throw StateError('Team member deletion is unavailable.');
  }

  void updateAgentMember(
    String id, {
    String? name,
    String? role,
    bool? enabled,
    bool? archived,
  }) {
    if (_kernel case final ManagesAgentMembers kernel) {
      kernel.updateAgentMember(
        id,
        name: name,
        role: role,
        enabled: enabled,
        archived: archived,
      );
    }
  }

  /// The subagents opened in its view, one in the other (their ids,
  /// outermost first): shown again when the view comes back to it.
  List<String> openAgents = const [];

  /// Opens the subagent at [path] in the conversation's view; set by the
  /// view while it shows (see [openAgentPath]).
  void Function(List<String> path)? agentOpener;

  /// Subagents whose end the user has seen (their card or the task board
  /// opened): those that ended since are unread.
  final Set<String> _seenAgents = {};

  /// Opens the subagent at [path] (outermost first, its own last) in the
  /// conversation's view, if one shows, and marks it read.
  void openAgentPath(List<String> path) {
    if (path.isEmpty) return;
    // Opened, its ancestors on the way there are read too.
    for (final id in path) {
      markAgentSeen(id);
    }
    agentOpener?.call(path);
  }

  /// Whether [agent] of this run has ended since the user last looked at
  /// it. One of an earlier run (read from the kept conversation) is not
  /// unread: its end was seen then.
  bool agentUnread(AgentItem agent) {
    final id = agent.id;
    return id != null &&
        agent.status != CommandStatus.running &&
        !_seenAgents.contains(id) &&
        _liveAgentIds.contains(id);
  }

  /// The ids of the subagents of this run, their own nested ones too.
  Set<String> get _liveAgentIds => _cached(#liveAgentIds, () {
    final ids = <String>{};
    void add(AgentItem agent) {
      if (agent.id case final id?) ids.add(id);
      for (final child in agent.children) {
        if (child is AgentItem) add(child);
      }
    }

    for (final (_, item) in _transcript.liveItems) {
      if (item is AgentItem) add(item);
    }
    return ids;
  });

  /// Notes that the user looked at the subagent [id].
  void markAgentSeen(String id) {
    if (_seenAgents.add(id)) notifyListeners();
  }

  /// The subagents of its conversation, outermost first: each with the
  /// path a [SubagentFeed] takes, and how deep it is.
  List<({AgentItem agent, List<String> path, int depth})> get agentTree =>
      _cached(#agentTree, () {
        final tree = <({AgentItem agent, List<String> path, int depth})>[];
        void walk(AgentItem agent, List<String> path, int depth) {
          final id = agent.id;
          if (id == null || deletedAgentTaskIds.contains(id)) return;
          final here = [...path, id];
          tree.add((agent: agent, path: here, depth: depth));
          for (final child in agent.children) {
            if (child is AgentItem) walk(child, here, depth + 1);
          }
        }

        for (var index = 0; index < _transcript.length; index++) {
          if (_transcript.itemAt(index) case final AgentItem agent) {
            walk(agent, const [], 0);
          }
        }
        return tree;
      });

  late AgentKernel _kernel;
  StreamSubscription<KernelEvent>? _subscription;
  late Transcript _transcript;

  /// Changes reported at or below this sequence were kept.
  int _keptSeq = -1;

  /// Changes kept file by file: those to a path reported at or below its
  /// sequence.
  final Map<String, int> _keptPaths = {};

  late ChatExecutionReminder _executionReminder;

  void _connect(KernelDescriptor descriptor) {
    _executionReminder = ChatExecutionReminder();
    _kernel = descriptor.create(kernelContext);
    if ((_kernel, _openReview, kernelContext.cwd) case (
      final WatchesEdits kernel,
      _?,
      _?,
    )) {
      kernel.editWatch = _ReviewWatch(this);
    }
    _subscription = _kernel.events.listen(_apply);
  }

  void _apply(KernelEvent event) {
    if (event case SessionRenamed(:final title, :final automatic)) {
      if (!automatic || _renamed == null || _renamed!.automatic) {
        _renamed = (title: title, automatic: automatic);
      }
      notifyListeners();
      return;
    }
    if (event is KernelInfoChanged || _transcript.apply(event)) {
      if (AutoKeepChangesSetting.current()) {
        _keptSeq = _transcript.lastSeq;
        _keptPaths.clear();
      }
      _cache.clear();
      _timeQuiet();
      _reviewEvent(event);
      notifyListeners();
    }
  }

  // --- The review of its changes ----------------------------------------------

  final ChangeReviewOpener? _openReview;

  /// The review of the changes, while it opens; null when there is none.
  Future<ChangeReview?>? _reviewOpening;
  ChangeReview? _review;

  /// The review, while it holds: null before it opened, or once it failed
  /// (the changes are then those the kernel reported).
  ChangeReview? get _activeReview => switch (_review) {
    final review? when review.failure == null => review,
    _ => null,
  };

  /// Opens the review of the agent's changes, the first time.
  Future<ChangeReview?>? _startReview() {
    if (_reviewOpening case final opening?) return opening;
    final open = _openReview;
    final root = kernelContext.cwd;
    if (open == null || root == null) return null;
    return _reviewOpening = open(root, session: kernelContext.resume?.id).then((
      review,
    ) {
      if (review == null) return null;
      if (_disposed) {
        review.dispose();
        return null;
      }
      _review = review
        ..session = sessionId
        ..addListener(_reviewChanged);
      if (AutoKeepChangesSetting.current() && review.changes.isNotEmpty) {
        unawaited(review.keepAll());
      }
      notifyListeners();
      return review;
    }, onError: (Object _) => null);
  }

  void _reviewChanged() {
    if (!_disposed) notifyListeners();
  }

  void _reviewEvent(KernelEvent event) {
    final review = _review;
    if (review == null) return;
    review.session = sessionId;
    switch (event) {
      case TurnEnded():
        unawaited(review.look());
      case FileEdited(:final change, :final original):
        review.report(change, original: original);
      default:
    }
  }

  Timer? _quietTimer;
  bool _quiet = false;

  /// Times the quiet after the agent's text, anew on every change.
  void _timeQuiet() {
    _quietTimer?.cancel();
    _quiet = false;
    if (!isStreaming || _last is! AssistantTextItem) return;
    _quietTimer = Timer(quietAfterText, () {
      _quiet = true;
      notifyListeners();
    });
  }

  ChatItem? get _last => _transcript.length == 0
      ? null
      : _transcript.itemAt(_transcript.length - 1);

  // --- The kernel -------------------------------------------------------------

  KernelDescriptor get kernel => _kernel.descriptor;

  KernelHealth get health => switch (healthAs) {
    final healthAs? => healthAs(_kernel.health),
    null => _kernel.health,
  };

  /// What its kernel's health shows as, where more is known than the
  /// kernel does: the welcome demo plays on no model, and tells the user
  /// they have none all the same.
  KernelHealth Function(KernelHealth health)? healthAs;

  /// Whether the conversation it continues is still being read.
  bool get loadingHistory => switch (_kernel) {
    LoadsHistory(:final loadingHistory) => loadingHistory,
    _ => false,
  };

  /// Whether there is more of that conversation before what was read.
  bool get hasEarlierHistory => switch (_kernel) {
    LoadsHistory(:final hasEarlierHistory) => hasEarlierHistory,
    _ => false,
  };

  /// How many items were put before the others by [loadEarlier] so far: the
  /// indexes of those there were moved by as many.
  int get prependedCount => _transcript.prepended;

  /// Whether that is being read.
  bool get loadingEarlier => switch (_kernel) {
    LoadsHistory(:final loadingEarlier) => loadingEarlier,
    _ => false,
  };

  /// Reads some more of the conversation, before what was.
  Future<void> loadEarlier() => switch (_kernel) {
    final LoadsHistory kernel => kernel.loadEarlier(),
    _ => Future.value(),
  };

  /// Searches unloaded earlier turns for [pattern] via the session's turn
  /// index. Returns matching turns oldest first, or empty when unavailable.
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) => switch (_kernel) {
    final LoadsHistory kernel => kernel.searchEarlier(pattern),
    _ => Future.value(const []),
  };

  /// Loads earlier history back at least through the turn starting at
  /// [promptUuid].
  Future<void> loadUntil(String promptUuid) => switch (_kernel) {
    final LoadsHistory kernel => kernel.loadUntil(promptUuid),
    _ => Future.value(),
  };

  /// The id the kernel keeps this conversation under, once known.
  String? get sessionId => _kernel.sessionId;

  /// Completes once the kernel has stopped, after [dispose].
  Future<void> get stopped => _kernel.stopped;

  /// Tries the kernel again after it failed.
  void restart() => _kernel.restart();

  int _views = 0;

  /// A view shows the conversation: the kernel gets ready.
  void attach() {
    _views++;
    _kernel.prepare();
    _startReview();
  }

  /// A view no longer shows it. Abyss retains the opened conversation until
  /// disposal: closing or moving its display must not restart its CLI.
  /// BaoCode releases an idle kernel when its last view goes away.
  void detach() {
    _views--;
    scheduleMicrotask(() {
      if (_views == 0 && !_disposed && !AppEdition.isAbyss) {
        _kernel.release();
      }
    });
  }

  /// Once the conversation has started, its kernel stays: kernels cannot
  /// read each other's sessions.
  bool get kernelLocked =>
      _transcript.length > 0 || kernelContext.resume != null;

  late final List<KernelOption> _kernelOptions = [
    for (final descriptor in kernels) descriptor.option,
  ];

  /// Null once locked, or with nothing to choose from.
  KernelChoice? get kernelChoice {
    if (kernelLocked || kernels.length < 2) return null;
    return KernelChoice(
      options: _kernelOptions,
      selected: _kernelOptions[kernels.indexOf(kernel)],
      onSelected: (option) =>
          setKernel(kernels.firstWhere((k) => k.id == option.id)),
    );
  }

  void setKernel(KernelDescriptor descriptor) {
    if (kernelLocked || descriptor.id == kernel.id) return;
    unawaited(_subscription?.cancel());
    _kernel.dispose();
    _transcript = Transcript(
      changes: [for (final edit in _transcript.edits) edit.change],
      queuedInPlace: _queuedInPlace,
    );
    _connect(descriptor);
    notifyListeners();
  }

  // --- Facets: what the kernel declares ------------------------------------------

  KernelChoiceSource? _modelChoiceSource;
  List<KernelOption>? _modelChoiceOptions;
  String? _modelChoiceSelectedId;
  KernelChoice? _modelChoice;

  KernelChoice? get models {
    final source = switch (_kernel) {
      final SelectsModel kernel => kernel.model,
      _ => null,
    };
    if (source == null) return null;
    final options = source.options;
    if (options.isEmpty) {
      _modelChoiceSource = null;
      _modelChoiceOptions = null;
      _modelChoiceSelectedId = null;
      _modelChoice = null;
      return null;
    }
    final selectedId = source.selected;
    if (identical(source, _modelChoiceSource) &&
        identical(options, _modelChoiceOptions) &&
        selectedId == _modelChoiceSelectedId) {
      return _modelChoice;
    }
    final choice = _choiceFor(source, options, selectedId);
    _modelChoiceSource = source;
    _modelChoiceOptions = options;
    _modelChoiceSelectedId = selectedId;
    return _modelChoice = choice;
  }

  /// Whether picking [model] (one of [models]' options) restarts the
  /// conversation's agent on another upstream.
  bool switchRestarts(String model) => switch (_kernel) {
    final ConfirmsModelSwitch kernel => kernel.switchRestarts(model),
    _ => false,
  };

  /// The model answering in place of the one picked ([models]' selected),
  /// by name, since its safeguards flagged a message; null while the
  /// picked one answers.
  String? get fallbackModel => switch (_kernel) {
    final ReportsModelFallback kernel => kernel.fallbackModel,
    _ => null,
  };

  /// Back to the model picked, from [fallbackModel].
  void endModelFallback() {
    if (_kernel case final ReportsModelFallback kernel) kernel.endFallback();
  }

  KernelChoice? get modes => kernelContext.chatOnly
      ? null
      : switch (_kernel) {
          final SelectsMode kernel => _choice(kernel.mode),
          _ => null,
        };

  KernelChoice? get permissions => kernelContext.chatOnly
      ? null
      : switch (_kernel) {
          final SelectsPermission kernel => _choice(kernel.permission),
          _ => null,
        };

  /// The settings that go with [model] (one of [models]' options), in
  /// the order they are picked in: only those with a choice to make.
  List<ModelSettingChoice> modelSettings(String model) => [
    for (final (kind, setting) in _modelSettings)
      if (setting.optionsFor(model) case final options when options.isNotEmpty)
        ModelSettingChoice(
          kind: kind,
          options: options,
          // Another model's own, not the one in use's.
          selected: options
              .where((o) => o.id == setting.selectedFor(model))
              .firstOrNull,
          toggle: setting.toggle,
          onSelected: (option) => setting.select(model, option.id),
        ),
  ];

  List<(KernelChoiceKind, ModelSetting)> get _modelSettings => [
    if (_kernel case final SelectsContextSize kernel)
      (KernelChoiceKind.context, kernel.contextSize),
    if (_kernel case final SelectsEffort kernel)
      (KernelChoiceKind.effort, kernel.effort),
    if (_kernel case final SelectsFast kernel)
      (KernelChoiceKind.fast, kernel.fast),
  ];

  /// Persisted execution core identity (`cli` / `builtin`), when reported.
  String? get executionCore => switch (_kernel) {
    final ReportsExecutionCore kernel => kernel.executionCore,
    _ => null,
  };

  /// Human-readable label for the active execution core, when reported.
  String? get executionCoreLabel => switch (_kernel) {
    final ReportsExecutionCore kernel => kernel.executionCoreLabel,
    _ => null,
  };

  /// The choice [kind] as it stands, e.g. for a new agent to start with.
  String? selected(KernelChoiceKind kind) => switch (kind) {
    KernelChoiceKind.model => models?.selected.id,
    KernelChoiceKind.mode => modes?.selected.id,
    KernelChoiceKind.permission => permissions?.selected.id,
    KernelChoiceKind.effort ||
    KernelChoiceKind.context ||
    KernelChoiceKind.fast =>
      _modelSettings
          .where((setting) => setting.$1 == kind)
          .firstOrNull
          ?.$2
          .selected,
  };

  KernelChoice? _choice(KernelChoiceSource source) {
    final options = source.options;
    if (options.isEmpty) return null;
    return _choiceFor(source, options, source.selected);
  }

  KernelChoice _choiceFor(
    KernelChoiceSource source,
    List<KernelOption> options,
    String? selectedId,
  ) => KernelChoice(
    options: options,
    selected: options.firstWhere(
      (option) => option.id == selectedId,
      orElse: () => options.first,
    ),
    onSelected: (option) => source.select(option.id),
  );

  List<KernelCommand> get commands => switch (_kernel) {
    final ProvidesCommands kernel => kernel.commands,
    _ => const [],
  };

  /// Files matching an `@` query; null when the kernel does not look.
  Future<List<FileSuggestion>> Function(String query)? get suggestFiles =>
      switch (_kernel) {
        final SuggestsFiles kernel => kernel.suggestFiles,
        _ => null,
      };

  ContextUsage? get context => switch (_kernel) {
    final ReportsContext kernel =>
      _transcript.usage ?? ContextUsage(window: kernel.contextWindow, used: 0),
    _ => null,
  };

  /// Cost and account limits; null when the kernel does not report them.
  UsageStats? get stats => switch (_kernel) {
    final ReportsUsage kernel =>
      _transcript.stats ??
          UsageStats(
            limits: kernel.accountLimits,
            account: kernel.usageAccount,
          ),
    _ => null,
  };

  /// Asks for the account's limits now (see [ReportsUsage.refreshUsage]);
  /// done once they came.
  Future<void> refreshUsage({bool force = false}) async {
    if (_kernel case final ReportsUsage kernel) {
      await kernel.refreshUsage(force: force);
    }
  }

  /// When the usage limit the agent stopped at resets (see
  /// [ReportsUsageLimit]); null with none hit, and while a turn runs.
  DateTime? get usageLimitResetsAt => switch (_kernel) {
    ReportsUsageLimit(:final usageLimitResetsAt) when !isStreaming =>
      usageLimitResetsAt,
    _ => null,
  };

  /// Whether the next message is held to the account's usage limit: not
  /// once on another provider's model.
  bool get usageLimitApplies => switch (_kernel) {
    ReportsUsageLimit(:final usageLimitApplies) => usageLimitApplies,
    _ => true,
  };

  /// Whether an agent on [model] can go on by itself once the usage limit
  /// it stopped at resets: on the account's own plan, or ChatGPT accounts,
  /// which say when.
  bool continuesAfterLimit(String model) => switch (_kernel) {
    final ReportsUsageLimit kernel => kernel.usageLimitAppliesTo(model),
    _ => false,
  };

  bool get acceptsImages => _kernel is AcceptsImages;

  /// What the agent suggests the user send next, at the end of its last
  /// turn (see [ReplySuggestions]): offered while it waits for them, if
  /// they have them on.
  List<String> get replySuggestions {
    if (isStreaming ||
        pendingInteraction != null ||
        !PromptSuggestions.current()) {
      return const [];
    }
    return _lastSuggestions;
  }

  /// The suggestions of the agent's last reply in the current turn: none
  /// once the user has written since. Falls back across earlier text items in
  /// the same turn if the agent appended a trailing note after writing them.
  List<String> get _lastSuggestions {
    for (var i = _transcript.length - 1; i >= 0; i--) {
      switch (_transcript.itemAt(i)) {
        case UserMessageItem():
          return const [];
        case final AssistantTextItem text:
          if (text.suggestions.isNotEmpty) return text.suggestions;
        default:
      }
    }
    return const [];
  }

  /// The kernel's MCP servers; null when it has none to manage, empty
  /// until first reported.
  List<McpServer>? get mcpServers => switch (_kernel) {
    final ManagesMcpServers kernel => kernel.mcpServers ?? const [],
    _ => null,
  };

  void refreshMcpServers() {
    if (_kernel case final ManagesMcpServers kernel) kernel.refreshMcpServers();
  }

  void setMcpServerEnabled(McpServer server, bool enabled) {
    if (_kernel case final ManagesMcpServers kernel) {
      kernel.setMcpServerEnabled(server.name, enabled);
    }
  }

  void reconnectMcpServer(McpServer server) {
    if (_kernel case final ManagesMcpServers kernel) {
      kernel.reconnectMcpServer(server.name);
    }
  }

  /// Starts signing in to [server]: the page to open for the user, if any.
  Future<Uri?> authenticateMcpServer(McpServer server) async =>
      switch (_kernel) {
        final ManagesMcpServers kernel => kernel.authenticateMcpServer(
          server.name,
        ),
        _ => null,
      };

  @override
  bool get canEditMessages => _kernel is RewindsConversation;

  /// Messages can be sent while the agent works.
  bool get canQueue => _kernel is QueuesMessages;

  bool get canRename => _kernel is RenamesSession;

  /// Whether the conversation can be copied into a new one (see [fork]).
  bool get canFork => switch (_kernel) {
    final ForksConversation kernel => kernel.canFork,
    _ => false,
  };

  /// Copies the conversation into a new session titled [title] (see
  /// [ForksConversation.fork]): all of it but a turn under way, or up to
  /// the user's message [before] (by its id) when given; null when it
  /// could not.
  Future<SessionRecord?> fork({required String title, String? before}) async {
    if (_kernel case final ForksConversation kernel when kernel.canFork) {
      before ??= switch (_transcript.activeTurn) {
        final turn? when _transcript.indexOf(turn) != null => turn,
        _ => null,
      };
      return kernel.fork(before: before, title: title);
    }
    return null;
  }

  /// Where a fork from the end of the turn item [index] ends (see [fork]):
  /// before the user's next message, by its id, or at the end (null) when
  /// none follows. Null where it cannot be forked there: one that cannot
  /// be forked at all, or a next message of an earlier history read whole,
  /// which has no id.
  ({String? before})? forkCutAfter(int index) {
    if (!canFork) return null;
    for (var i = index + 1; i < _transcript.length; i++) {
      if (_transcript.itemAt(i) is! UserMessageItem) continue;
      return switch (_transcript.idAt(i)) {
        final id? => (before: id),
        null => null,
      };
    }
    return (before: null);
  }

  /// The id of the last item a fork made now would hold (see [fork]): all
  /// of it but a turn under way. Null with nothing before that, or where
  /// that item has no id of its own.
  String? get forkEndsAt {
    final at = switch (_transcript.activeTurn) {
      final turn? => _transcript.indexOf(turn) ?? _transcript.length,
      null => _transcript.length,
    };
    return at == 0 ? null : _transcript.idAt(at - 1);
  }

  /// The id of the item at [index], as its kernel gave it; null for one
  /// of an earlier history read whole (see [Transcript.history]).
  String? itemIdAt(int index) =>
      index < _transcript.length ? _transcript.idAt(index) : null;

  // --- Projections ------------------------------------------------------------

  @override
  bool get isStreaming => _transcript.activeTurn != null;

  @override
  bool get isUnprompted => _transcript.activeTurnUnprompted;

  /// Whether the composer may send now.
  bool get canSend => !isStreaming || canQueue;

  InteractionRequest? get pendingInteraction => _transcript.pendingInteraction;

  /// The plan the agent last wrote this run, and the sequence it was
  /// reported at: higher each time it writes it again.
  ({String path, int seq})? get plan => _transcript.plan;

  /// The session's Antigravity native swarm snapshot, if any.
  SwarmSnapshot? get swarm => _swarmOverride ?? _transcript.swarm;

  /// Sequence when the swarm first appeared, for opening the Swarm panel once.
  int get swarmSeq => _swarmOverrideSeq ?? _transcript.swarmSeq;

  SwarmSnapshot? _swarmOverride;
  int? _swarmOverrideSeq;

  /// Sets a mock or synthetic swarm snapshot (for widget & screenshot tests).
  @visibleForTesting
  void setSwarmForTest(SwarmSnapshot? snapshot) {
    _swarmOverride = snapshot;
    _swarmOverrideSeq = snapshot == null ? null : (_swarmOverrideSeq ?? 0) + 1;
    notifyListeners();
  }

  /// The plan put to the user for them to start (see [startPlan]): the
  /// last round's, until a message is sent after it.
  PlanItem? get awaitingPlan {
    if (_kernel is! StartsPlans) return null;
    // Looked up once a change: asked on each, as the turn streams.
    final key = (_transcript, _transcript.version, _transcript.length);
    if (_awaitingPlan case (final at, final plan) when at == key) return plan;
    PlanItem? found;
    for (var i = _transcript.length - 1; i >= 0; i--) {
      final item = _transcript.itemAt(i);
      if (item is UserMessageItem) break;
      if (item is PlanItem) {
        if (item.status == PlanStatus.awaiting) found = item;
        break;
      }
    }
    _awaitingPlan = (key, found);
    return found;
  }

  ((Transcript, int, int), PlanItem?)? _awaitingPlan;

  /// Whether the plan awaiting can be started now: not while the turn
  /// that put it is still under way.
  bool get canStartPlan => awaitingPlan != null && !isStreaming;

  /// Starts the plan awaiting: out of planning, into building with the
  /// approvals and the model picked, [text] sent to say so.
  void startPlan(String text) {
    if (!canStartPlan) return;
    (_kernel as StartsPlans).startBuilding();
    send(ComposerMessage(text: text));
  }

  /// Sequence of the last turn to end, to tell whether it was seen.
  int get lastTurnEndSeq => _transcript.lastTurnEndSeq;

  /// What the agent said last, if it said anything after the last message
  /// sent (this run, or in the history read).
  String? get lastReply {
    for (var i = _transcript.length - 1; i >= 0; i--) {
      switch (_transcript.itemAt(i)) {
        case UserMessageItem():
          return null;
        case AssistantTextItem(:final text) when text.trim().isNotEmpty:
          return text;
        default:
      }
    }
    return null;
  }

  /// All the agent said in its last turn, its texts in order, as the next
  /// message answers it; null for nothing said since the last message sent.
  String? get lastTurnReply {
    final texts = <String>[];
    for (var i = _transcript.length - 1; i >= 0; i--) {
      final item = _transcript.itemAt(i);
      if (item is UserMessageItem) break;
      if (item is AssistantTextItem && item.text.trim().isNotEmpty) {
        texts.add(item.text.trim());
      }
    }
    return texts.isEmpty ? null : texts.reversed.join('\n\n');
  }

  /// Whether the last turn to end was stopped rather than done.
  bool get lastTurnInterrupted => _transcript.lastTurnInterrupted;

  /// Whether the last turn to end was one the agent took up on its own,
  /// e.g. about a background subagent's report.
  bool get lastTurnUnprompted => _transcript.lastTurnUnprompted;

  /// The history, and a status row at its end while a turn runs: the agent
  /// is live. Hidden (but there, to come and go smoothly) where something
  /// else says so, or it would only flash.
  @override
  int get itemCount => _transcript.length + (isStreaming ? 1 : 0);

  @override
  ChatItem itemAt(int index) {
    if (index < _transcript.length) return _transcript.itemAt(index);
    // Waiting on its model unless its kernel says otherwise.
    final output = _transcript.output;
    return switch (_transcript.activity?.kind) {
      KernelActivityKind.compacting => LiveStatusItem(
        'Compacting conversation',
        visible: _statusVisible,
        output: output,
        startedAt: _transcript.turnStartedAt,
      ),
      _ => LiveStatusItem(
        'Planning next move',
        whimsical: true,
        visible: _statusVisible,
        output: output,
        startedAt: _transcript.turnStartedAt,
        cue: MusingCue.after(_last),
      ),
    };
  }

  /// Not while the agent waits on the user; nor after a thought under way,
  /// which says so itself; nor after its text, unless all has been quiet
  /// for [quietAfterText].
  bool get _statusVisible {
    if (pendingInteraction != null) return false;
    return switch (_last) {
      ThinkingItem() => !_transcript.isStreamingAt(_transcript.length - 1),
      AssistantTextItem() => _quiet,
      _ => true,
    };
  }

  /// Tasks running beside the conversation, gone once they end (their
  /// outcome stays on their step); null when the kernel runs none.
  List<KernelTask>? get tasks {
    if (_kernel is! RunsBackgroundTasks) return null;
    return _cached(
      #tasks,
      () => [
        for (final task in _transcript.tasks)
          if (task.background && task.status == CommandStatus.running) task,
      ],
    );
  }

  /// Background commands, including completed ones for their output tabs
  /// (until cleared, [clearTasks]).
  List<KernelTask> get terminalTasks => _cached(
    #terminalTasks,
    () => [
      for (final task in _transcript.tasks)
        if (task.background &&
            task.kind == KernelTaskKind.command &&
            !_clearedTasks.contains(task.id))
          task,
    ],
  );

  /// The background commands ended and cleared from [terminalTasks], by id.
  final Set<String> _clearedTasks = {};

  void stopTask(KernelTask task) {
    if (!canStopTask(task)) return;
    if (_kernel case final RunsBackgroundTasks kernel) kernel.stopTask(task.id);
  }

  /// The live task whose original or latest retry tool call owns this
  /// card. A historical transcript is not silently turned into a new run.
  KernelTask? taskOfAgent(List<String> path) {
    if (path.isEmpty || _kernel is! RunsBackgroundTasks) return null;
    final id = path.last;
    return _transcript.tasks
        .where(
          (task) =>
              task.kind == KernelTaskKind.agent &&
              task.toolUseId == id &&
              task.status != CommandStatus.running &&
              task.status != CommandStatus.interrupted &&
              (_kernel as RunsBackgroundTasks).canRetryTask(task.id),
        )
        .firstOrNull;
  }

  /// Models a user may choose when retrying: its pool and the session's
  /// current model. Only these configured upstreams are offered, never an
  /// invented snapshot or a model that merely appeared in a report.
  List<String> get retryModels => switch (_kernel) {
    final RunsBackgroundTasks kernel => kernel.retryModels,
    _ => const [],
  };

  Future<String> retryTask(KernelTask task, String model) async {
    if (_kernel case final RunsBackgroundTasks kernel) {
      return kernel.retryTask(task.id, model);
    }
    return 'Retry is unavailable for this session.';
  }

  /// Takes [tasks] that have ended (done, failed, stopped) off
  /// [terminalTasks]: those running stay.
  void clearTasks(Iterable<KernelTask> tasks) {
    var cleared = false;
    for (final task in tasks) {
      if (task.status == CommandStatus.running) continue;
      cleared |= _clearedTasks.add(task.id);
    }
    if (!cleared) return;
    _cache.remove(#terminalTasks);
    notifyListeners();
  }

  /// Moves what the item at [index] runs (a command, a subagent) to the
  /// background, so the turn goes on; null unless the kernel reports it
  /// running in the foreground.
  @override
  VoidCallback? moveToBackgroundAt(int index) => index < _transcript.length
      ? moveToBackgroundOf(_transcript.idAt(index))
      : null;

  /// As [moveToBackgroundAt], for what the tool call [id] runs, wherever it
  /// shows (e.g. in a subagent).
  VoidCallback? moveToBackgroundOf(String? id) {
    if ((_kernel, _runningTask(id)) case (
      final RunsBackgroundTasks kernel,
      KernelTask(background: false),
    )) {
      return () => kernel.moveToBackground(id!);
    }
    return null;
  }

  /// The subagent [task] runs, wherever it shows: in the conversation
  /// itself or in another subagent's (one a subagent started). With the ids
  /// of those leading to it, outermost first and its own last: the path a
  /// [SubagentFeed] takes.
  ///
  /// Found by the tool call that started it; where the kernel did not say
  /// which, by its description, among those still running.
  ({AgentItem agent, List<String> path})? agentOf(KernelTask task) {
    final id = task.toolUseId;
    bool matches(AgentItem agent) => id != null
        ? agent.id == id
        : agent.status == CommandStatus.running &&
              agent.description == task.description;
    ({AgentItem agent, List<String> path})? within(
      AgentItem agent,
      List<String> path,
    ) {
      final own = agent.id;
      if (own == null) return null;
      final here = [...path, own];
      if (matches(agent)) return (agent: agent, path: here);
      for (final child in agent.children.reversed) {
        if (child is AgentItem) {
          if (within(child, here) case final found?) return found;
        }
      }
      return null;
    }

    if (id == null && task.kind != KernelTaskKind.agent) return null;
    for (var index = _transcript.length - 1; index >= 0; index--) {
      if (_transcript.itemAt(index) case final AgentItem agent) {
        if (within(agent, const []) case final found?) return found;
      }
    }
    return null;
  }

  /// The command the tool call [id] ran, in the conversation itself: what a
  /// background command's task does.
  String? commandOf(String? id) {
    final index = id == null ? null : _transcript.indexOf(id);
    if (index == null) return null;
    return switch (_transcript.itemAt(index)) {
      TerminalItem(:final command) when command.isNotEmpty => command,
      _ => null,
    };
  }

  /// Stops the subagent at [index]; null unless it runs as a task.
  @override
  VoidCallback? stopAt(int index) =>
      index < _transcript.length ? stopOf(_transcript.idAt(index)) : null;

  /// Stops what the tool call [id] runs, e.g. a subagent; null unless it
  /// runs as a task the kernel can stop.
  VoidCallback? stopOf(String? id) => switch (_runningTask(id)) {
    final task? when _kernel is RunsBackgroundTasks && canStopTask(task) =>
      () => stopTask(task),
    _ => null,
  };

  /// Whether [task] can be stopped directly by the user from the UI.
  bool canStopTask(KernelTask task) => task.stoppable;

  KernelTask? _runningTask(String? toolUseId) => toolUseId == null
      ? null
      : _transcript.tasks
            .where(
              (task) =>
                  task.toolUseId == toolUseId &&
                  task.status == CommandStatus.running &&
                  !task.readOnly,
            )
            .firstOrNull;

  /// The goal the agent works toward (`/goal`), if any: just met, it is
  /// still here, met, until [dismissGoal].
  KernelGoal? get goal => switch (_transcript.goal) {
    final goal? when !identical(goal, _dismissedGoal) => goal,
    _ => null,
  };
  KernelGoal? _dismissedGoal;

  /// Hides the [goal] there is; a new one shows again.
  void dismissGoal() {
    if (goal == null) return;
    _dismissedGoal = _transcript.goal;
    notifyListeners();
  }

  /// Sets [condition] as the goal, in place of any there is, and sets the
  /// agent to work toward it. At once: Claude Code takes up `/goal` only
  /// between turns.
  void setGoal(String condition) =>
      send(ComposerMessage(text: '/goal ${condition.trim()}'), now: true);

  /// Clears the goal there is, at once.
  void clearGoal() =>
      send(const ComposerMessage(text: '/goal clear'), now: true);

  /// The project's directory, which [fileChanges]' paths are in (on its
  /// host, for a remote one).
  String? get root =>
      _activeReview?.root ??
      switch (kernelContext.cwd) {
        final cwd? => RemoteLocation.pathOf(cwd),
        null => null,
      };

  /// Files changed and neither kept nor undone, one entry per file, with
  /// absolute paths where the project is known: as the review of the
  /// project has them, else as the kernel reported them.
  List<FileChange> get fileChanges {
    if (_activeReview case final review?) return review.changes;
    return _cached(#fileChanges, () {
      final byPath = <String, FileChange>{};
      for (final (seq: _, :change, turnId: _) in _pendingEdits) {
        final path = _absolute(change.path);
        final before = byPath[path];
        byPath[path] = FileChange(
          path: path,
          added: (before?.added ?? 0) + change.added,
          removed: (before?.removed ?? 0) + change.removed,
        );
      }
      return byPath.values.toList();
    });
  }

  /// The files changed and neither kept nor undone, each with the turn
  /// that changed it (its id) and what that turn was asked, in the order
  /// they were changed: what the IDE's changelists of turns are made of.
  List<({String turn, String request, String path})> get turnEdits =>
      _cached(#turnEdits, () {
        return [
          for (final (seq: _, :change, :turnId) in _pendingEdits)
            if (turnId != null)
              (
                turn: turnId,
                request: _transcript.turnMessage(turnId)?.text ?? '',
                path: _absolute(change.path),
              ),
        ];
      });

  /// The files the agent read or changed (or was given: a picture a tool
  /// returned, saved), absolute: what its text may link to outside the
  /// project, and where a file it names by a path gone wrong (relative to
  /// some other folder) may be.
  ///
  /// The same list while they stay the same, as the reply streams: what
  /// looks a path up in it indexes each list once (FileOpenScope).
  List<String> get filesSeen => _cached(#filesSeen, () {
    final files = {
      for (var i = 0; i < _transcript.length; i++)
        if (_transcript.itemAt(i) case ToolCallItem(
          :final path,
          :final imageFiles,
        )) ...[
          if (path != null && path.isNotEmpty) _absolute(path),
          // The pictures the CLI saved for it: the agent may link them.
          for (final file in imageFiles) _absolute(file),
        ],
      for (final edit in _transcript.edits) _absolute(edit.change.path),
    }.toList();
    if (listEquals(files, _filesSeen)) return _filesSeen;
    return _filesSeen = files;
  });
  List<String> _filesSeen = const [];

  /// [path] absolute, on the project's host (a remote project's paths are
  /// its host's).
  /// How the project's paths are spelled: its host's way (POSIX) for a
  /// remote one, this machine's otherwise.
  p.Context get paths => switch (kernelContext.cwd) {
    final cwd? => RemoteLocation.pathsOf(cwd),
    null => p.context,
  };

  String _absolute(String path) {
    final cwd = kernelContext.cwd;
    if (cwd == null) return path;
    final paths = RemoteLocation.pathsOf(cwd);
    path = nativePath(path, paths);
    return paths.normalize(
      paths.isAbsolute(path)
          ? path
          : paths.join(RemoteLocation.pathOf(cwd), path),
    );
  }

  Iterable<({int seq, FileChange change, String? turnId})> get _pendingEdits {
    final settled = math.max(_keptSeq, _transcript.revertedSeq);
    return _transcript.edits.where(
      (edit) =>
          edit.seq > settled &&
          edit.seq > (_keptPaths[_absolute(edit.change.path)] ?? -1),
    );
  }

  void _autoKeepChanged() {
    if (_disposed || !AutoKeepChangesSetting.current()) return;
    keepAllChanges();
  }

  void keepAllChanges() {
    _keptSeq = _transcript.lastSeq;
    _keptPaths.clear();
    if (_activeReview case final review?) unawaited(review.keepAll());
    _cache.clear();
    notifyListeners();
  }

  /// Keeps all current changes and enables [AutoKeepChangesSetting] so future
  /// edits are accepted automatically without holding them for review.
  void keepAllChangesPermanently() {
    keepAllChanges();
    AutoKeepChangesSetting.write?.call(true);
  }

  /// Keeps the changes to [changes]' files: they are no longer listed.
  void keepChanges(List<FileChange> changes) {
    if (_activeReview case final review?) {
      unawaited(review.keep([for (final change in changes) change.path]));
      return;
    }
    for (final change in changes) {
      _keptPaths[change.path] = _transcript.lastSeq;
    }
    _cache.clear();
    notifyListeners();
  }

  /// Puts the pending changes back; null when there is no way to.
  VoidCallback? get undoAllChanges {
    if (_activeReview case final review?) {
      if (!review.changes.any((change) => change.tracked)) return null;
      return () => unawaited(review.undoAll());
    }
    if ((_kernel, _pendingEdits.firstOrNull?.turnId) case (
      final RevertsChanges kernel,
      final since?,
    )) {
      return () => kernel.revertChanges(sinceTurn: since);
    }
    return null;
  }

  /// Puts [changes]' files back; null when files cannot be undone one by
  /// one (no review of the project).
  ValueChanged<List<FileChange>>? get undoChanges => switch (_activeReview) {
    final review? => (changes) => unawaited(
      review.undo([for (final change in changes) change.path]),
    ),
    null => null,
  };

  /// Reads the text of [change]'s file before the agent changed it, for a
  /// diff; null when it is not known.
  Future<String> Function()? originalOf(FileChange change) =>
      _activeReview?.original(change.path);

  /// The review of the agent's changes while it holds (the editor keeps
  /// and undoes them part by part with it); null without one.
  ChangeReview? get changeReview => _activeReview;

  final Map<Symbol, Object> _cache = {};
  int _cacheVersion = -1;

  /// The number of the last image in the conversation (0 before any): a
  /// new one is numbered on from it, as Claude Code numbers what is pasted.
  /// Counts what its messages say (`[Image #3]`) too, as Claude Code does.
  int get lastImageNumber => _cached(#lastImageNumber, () {
    var last = 0;
    for (var i = 0; i < _transcript.length; i++) {
      if (_transcript.itemAt(i) case UserMessageItem(
        :final text,
        :final images,
      )) {
        for (final image in images) {
          last = math.max(last, image.number ?? 0);
        }
        for (final match in imageReferencePattern.allMatches(text)) {
          last = math.max(last, int.parse(match[1]!));
        }
      }
    }
    return last;
  });

  T _cached<T extends Object>(Symbol key, T Function() compute) {
    if (_cacheVersion != _transcript.version) {
      _cache.clear();
      _cacheVersion = _transcript.version;
    }
    return _cache.putIfAbsent(key, compute) as T;
  }

  // --- Commands ---------------------------------------------------------------

  /// The file the agent was last told is open, once told (see
  /// [_editorNotes]).
  OpenEditor? _toldEditor;
  bool _toldOfEditor = false;

  /// Where the user was last said to write from, once said (see
  /// [_placeNotes]).
  UserPlace? _toldPlace;

  /// What the agent is told of where the user writes [from]: on the phone
  /// still, a word ([UserPlace.stillOnPhone]); at the computer still,
  /// nothing, nor of the computer before any other (as its system prompt
  /// has it); nothing for a message the app sent.
  List<String> _placeNotes(UserPlace? from) {
    if (from == UserPlace.phone && _toldPlace == UserPlace.phone) {
      return const [UserPlace.stillOnPhone];
    }
    if (from == null || from == _toldPlace) return const [];
    final before = _toldPlace;
    _toldPlace = from;
    if (before == null && from == UserPlace.computer) return const [];
    return [from.note];
  }

  /// Whether the agent was last told to suggest replies, once told this
  /// run (see [_suggestionNotes]).
  bool? _toldToSuggest;

  /// What the agent is told of suggesting what the user sends next, as
  /// they have it on or off ([ReplySuggestions.notes]): with what the user
  /// writes, not what the app or another agent sends.
  List<String> _suggestionNotes() {
    final wanted = PromptSuggestions.current();
    final notes = ReplySuggestions.notes(
      wanted: wanted,
      told: _toldToSuggest,
      suggested: _toldToSuggest == null && _lastSuggestions.isNotEmpty,
    );
    if (notes.isNotEmpty) _toldToSuggest = wanted;
    return notes;
  }

  /// What the agent is told of [editor], the file open beside the chat now:
  /// nothing where it was told so already, nor of no file before any.
  List<String> _editorNotes(OpenEditor? editor) {
    if (_toldOfEditor ? editor == _toldEditor : editor == null) {
      return const [];
    }
    _toldOfEditor = true;
    _toldEditor = editor;
    return [editor?.note ?? OpenEditor.closedNote];
  }

  /// Sends [message]; [now], taken up at once, the turn running stopped
  /// for it (rather than queued behind it). With a plan awaiting (see
  /// [awaitingPlan]), it says what should change in it.
  ///
  /// [editor] gives the file open in the editor beside the chat, where
  /// there is one; the agent is told of it as it changes. [from], where
  /// the user wrote it (null for what the app sends): the agent is told as
  /// that changes ([UserPlace]). [notes] go to the agent with it, not
  /// shown (each a `<system-reminder>`).
  String? send(
    ComposerMessage message, {
    bool now = false,
    OpenEditor? Function()? editor,
    UserPlace? from,
    List<String> notes = const [],
  }) {
    if (message.isEmpty || !canSend) return null;
    int? targetIndex;
    final isAgentMessage = message.text.trimLeft().startsWith('<agent-message');
    if (!isAgentMessage && _editBeforeIds != null) {
      final before = _editBeforeIds!;
      _editBeforeIds = null;
      if (!now) {
        final current = _transcript.queued;
        for (final afterId in before) {
          final at = current.indexWhere((item) => item.$1 == afterId);
          if (at >= 0) {
            targetIndex = at;
            break;
          }
        }
      }
    }
    final turn = KernelTurn(
      id: newTurnId(),
      // Pastes too long to send, kept in files the agent reads; a remote
      // project's agent cannot, and is sent them.
      text: switch (kernelContext.cwd) {
        final cwd? when RemoteLocation.isRemote(cwd) => message.text.trim(),
        _ => PasteStore.offload(message.text.trim()),
      },
      mentions: message.mentions,
      images: acceptsImages ? message.images : const [],
      now: now,
      notes: [
        ...notes,
        if (AppEdition.isAbyss) ?_executionReminder.next(executionMode),
        ?_imageFilesNote(message.images),
        ..._placeNotes(from),
        if (editor != null) ..._editorNotes(editor()),
        if (from != null) ..._suggestionNotes(),
      ],
    );
    _kernel.send(turn);
    if (targetIndex != null) {
      if (_kernel case final QueuesMessages kernel) {
        kernel.moveQueued(turn.id, targetIndex);
      }
    }
    return turn.id;
  }

  /// Where the agent finds [images] as files: they reach it as pictures
  /// alone, and a tool that wants a file (an upload, an attachment) had it
  /// look for one on the disk (#1129). None for a remote project's, which
  /// cannot read this machine's files.
  String? _imageFilesNote(List<ImageAttachment> images) {
    if (images.isEmpty || RemoteLocation.isRemote(kernelContext.cwd ?? '')) {
      return null;
    }
    final lines = [
      for (final (i, image) in images.indexed)
        if (PasteStore.saveImage(image.bytes, image.mediaType) case final path?)
          '${switch (image.number) {
            final number? => imageReference(number),
            null => 'Image ${i + 1}',
          }}: $path',
    ];
    if (lines.isEmpty) return null;
    return '<system-reminder>The images attached to this message are also '
        'saved as files, for when a file is needed rather than what you see '
        '(to upload or attach it, say):\n${lines.join('\n')}\n'
        '</system-reminder>';
  }

  static final _random = math.Random.secure();

  /// A random UUID (v4): kernels may use it as the message's id.
  static String newTurnId() {
    String hex(int length) =>
        [for (var i = 0; i < length; i++) _random.nextInt(16).toRadixString(16)]
            .join();
    final variant = (8 + _random.nextInt(4)).toRadixString(16);
    return '${hex(8)}-${hex(4)}-4${hex(3)}-$variant${hex(3)}-${hex(12)}';
  }

  /// The messages sent while the agent works, waiting their turn, with
  /// their ids: the next first. Not in the conversation until taken up.
  List<(String, UserMessageItem)> get queued => _transcript.queued;

  /// Takes back the queued message [id]; returns whether it was cancelled
  /// before starting.
  Future<bool> cancelQueued(String id) async {
    if (_kernel case final QueuesMessages kernel) {
      return kernel.cancelQueued(id);
    }
    return false;
  }

  /// Queued ids that followed a message taken back via [editQueued]: resending
  /// from the composer places the edited message ahead of the first of these
  /// still waiting in the queue instead of appending it to the end.
  List<String>? _editBeforeIds;

  void _draftChanged() {
    if (_editBeforeIds == null) return;
    if (draft.pendingMessage == null &&
        (draft.content?.trim().isEmpty ?? true) &&
        draft.images.isEmpty) {
      _editBeforeIds = null;
    }
  }

  /// Takes back the queued message [id] to be edited: into the composer's
  /// [draft], once taken back (not if it started meanwhile). Remembers its
  /// slot in the queue so resending restores its original order.
  Future<void> editQueued(String id) async {
    final queued = _transcript.queued;
    final index = queued.indexWhere((item) => item.$1 == id);
    if (index < 0) return;
    final message = queued[index].$2;
    final afterIds = [
      for (var i = index + 1; i < queued.length; i++) queued[i].$1,
    ];
    if (_kernel case final QueuesMessages kernel
        when await kernel.cancelQueued(id) && !_disposed) {
      _editBeforeIds = afterIds;
      draft.restore(message.text, message.images);
    }
  }

  /// Takes up the queued message [id] now: the turn running stops for it.
  void sendQueuedNow(String id) {
    if (_kernel case final QueuesMessages kernel) kernel.sendQueuedNow(id);
  }

  /// Puts the queued message [id] at [index] among those queued: the next
  /// first.
  void moveQueued(String id, int index) {
    if (_kernel case final QueuesMessages kernel) kernel.moveQueued(id, index);
  }

  /// Resends the user message at [index] as [message]: everything after it
  /// is discarded and the turn runs again from there. With [revertFiles],
  /// what those turns did to the files is undone first (see
  /// [ChangeReview.rewind]); else it is left, as the user's.
  @override
  void editMessage(
    int index,
    ComposerMessage message, {
    UserPlace? from,
    bool revertFiles = false,
  }) {
    if (_kernel case final RewindsConversation kernel
        when !message.isEmpty && itemAt(index) is UserMessageItem) {
      stop();
      var turns = 0;
      String? lastSeen;
      for (var i = index; i < _transcript.length; i++) {
        if (_transcript.itemAt(i) case UserMessageItem(:final queued)) {
          turns++;
          if (!queued) lastSeen = _transcript.idAt(i) ?? lastSeen;
        }
      }
      final dropped = _turnsFrom(index);
      // Sent once the agent has gone back: turned down, it would follow
      // all of the conversation.
      unawaited(
        kernel
            .rewind(
              itemId: _transcript.idAt(index) ?? '$index',
              index: index,
              turns: turns,
              lastSeen: lastSeen,
            )
            .then((rewound) async {
              if (!rewound || _disposed) return;
              if (_activeReview case final review?) {
                if (revertFiles) {
                  // What a turn stopped just now may still be writing.
                  await review.look();
                  await review.rewind(dropped);
                } else {
                  await review.forgetTurns(dropped);
                }
              }
              if (!_disposed) send(message, from: from);
            }),
      );
    }
  }

  /// The user messages from [index] on (by their ids): the turns they
  /// began.
  Set<String> _turnsFrom(int index) => {
    for (var i = index; i < _transcript.length; i++)
      if (_transcript.itemAt(i) is UserMessageItem) ?_transcript.idAt(i),
  };

  /// What sending the message at [index] again could put back of the
  /// files the turns from it on changed: empty when nothing.
  Future<List<RewindFile>> rewindPlanAt(int index) async {
    final review = _activeReview;
    if (review == null ||
        _kernel is! RewindsConversation ||
        index >= _transcript.length ||
        _transcript.itemAt(index) is! UserMessageItem) {
      return const [];
    }
    final turns = _turnsFrom(index);
    if (!review.changedIn(turns)) return const [];
    return review.planRewind(turns);
  }

  /// The user message whose turn the agent's edits are of now: the last
  /// taken up (one the agent takes up on its own goes with it).
  String? get _editTurn {
    for (var i = _transcript.length - 1; i >= 0; i--) {
      if (_transcript.itemAt(i) case UserMessageItem(queued: false)) {
        return _transcript.idAt(i);
      }
    }
    return null;
  }

  void stop() => _kernel.cancel();

  void answer(InteractionAnswer answer) {
    if (pendingInteraction case final request?) {
      _kernel.answer(request.id, answer);
    }
  }

  void rename(String title) {
    if (_kernel case final RenamesSession kernel) kernel.rename(title);
  }

  ({String title, bool automatic})? _renamed;

  /// The name it was last given in the agent itself (Claude Code's
  /// `/rename`, or a backend's automatic title), once: null after.
  ({String title, bool automatic})? takeRenamed() {
    final renamed = _renamed;
    _renamed = null;
    return renamed;
  }

  /// The conversation is deleted: what its review kept goes too.
  void discardChanges() => unawaited(_review?.discard());

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    draft.removeListener(_draftChanged);
    AutoKeepChangesSetting.changes?.removeListener(_autoKeepChanged);
    _quietTimer?.cancel();
    _review
      ?..removeListener(_reviewChanged)
      ..dispose();
    unawaited(_subscription?.cancel());
    _kernel.dispose();
    super.dispose();
  }
}

/// What [session]'s agent tells of its edits as it makes them, for the
/// review of its changes (opened for them, where it was not yet).
class _ReviewWatch implements EditWatch {
  _ReviewWatch(this.session);

  final ChatSession session;

  Future<ChangeReview?> _review() async {
    final review = await session._startReview();
    review?.session = session.sessionId;
    return review;
  }

  @override
  Future<void> beforeEdit(String path) async {
    final turn = session._editTurn;
    return (await _review())?.before(path, turn: turn);
  }

  @override
  Future<void> afterEdit(String path) async {
    final turn = session._editTurn;
    return (await _review())?.after(path, turn: turn);
  }
}
