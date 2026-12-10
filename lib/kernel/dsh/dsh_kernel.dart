import 'dart:async';

import 'package:flutter/material.dart';

import '../../chat/chat_models.dart';
import '../agent_kernel.dart';
import '../kernel_event.dart';
import '../kernel_types.dart';
import 'dsh_session_store.dart';
import 'dsh_transport.dart';

/// Adapts DeepSeek Harness's ACP server (`dsh --profile acp`) to
/// [AgentKernel]. ACP carries committed messages, tool lifecycle, model and
/// effort options, context usage, cancellation and one-shot permissions;
/// titles, history and diffs come from the plain v4 session log through
/// [DshSessionStore].
class DshKernel
    with KernelEventSource
    implements
        AgentKernel,
        SessionCatalog,
        LoadsHistory,
        SelectsModel,
        SelectsEffort,
        ReportsContext {
  DshKernel(
    this.descriptor,
    this._context,
    this._openTransport, {
    DshSessionStore? store,
  }) : _store = store {
    model = LocalChoice(
      const [],
      onChanged: (id) => _selectConfig('model', id),
    );
    _effortChoice = LocalChoice(
      const [],
      onChanged: (id) => _selectConfig('reasoning_effort', id),
    );
    effort = _EffortSetting(_effortChoice);
  }

  @override
  final KernelDescriptor descriptor;
  final KernelContext _context;
  final Future<DshTransport> Function() _openTransport;
  final DshSessionStore? _store;

  bool _loadingHistory = false;
  bool _historyLoaded = false;
  bool _resumed = false;

  @override
  late final LocalChoice model;
  late final LocalChoice _effortChoice;

  @override
  late final ModelSetting effort;

  DshTransport? _transport;
  StreamSubscription<Map<String, Object?>>? _subscription;
  Future<void>? _starting;
  KernelHealth _health = KernelHealth.idle;
  String? _sessionId;
  bool _closed = false;
  bool _busy = false;
  bool _cancelling = false;
  bool _exitHandled = false;
  int _requests = 0;
  int _contextWindow = 0;

  final Map<Object, Completer<Map<String, Object?>>> _responses = {};
  final Set<String> _sentTurns = {};
  final List<KernelTurn> _queued = [];
  final Map<String, _DshTool> _tools = {};
  final Map<String, _Approval> _approvals = {};
  final Completer<void> _stopped = Completer<void>();

  String? _turn;
  DateTime? _turnStarted;

  String? _textId;
  StringBuffer? _text;
  Timer? _typing;
  int _revealed = 0;
  String? _thoughtId;
  StringBuffer? _thought;
  DateTime? _thoughtStarted;

  String? _liveTextAttempt;
  String? _liveTextId;
  StringBuffer? _liveText;
  String? _liveThoughtAttempt;
  String? _liveThoughtId;
  StringBuffer? _liveThought;
  DateTime? _liveThoughtStarted;

  @override
  KernelHealth get health => _health;

  @override
  String? get sessionId => _sessionId;

  @override
  int get contextWindow => _contextWindow;

  @override
  Future<void> get stopped => _stopped.future;

  @override
  bool get loadingHistory => _loadingHistory;

  @override
  bool get hasEarlierHistory => false;

  @override
  bool get loadingEarlier => false;

  @override
  Future<void> loadEarlier() async {}

  // The whole session is read at once, so nothing is left earlier to search
  // or to load up to.
  @override
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) async => const [];

  @override
  Future<void> loadUntil(String promptUuid) async {}

  @override
  Future<List<ProjectRecord>> projects() =>
      _store?.projects() ?? Future.value(const <ProjectRecord>[]);

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) =>
      _store?.sessionsIn(cwd) ?? Future.value(const <SessionRecord>[]);

  @override
  Future<void> delete(String id) async {
    await _store?.delete(id);
  }

  @override
  void prepare() => unawaited(_ensureStarted().catchError((Object _) {}));

  @override
  void send(KernelTurn turn) {
    if (_closed || !_sentTurns.add(turn.id)) return;
    emit(TurnStarted(nextSeq, turn.id));
    emit(
      ItemUpserted(
        nextSeq,
        turn.id,
        UserMessageItem(text: turn.text, images: turn.images),
      ),
    );
    unawaited(
      _ensureStarted()
          .then((_) {
            _queued.add(turn);
            _pump();
          })
          .catchError((Object error) => _failTurn(turn.id, error)),
    );
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {
    final pending = _approvals.remove(requestId);
    if (pending == null) return;
    final Map<String, Object?> result;
    if (answer is ApprovalAnswer) {
      final option = _pickOption(
        pending.options,
        allow: answer.decision != ApprovalDecision.deny,
      );
      result = option == null
          ? {
              'outcome': {'outcome': 'cancelled'},
            }
          : {
              'outcome': {'outcome': 'selected', 'optionId': option},
            };
    } else {
      result = {
        'outcome': {'outcome': 'cancelled'},
      };
    }
    _tryWrite({'jsonrpc': '2.0', 'id': pending.rpcId, 'result': result});
    emit(InteractionResolved(nextSeq, requestId));
  }

  @override
  void cancel() {
    final session = _sessionId;
    if (session == null) return;
    _cancelling = true;
    _tryWrite({
      'jsonrpc': '2.0',
      'method': 'session/cancel',
      'params': {'sessionId': session},
    });
  }

  @override
  void restart() => unawaited(_restart());

  /// A dsh session's conversation lives in its process; keeping it while the
  /// conversation is out of view is cheaper than restoring it from the log.
  @override
  void release() {}

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _stopTyping();
    _closeLiveText();
    _closeLiveThought();
    _queued.clear();
    unawaited(
      _shutdownTransport().whenComplete(() {
        if (!_stopped.isCompleted) _stopped.complete();
      }),
    );
    closeEvents();
  }

  Future<void> _restart() async {
    await _shutdownTransport();
    _sessionId = null;
    _health = KernelHealth.idle;
    emitInfoChanged();
    try {
      await _ensureStarted();
    } on Object {
      // The health says why.
    }
  }

  Future<void> _ensureStarted() {
    if (_health.status == KernelHealthStatus.ready && _sessionId != null) {
      return Future.value();
    }
    return _starting ??= _startOnce().whenComplete(() => _starting = null);
  }

  Future<void> _startOnce() async {
    if (_closed) return;
    final cwd = _context.cwd;
    if (cwd == null || cwd.isEmpty) {
      _health = const KernelHealth(
        KernelHealthStatus.failed,
        message: 'DeepSeek Harness needs a project directory',
      );
      emitInfoChanged();
      throw StateError('DeepSeek Harness needs a project directory');
    }
    _health = const KernelHealth(KernelHealthStatus.starting);
    emitInfoChanged();
    _exitHandled = false;
    try {
      final transport = await _openTransport();
      if (_closed) {
        transport.close();
        return;
      }
      _transport = transport;
      _subscription = transport.messages.listen(_receive, onError: _onError);
      unawaited(transport.exited.then((_) => _onExited(transport)));
      await _request('initialize', {
        'protocolVersion': 1,
        'clientCapabilities': <String, Object?>{},
        'clientInfo': {'name': 'baocode', 'version': '1.0.0'},
      }, timeout: const Duration(seconds: 30));
      final created = await _openSession(cwd);
      _applyConfigOptions(created['configOptions']);
      await _loadHistory();
      _health = KernelHealth.ready;
      emitInfoChanged();
      _pump();
    } on Object catch (error) {
      final transport = _transport;
      _transport = null;
      final subscription = _subscription;
      _subscription = null;
      await subscription?.cancel();
      transport?.close();
      _health = KernelHealth(
        KernelHealthStatus.failed,
        message: '$error',
        detail: transport?.diagnostics,
      );
      emitInfoChanged();
      rethrow;
    }
  }

  Future<Map<String, Object?>> _openSession(String cwd) async {
    final path = cwd.replaceAll('\\', '/');
    final resume = _context.resume;
    if (resume == null) {
      _resumed = false;
      return _newSession(path);
    }
    try {
      final created = await _request('session/resume', {
        'sessionId': resume.id,
        'cwd': path,
      }, timeout: const Duration(seconds: 60));
      _sessionId = resume.id;
      _resumed = true;
      return created;
    } on Object catch (error) {
      final seq = nextSeq;
      emit(
        ItemUpserted(
          seq,
          'notice:$seq',
          NoticeItem(
            NoticeKind.warning,
            'Could not resume ${resume.id}: $error; starting a new session.',
          ),
        ),
      );
      _resumed = false;
      return _newSession(path);
    }
  }

  Future<Map<String, Object?>> _newSession(String cwd) async {
    final created = await _request('session/new', {
      'cwd': cwd,
      'mcpServers': <Object?>[],
    }, timeout: const Duration(seconds: 60));
    final session = created['sessionId'];
    if (session is! String || session.isEmpty) {
      throw StateError('DeepSeek Harness returned no session id');
    }
    _sessionId = session;
    return created;
  }

  Future<void> _loadHistory() async {
    if (_historyLoaded) return;
    _historyLoaded = true;
    final resume = _context.resume;
    final store = _store;
    if (resume == null || !_resumed || store == null) return;
    _loadingHistory = true;
    emitInfoChanged();
    try {
      final session = await store.read(resume.id);
      if (session != null && session.entries.isNotEmpty) {
        emit(HistoryPrepended(nextSeq, session.entries));
      }
    } on Object catch (error) {
      final seq = nextSeq;
      emit(
        ItemUpserted(
          seq,
          'notice:$seq',
          NoticeItem(NoticeKind.warning, 'Could not read history: $error'),
        ),
      );
    } finally {
      _loadingHistory = false;
      emitInfoChanged();
    }
  }

  Future<Map<String, Object?>> _request(
    String method,
    Map<String, Object?> params, {
    Duration timeout = const Duration(seconds: 60),
  }) {
    final id = ++_requests;
    final completer = Completer<Map<String, Object?>>();
    _responses[id] = completer;
    try {
      _write({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params});
    } on Object {
      _responses.remove(id);
      rethrow;
    }
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _responses.remove(id);
        throw TimeoutException('DeepSeek Harness did not answer $method');
      },
    );
  }

  void _write(Map<String, Object?> message) {
    final transport = _transport;
    if (transport == null) throw StateError('DeepSeek Harness is not running');
    transport.write(message);
  }

  void _tryWrite(Map<String, Object?> message) {
    final transport = _transport;
    if (transport != null) transport.write(message);
  }

  void _receive(Map<String, Object?> message) {
    if (message['type'] == DshExit.type) return;
    final method = message['method'] as String?;
    if (method == null) {
      final completer = _responses.remove(message['id']);
      if (completer == null) return;
      final error = message['error'];
      if (error is Map) {
        completer.completeError(
          DshRpcError('${error['message'] ?? error}', code: error['code']),
        );
      } else {
        final result = (message['result'] as Map?)?.cast<String, Object?>();
        completer.complete(result ?? const {});
      }
      return;
    }
    final params = (message['params'] as Map?)?.cast<String, Object?>();
    if (message['id'] != null) {
      _serverRequest(message, method, params ?? const {});
    } else {
      _notification(method, params);
    }
  }

  void _notification(String method, Map<String, Object?>? params) {
    if (method == 'dsh/live-chunk') {
      _liveChunk(params);
      return;
    }
    if (method != 'session/update' || params == null) return;
    final update = (params['update'] as Map?)?.cast<String, Object?>();
    if (update == null) return;
    switch (update['sessionUpdate']) {
      case 'agent_message_chunk':
        _textChunk(update);
      case 'agent_thought_chunk':
        _thoughtChunk(update);
      case 'tool_call':
        _toolCall(update);
      case 'tool_call_update':
        _toolUpdate(update);
      case 'usage_update':
        _usage(update);
      case 'config_option_update':
        _applyConfigOptions(update['configOptions']);
      case 'session_info_update':
        final title = update['title'];
        if (title is String && title.isNotEmpty) {
          emit(SessionRenamed(nextSeq, title));
        }
    }
  }

  void _liveChunk(Map<String, Object?>? params) {
    if (params == null) return;
    final session = params['sessionId'];
    if (session != null && session != _sessionId) return;
    final text = params['text'];
    if (text is! String || text.isEmpty) return;
    final attempt = '${params['attemptId'] ?? 'live'}';
    if (params['kind'] == 'reasoning') {
      if (_liveThoughtAttempt != attempt) {
        _closeLiveThought();
        _liveThoughtAttempt = attempt;
        _liveThoughtId = 'live:thought:$attempt';
        _liveThought = StringBuffer();
        _liveThoughtStarted = DateTime.now();
        emit(
          ItemUpserted(
            nextSeq,
            _liveThoughtId!,
            ThinkingItem(text: '', tokens: 0, startedAt: _liveThoughtStarted),
            streaming: true,
          ),
        );
      }
      final buffer = _liveThought!;
      final offset = buffer.length;
      buffer.write(text);
      emit(
        TextDelta(
          nextSeq,
          _liveThoughtId!,
          offset,
          text,
          tokens: buffer.length,
        ),
      );
      return;
    }
    if (params['kind'] != 'text') return;
    if (_liveTextAttempt != attempt) {
      _closeLiveText();
      _liveTextAttempt = attempt;
      _liveTextId = 'live:text:$attempt';
      _liveText = StringBuffer();
      emit(
        ItemUpserted(
          nextSeq,
          _liveTextId!,
          const AssistantTextItem(''),
          streaming: true,
        ),
      );
    }
    final buffer = _liveText!;
    final offset = buffer.length;
    buffer.write(text);
    emit(TextDelta(nextSeq, _liveTextId!, offset, text));
  }

  void _settleLiveText(String full) {
    final id = _liveTextId;
    final buffer = _liveText;
    if (id == null || buffer == null) return;
    final live = buffer.toString();
    if (full.startsWith(live)) {
      if (full.length > live.length) {
        emit(TextDelta(nextSeq, id, live.length, full.substring(live.length)));
      }
    } else {
      emit(ItemUpserted(nextSeq, id, AssistantTextItem(full)));
    }
    emit(ItemCompleted(nextSeq, id, item: AssistantTextItem(full)));
    _liveTextAttempt = null;
    _liveTextId = null;
    _liveText = null;
  }

  void _closeLiveText() {
    final id = _liveTextId;
    final buffer = _liveText;
    if (id == null || buffer == null) return;
    emit(
      ItemCompleted(nextSeq, id, item: AssistantTextItem(buffer.toString())),
    );
    _liveTextAttempt = null;
    _liveTextId = null;
    _liveText = null;
  }

  void _settleLiveThought(String full) {
    final id = _liveThoughtId;
    final buffer = _liveThought;
    if (id == null || buffer == null) return;
    final live = buffer.toString();
    if (full.startsWith(live)) {
      if (full.length > live.length) {
        emit(
          TextDelta(
            nextSeq,
            id,
            live.length,
            full.substring(live.length),
            tokens: full.length,
          ),
        );
      }
    } else {
      emit(
        ItemUpserted(
          nextSeq,
          id,
          ThinkingItem(
            text: full,
            tokens: full.length,
            startedAt: _liveThoughtStarted,
          ),
        ),
      );
    }
    _completeLiveThought(full);
  }

  void _closeLiveThought() {
    final id = _liveThoughtId;
    final buffer = _liveThought;
    if (id == null || buffer == null) return;
    _completeLiveThought(buffer.toString());
  }

  void _completeLiveThought(String full) {
    final id = _liveThoughtId;
    final started = _liveThoughtStarted;
    if (id == null) return;
    var seconds = started == null
        ? null
        : DateTime.now().difference(started).inSeconds;
    if (seconds != null && seconds < 1) seconds = 1;
    emit(
      ItemCompleted(
        nextSeq,
        id,
        item: ThinkingItem(
          text: full,
          tokens: full.length,
          seconds: seconds,
          startedAt: started,
        ),
      ),
    );
    _liveThoughtAttempt = null;
    _liveThoughtId = null;
    _liveThought = null;
    _liveThoughtStarted = null;
  }

  void _textChunk(Map<String, Object?> update) {
    final content = (update['content'] as Map?)?.cast<String, Object?>();
    if (content == null || content['type'] != 'text') return;
    final text = content['text'];
    if (text is! String || text.isEmpty) return;
    if (_liveText != null) {
      _settleLiveText(text);
      return;
    }
    final id = update['messageId'] as String? ?? 'text:${_turn ?? 'dsh'}';
    _closeThought();
    if (_textId != id) {
      _closeText();
      _textId = id;
      _text = StringBuffer();
      _revealed = 0;
      emit(
        ItemUpserted(nextSeq, id, const AssistantTextItem(''), streaming: true),
      );
    }
    _text!.write(text);
    _startTyping();
  }

  /// ACP commits a whole assistant message; reveal it at a readable pace so
  /// the UI still types. Real token deltas are not on this wire.
  void _startTyping() {
    if (_typing != null || _closed) return;
    _typing = Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => _revealText(),
    );
  }

  void _stopTyping() {
    _typing?.cancel();
    _typing = null;
  }

  void _revealText() {
    final id = _textId;
    final buffer = _text;
    if (id == null || buffer == null) {
      _stopTyping();
      return;
    }
    final total = buffer.length;
    if (_revealed >= total) {
      _stopTyping();
      return;
    }
    var step = (total / 40).ceil();
    if (step < 1) step = 1;
    final end = _revealed + step > total ? total : _revealed + step;
    final text = buffer.toString().substring(_revealed, end);
    final offset = _revealed;
    _revealed = end;
    emit(TextDelta(nextSeq, id, offset, text));
    if (_revealed >= total) _stopTyping();
  }

  void _flushText() {
    _stopTyping();
    final id = _textId;
    final buffer = _text;
    if (id == null || buffer == null) return;
    if (_revealed >= buffer.length) return;
    final text = buffer.toString().substring(_revealed);
    emit(TextDelta(nextSeq, id, _revealed, text));
    _revealed = buffer.length;
  }

  void _thoughtChunk(Map<String, Object?> update) {
    final content = (update['content'] as Map?)?.cast<String, Object?>();
    if (content == null || content['type'] != 'text') return;
    final text = content['text'];
    if (text is! String || text.isEmpty) return;
    if (_liveThought != null) {
      _settleLiveThought(text);
      return;
    }
    final id = update['messageId'] as String? ?? 'thought:${_turn ?? 'dsh'}';
    _closeText();
    if (_thoughtId != id) {
      _closeThought();
      _thoughtId = id;
      _thought = StringBuffer();
      _thoughtStarted = DateTime.now();
      emit(
        ItemUpserted(
          nextSeq,
          id,
          ThinkingItem(text: '', tokens: 0, startedAt: _thoughtStarted),
          streaming: true,
        ),
      );
    }
    final buffer = _thought!;
    final offset = buffer.length;
    buffer.write(text);
    emit(TextDelta(nextSeq, id, offset, text, tokens: buffer.length));
  }

  void _closeText() {
    final id = _textId;
    final buffer = _text;
    if (id == null || buffer == null) return;
    _flushText();
    emit(
      ItemCompleted(nextSeq, id, item: AssistantTextItem(buffer.toString())),
    );
    _textId = null;
    _text = null;
    _revealed = 0;
  }

  void _closeThought() {
    final id = _thoughtId;
    final buffer = _thought;
    if (id == null || buffer == null) return;
    final started = _thoughtStarted;
    var seconds = started == null
        ? null
        : DateTime.now().difference(started).inSeconds;
    if (seconds != null && seconds < 1) seconds = 1;
    emit(
      ItemCompleted(
        nextSeq,
        id,
        item: ThinkingItem(
          text: buffer.toString(),
          tokens: buffer.length,
          seconds: seconds,
          startedAt: started,
        ),
      ),
    );
    _thoughtId = null;
    _thought = null;
    _thoughtStarted = null;
  }

  void _toolCall(Map<String, Object?> update) {
    _closeText();
    _closeThought();
    final id = '${update['toolCallId'] ?? ''}';
    if (id.isEmpty) return;
    final title = '${update['title'] ?? 'tool'}';
    final tool = _DshTool(
      id,
      title,
      '${update['kind'] ?? 'other'}',
      _inputOf(update),
      '${update['status'] ?? 'in_progress'}',
      DateTime.now(),
    );
    _tools[id] = tool;
    final item = _toolItem(tool);
    tool.item = item;
    emit(ItemUpserted(nextSeq, id, item));
  }

  void _toolUpdate(Map<String, Object?> update) {
    final id = '${update['toolCallId'] ?? ''}';
    if (id.isEmpty) return;
    var tool = _tools[id];
    if (tool == null) {
      final title = '${update['title'] ?? 'tool'}';
      tool = _DshTool(
        id,
        title,
        '${update['kind'] ?? 'other'}',
        _inputOf(update),
        '${update['status'] ?? 'in_progress'}',
        DateTime.now(),
      );
      _tools[id] = tool;
    }
    if (update['title'] case final String title) tool.title = title;
    if (update['kind'] case final String kind) tool.kind = kind;
    if (update['status'] case final String status) tool.status = status;
    if (update['rawInput'] case final Map input) {
      tool.input = input.cast<String, Object?>();
    }
    final content = update['content'];
    if (content is List) {
      for (final entry in content) {
        if (entry is! Map) continue;
        final block = entry.cast<String, Object?>();
        switch (block['type']) {
          case 'content':
            final inner = (block['content'] as Map?)?.cast<String, Object?>();
            if (inner?['type'] == 'text') {
              final text = inner?['text'];
              if (text is String) tool.output = text;
            }
          case 'diff':
            final path = block['path'];
            final newText = block['newText'];
            if (path is String && newText is String) {
              _emitDiff(id, path, block['oldText'] as String?, newText);
            }
        }
      }
    }
    final item = _toolItem(tool);
    tool.item = item;
    emit(ItemUpserted(nextSeq, id, item));
  }

  Map<String, Object?> _inputOf(Map<String, Object?> update) {
    final input = update['rawInput'];
    return input is Map ? input.cast<String, Object?>() : const {};
  }

  ChatItem _toolItem(_DshTool tool) {
    final command = tool.input['command'];
    if (tool.kind == 'execute' || command is String) {
      return TerminalItem(
        command: command is String ? command : tool.title,
        description: tool.input['description'] as String?,
        output: tool.output,
        status: _commandStatus(tool.status),
        startedAt: tool.startedAt,
      );
    }
    final path =
        tool.input['file_path'] as String? ?? tool.input['path'] as String?;
    final target = path == null
        ? tool.title
        : path.split(RegExp(r'[/\\]')).last;
    return ToolCallItem(
      kind: _toolKind(tool.kind, tool.title),
      target: target,
      path: path,
      detail: tool.input['description'] as String?,
      status: _toolStatus(tool.status),
      output: tool.output.isEmpty ? null : tool.output,
      tool: tool.title,
      callId: tool.callId,
      input: tool.input,
    );
  }

  ToolKind _toolKind(String kind, String title) {
    switch (kind) {
      case 'read':
        return ToolKind.read;
      case 'edit':
      case 'delete':
      case 'move':
        return ToolKind.edit;
      case 'search':
        return ToolKind.grep;
      case 'execute':
        return ToolKind.command;
      case 'fetch':
        return ToolKind.web;
    }
    return switch (title) {
      'read' => ToolKind.read,
      'grep' => ToolKind.grep,
      'glob' => ToolKind.listDir,
      'web_fetch' => ToolKind.web,
      'todo_write' => ToolKind.todo,
      'subagent' || 'list_agents' => ToolKind.agent,
      'send_message' => ToolKind.message,
      'write' || 'edit' => ToolKind.edit,
      _ => ToolKind.other,
    };
  }

  ToolStatus _toolStatus(String status) => switch (status) {
    'completed' => ToolStatus.succeeded,
    'failed' => ToolStatus.failed,
    _ => ToolStatus.running,
  };

  CommandStatus _commandStatus(String status) => switch (status) {
    'completed' => CommandStatus.succeeded,
    'failed' => CommandStatus.failed,
    _ => CommandStatus.running,
  };

  void _emitDiff(String callId, String path, String? oldText, String newText) {
    final lines = _diffLines(oldText, newText);
    final added = lines.where((line) => line.type == DiffLineType.added).length;
    final removed = lines
        .where((line) => line.type == DiffLineType.removed)
        .length;
    final slash = path.lastIndexOf(RegExp(r'[/\\]'));
    emit(
      ItemUpserted(
        nextSeq,
        'diff:$callId:$path',
        CodeDiffItem(
          fileName: slash < 0 ? path : path.substring(slash + 1),
          directory: slash < 0 ? '' : path.substring(0, slash),
          lines: lines,
        ),
      ),
    );
    emit(
      FileEdited(
        nextSeq,
        FileChange(path: path, added: added, removed: removed),
        original: OriginalText(oldText),
      ),
    );
  }

  List<DiffLine> _diffLines(String? oldText, String newText) {
    final oldLines = oldText?.split('\n') ?? const <String>[];
    final newLines = newText.split('\n');
    var start = 0;
    while (start < oldLines.length &&
        start < newLines.length &&
        oldLines[start] == newLines[start]) {
      start++;
    }
    var oldEnd = oldLines.length;
    var newEnd = newLines.length;
    while (oldEnd > start &&
        newEnd > start &&
        oldLines[oldEnd - 1] == newLines[newEnd - 1]) {
      oldEnd--;
      newEnd--;
    }
    final lines = <DiffLine>[
      for (var index = 0; index < start; index++)
        DiffLine(DiffLineType.context, index + 1, newLines[index]),
      for (var index = start; index < oldEnd; index++)
        DiffLine(DiffLineType.removed, index + 1, oldLines[index]),
      for (var index = start; index < newEnd; index++)
        DiffLine(DiffLineType.added, index + 1, newLines[index]),
      for (var index = newEnd; index < newLines.length; index++)
        DiffLine(DiffLineType.context, index + 1, newLines[index]),
    ];
    return lines;
  }

  void _usage(Map<String, Object?> update) {
    final used = update['used'];
    final size = update['size'];
    if (used is! num || size is! num) return;
    _contextWindow = size.toInt();
    emit(
      UsageReported(
        nextSeq,
        ContextUsage(window: size.toInt(), used: used.toInt()),
      ),
    );
  }

  void _applyConfigOptions(Object? raw) {
    if (raw is! List) return;
    for (final entry in raw) {
      if (entry is! Map) continue;
      final option = entry.cast<String, Object?>();
      final current = option['currentValue'];
      switch (option['id']) {
        case 'model':
          model.options = _readOptions(option['options']);
          if (current is String) model.reported = current;
        case 'reasoning_effort':
          _effortChoice.options = _readOptions(option['options']);
          if (current is String) _effortChoice.reported = current;
      }
    }
    emitInfoChanged();
  }

  List<KernelOption> _readOptions(Object? raw) {
    if (raw is! List) return const [];
    final options = <KernelOption>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final map = entry.cast<String, Object?>();
      final nested = map['options'];
      if (nested is List) {
        final group = KernelOptionGroup(
          '${map['group'] ?? map['name'] ?? 'group'}',
          '${map['name'] ?? map['group'] ?? 'Provider'}',
        );
        for (final leaf in nested) {
          if (leaf is! Map) continue;
          options.add(_option(leaf.cast<String, Object?>(), group));
        }
      } else {
        options.add(_option(map, null));
      }
    }
    return options;
  }

  KernelOption _option(Map<String, Object?> map, KernelOptionGroup? group) {
    final value = '${map['value'] ?? map['id'] ?? ''}';
    final name = '${map['name'] ?? value}';
    return KernelOption(
      value,
      name,
      group == null ? Icons.smart_toy_outlined : Icons.memory_rounded,
      '${map['description'] ?? group?.label ?? ''}',
      group: group,
    );
  }

  void _selectConfig(String configId, String value) {
    final session = _sessionId;
    if (session == null) return;
    unawaited(_setConfig(session, configId, value));
  }

  Future<void> _setConfig(String session, String configId, String value) async {
    try {
      final result = await _request('session/set_config_option', {
        'sessionId': session,
        'configId': configId,
        'value': value,
      });
      _applyConfigOptions(result['configOptions']);
    } on Object catch (error) {
      final seq = nextSeq;
      emit(
        ItemUpserted(
          seq,
          'notice:$seq',
          NoticeItem(NoticeKind.error, 'Could not change $configId: $error'),
        ),
      );
      emitInfoChanged();
    }
  }

  void _serverRequest(
    Map<String, Object?> message,
    String method,
    Map<String, Object?> params,
  ) {
    final id = message['id'];
    switch (method) {
      case 'session/request_permission':
        _askPermission(id, params);
      default:
        _tryWrite({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': -32601, 'message': 'Unsupported: $method'},
        });
    }
  }

  void _askPermission(Object? rpcId, Map<String, Object?> params) {
    final toolCall = (params['toolCall'] as Map?)?.cast<String, Object?>();
    final callId = '${toolCall?['toolCallId'] ?? ''}';
    final tool = _tools[callId];
    final options = <Map<String, Object?>>[];
    final raw = params['options'];
    if (raw is List) {
      for (final entry in raw) {
        if (entry is Map) options.add(entry.cast<String, Object?>());
      }
    }
    final requestId = 'permission:$rpcId';
    _approvals[requestId] = _Approval(rpcId, options);
    final title = tool?.title ?? 'tool';
    final input = tool?.input ?? const <String, Object?>{};
    final command = input['command'];
    final preview = command is String
        ? CommandPreview(command, description: input['description'] as String?)
        : TextPreview('$title ${input['file_path'] ?? ''}'.trim());
    emit(
      InteractionRequested(
        nextSeq,
        ApprovalRequest(
          id: requestId,
          title: 'Allow $title?',
          toolName: title,
          reason:
              input['justification'] as String? ??
              input['description'] as String?,
          preview: preview,
          alwaysAllowLabel: null,
        ),
      ),
    );
  }

  String? _pickOption(
    List<Map<String, Object?>> options, {
    required bool allow,
  }) {
    for (final kind
        in allow
            ? const ['allow_once', 'allow_always']
            : const ['reject_once', 'reject_always']) {
      for (final option in options) {
        if (option['kind'] == kind) return '${option['optionId']}';
      }
    }
    return null;
  }

  void _pump() {
    if (_busy || _queued.isEmpty || _sessionId == null) return;
    final turn = _queued.removeAt(0);
    unawaited(_runTurn(turn));
  }

  Future<void> _runTurn(KernelTurn turn) async {
    _turn = turn.id;
    _turnStarted = DateTime.now();
    _busy = true;
    _cancelling = false;
    try {
      final result = await _request('session/prompt', {
        'sessionId': _sessionId,
        'prompt': [
          {'type': 'text', 'text': turn.text},
          for (final note in turn.notes) {'type': 'text', 'text': note},
        ],
      }, timeout: const Duration(minutes: 10));
      final stop = result['stopReason'];
      _endTurn(turn.id, interrupted: stop == 'cancelled');
    } on Object catch (error) {
      final seq = nextSeq;
      emit(
        ItemUpserted(
          seq,
          'error:${turn.id}',
          NoticeItem(NoticeKind.error, '$error'),
        ),
      );
      _endTurn(turn.id, interrupted: _cancelling);
    } finally {
      _busy = false;
      _cancelling = false;
      _pump();
    }
  }

  void _endTurn(String turnId, {required bool interrupted}) {
    if (_turn != turnId) return;
    final started = _turnStarted;
    _turn = null;
    _turnStarted = null;
    _closeText();
    _closeThought();
    _closeLiveText();
    _closeLiveThought();
    for (final tool in _tools.values.toList()) {
      if (tool.status != 'completed' && tool.status != 'failed') {
        tool.status = 'failed';
        final item = _toolItem(tool);
        tool.item = item;
        emit(ItemUpserted(nextSeq, tool.callId, item));
      }
    }
    for (final requestId in _approvals.keys.toList()) {
      final pending = _approvals.remove(requestId);
      if (pending != null) {
        _tryWrite({
          'jsonrpc': '2.0',
          'id': pending.rpcId,
          'result': {
            'outcome': {'outcome': 'cancelled'},
          },
        });
      }
      emit(InteractionResolved(nextSeq, requestId));
    }
    emit(
      TurnEnded(
        nextSeq,
        turnId,
        interrupted: interrupted,
        worked: started == null ? null : DateTime.now().difference(started),
      ),
    );
    _tools.clear();
  }

  void _failTurn(String turnId, Object error) {
    final seq = nextSeq;
    emit(
      ItemUpserted(
        seq,
        'error:$turnId',
        NoticeItem(
          NoticeKind.error,
          'DeepSeek Harness could not start: $error',
        ),
      ),
    );
    if (_turn == turnId) {
      _endTurn(turnId, interrupted: false);
    } else {
      emit(TurnEnded(nextSeq, turnId));
    }
  }

  void _onError(Object error) {
    if (_closed) return;
    _health = KernelHealth(
      KernelHealthStatus.failed,
      message: '$error',
      detail: _transport?.diagnostics,
    );
    emitInfoChanged();
    _failPending(error);
    if (_turn case final turn?) _endTurn(turn, interrupted: true);
  }

  void _onExited(DshTransport transport) {
    if (_closed || _exitHandled || !identical(transport, _transport)) return;
    _exitHandled = true;
    _transport = null;
    _health = KernelHealth(
      KernelHealthStatus.failed,
      message: 'DeepSeek Harness stopped',
      detail: transport.diagnostics,
    );
    emitInfoChanged();
    _failPending(StateError('DeepSeek Harness stopped'));
    if (_turn case final turn?) _endTurn(turn, interrupted: true);
  }

  void _failPending(Object error) {
    final pending = _responses.values.toList();
    _responses.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(error);
    }
  }

  Future<void> _shutdownTransport() async {
    _exitHandled = true;
    _failPending(StateError('DeepSeek Harness stopped'));
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
    final transport = _transport;
    _transport = null;
    if (transport != null) {
      transport.close();
      try {
        await transport.exited.timeout(const Duration(seconds: 5));
      } on Object {
        // Gone already, or not answering: nothing more to wait for.
      }
    }
    if (_turn case final turn?) _endTurn(turn, interrupted: true);
    _queued.clear();
  }
}

class _EffortSetting implements ModelSetting {
  _EffortSetting(this._choice);

  final LocalChoice _choice;

  @override
  List<KernelOption> optionsFor(String model) => _choice.options;

  @override
  String? get selected => _choice.selected;

  @override
  String? selectedFor(String model) => _choice.selected;

  @override
  void select(String model, String id) => _choice.select(id);

  @override
  bool get toggle => false;
}

class _DshTool {
  _DshTool(
    this.callId,
    this.title,
    this.kind,
    this.input,
    this.status,
    this.startedAt,
  );

  final String callId;
  String title;
  String kind;
  Map<String, Object?> input;
  String status;
  final DateTime startedAt;
  String output = '';
  ChatItem? item;
}

class _Approval {
  const _Approval(this.rpcId, this.options);

  final Object? rpcId;
  final List<Map<String, Object?>> options;
}

/// A JSON-RPC error response from dsh.
class DshRpcError implements Exception {
  const DshRpcError(this.message, {this.code});

  final String message;
  final Object? code;

  @override
  String toString() => 'DeepSeek Harness: $message';
}
