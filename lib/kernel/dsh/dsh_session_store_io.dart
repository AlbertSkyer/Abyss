import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../chat/chat_models.dart';
import '../agent_kernel.dart';
import 'dsh_session_store_types.dart';

/// A [DshSessionStore] over a directory of `session.v4.jsonl` files.
///
/// The store expects `compression: none`; zstd logs are skipped because the
/// app-owned profile writes plain JSONL (see `_memory/gotchas-general.md`).
class JsonDshSessionStore implements DshSessionStore {
  JsonDshSessionStore(this.root);

  final String root;

  /// The sessions kept under [root], newest first.
  @override
  Future<List<SessionRecord>> sessions() async {
    final records = <SessionRecord>[];
    for (final file in _files()) {
      final record = _summary(file);
      if (record != null) records.add(record);
    }
    records.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return records;
  }

  /// The sessions of [cwd], newest first.
  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async {
    final wanted = p.normalize(cwd);
    return [
      for (final record in await sessions())
        if (_samePath(record.cwd, wanted)) record,
    ];
  }

  /// Every directory with sessions and those sessions, newest first.
  @override
  Future<List<ProjectRecord>> projects() async {
    final byPath = <String, List<SessionRecord>>{};
    for (final record in await sessions()) {
      final key = p.normalize(record.cwd);
      byPath.putIfAbsent(key, () => []).add(record);
    }
    final projects = [
      for (final entry in byPath.entries)
        ProjectRecord(path: entry.value.first.cwd, sessions: entry.value),
    ];
    projects.sort((a, b) {
      final left = a.updatedAt;
      final right = b.updatedAt;
      if (left == null) return 1;
      if (right == null) return -1;
      return right.compareTo(left);
    });
    return projects;
  }

  /// Reads [id]'s conversation, or null when it is not kept here.
  @override
  Future<DshSession?> read(String id) async {
    final file = _fileOf(id);
    if (file == null) return null;
    final record = _summary(file);
    if (record == null) return null;
    final events = _events(file);
    final entries = <(String, ChatItem)>[];
    final toolIndex = <String, int>{};
    final turnStart = <int, int>{};
    final turnUser = <int, int>{};
    final turnUsage = <int, TurnUsage>{};
    int? currentUser;
    for (final event in events) {
      final type = event['type'];
      final data = (event['data'] as Map?)?.cast<String, Object?>() ?? const {};
      final time = _int(event['time']);
      switch (type) {
        case 'user/message':
          final source = (data['source'] as Map?)?.cast<String, Object?>();
          if (source?['kind'] != 'user') continue;
          final text = _text(data['content']);
          if (text.isEmpty) continue;
          final itemId = '${data['id'] ?? 'user:${event['seq']}'}';
          entries.add((
            itemId,
            UserMessageItem(text: text, sentAt: _date(time)),
          ));
          currentUser = entries.length - 1;
        case 'turn/start':
          final turn = _int(data['turn']);
          if (turn == null) continue;
          if (time != null) turnStart[turn] = time;
          if (currentUser != null) turnUser[turn] = currentUser;
        case 'assistant/message':
          final turn = _int(data['turn']);
          final message = (data['message'] as Map?)?.cast<String, Object?>();
          final content = message?['content'];
          final messageId = '${message?['id'] ?? event['seq']}';
          if (content is List) {
            for (var index = 0; index < content.length; index++) {
              final block = (content[index] as Map?)?.cast<String, Object?>();
              switch (block?['type']) {
                case 'text':
                  final text = block?['text'];
                  if (text is String && text.isNotEmpty) {
                    entries.add((
                      'assistant:$messageId:$index',
                      AssistantTextItem(text),
                    ));
                  }
                case 'reasoning':
                  final text = block?['text'];
                  if (text is String && text.isNotEmpty) {
                    entries.add((
                      'thinking:$messageId:$index',
                      ThinkingItem(text: text, tokens: text.length, seconds: 0),
                    ));
                  }
                case 'tool-call':
                  final callId = '${block?['id'] ?? ''}';
                  if (callId.isEmpty) continue;
                  final name = '${block?['name'] ?? 'tool'}';
                  final args = _arguments(block?['arguments']);
                  entries.add((
                    'tool:$callId',
                    _toolItem(
                      name,
                      args,
                      output: '',
                      status: ToolStatus.running,
                    ),
                  ));
                  toolIndex[callId] = entries.length - 1;
              }
            }
          }
          final usage = (data['usage'] as Map?)?.cast<String, Object?>();
          if (turn != null && usage != null) {
            final before = turnUsage[turn];
            turnUsage[turn] = TurnUsage(
              inputTokens:
                  (before?.inputTokens ?? 0) +
                  (_int(usage['inputTokens']) ?? 0),
              outputTokens:
                  (before?.outputTokens ?? 0) +
                  (_int(usage['outputTokens']) ?? 0),
            );
          }
        case 'tool/result':
          final message = (data['message'] as Map?)?.cast<String, Object?>();
          final callId =
              '${data['toolCallId'] ?? message?['toolCallId'] ?? ''}';
          final index = toolIndex[callId];
          if (index == null) continue;
          final failed = message?['isError'] == true;
          final output = _text(message?['content']);
          final current = entries[index];
          entries[index] = (
            current.$1,
            _updateTool(
              current.$2,
              output: output,
              status: failed ? ToolStatus.failed : ToolStatus.succeeded,
            ),
          );
        case 'turn/end':
          final turn = _int(data['turn']);
          if (turn == null) continue;
          final index = turnUser[turn];
          if (index == null) continue;
          final current = entries[index].$2;
          if (current is! UserMessageItem) continue;
          final start = turnStart[turn];
          final end = time;
          final reason = (data['reason'] as Map?)?['kind'];
          entries[index] = (
            entries[index].$1,
            current.copyWith(
              worked: start != null && end != null
                  ? Duration(milliseconds: end - start)
                  : null,
              usage: turnUsage[turn],
              stopped: reason != null && reason != 'completed',
            ),
          );
      }
    }
    return DshSession(record: record, entries: entries);
  }

  /// Removes [id] and everything kept with it.
  @override
  Future<void> delete(String id) async {
    final file = _fileOf(id);
    if (file == null) return;
    final directory = file.parent;
    final rootPath = Directory(root).absolute.path;
    if (!p.isWithin(rootPath, directory.absolute.path)) return;
    await directory.delete(recursive: true);
  }

  List<File> _files() {
    final directory = Directory(root);
    if (!directory.existsSync()) return const [];
    return [
      for (final entity in directory.listSync(recursive: true))
        if (entity is File && p.basename(entity.path) == 'session.v4.jsonl')
          entity,
    ];
  }

  File? _fileOf(String id) {
    for (final file in _files()) {
      final record = _summary(file);
      if (record?.id == id) return file;
    }
    return null;
  }

  SessionRecord? _summary(File file) {
    String? id;
    String? cwd;
    int? createdAt;
    int? updatedAt;
    String? title;
    String? firstUser;
    try {
      for (final event in _events(file)) {
        final type = event['type'];
        final data =
            (event['data'] as Map?)?.cast<String, Object?>() ?? const {};
        final time = _int(event['time']);
        if (time != null) updatedAt = time;
        switch (type) {
          case 'session':
            id = event['id'] as String?;
            cwd = event['cwd'] as String?;
            createdAt = _int(event['createdAt']);
          case 'session/title':
            final value = data['title'];
            if (value is String && value.isNotEmpty) title = value;
          case 'user/message':
            final source = (data['source'] as Map?)?.cast<String, Object?>();
            if (firstUser == null && source?['kind'] == 'user') {
              final text = _text(data['content']);
              if (text.isNotEmpty) firstUser = text;
            }
        }
      }
    } on FileSystemException {
      return null;
    }
    if (id == null || cwd == null) return null;
    final updated = updatedAt ?? createdAt ?? 0;
    return SessionRecord(
      id: id,
      title: title ?? _excerpt(firstUser) ?? '(untitled)',
      updatedAt: DateTime.fromMillisecondsSinceEpoch(updated),
      cwd: cwd,
      path: file.path,
    );
  }

  List<Map<String, Object?>> _events(File file) {
    final events = <Map<String, Object?>>[];
    try {
      for (final line in file.readAsLinesSync(encoding: utf8)) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map) events.add(decoded.cast<String, Object?>());
        } on FormatException {
          // A torn tail or a non-JSON line: not an event.
        }
      }
    } on FileSystemException {
      // Unreadable: no events.
    }
    return events;
  }

  String _text(Object? content) {
    if (content is String) return content;
    if (content is! List) return '';
    final buffer = StringBuffer();
    for (final block in content) {
      if (block is! Map) continue;
      final map = block.cast<String, Object?>();
      if (map['type'] == 'text' && map['text'] is String) {
        if (buffer.isNotEmpty) buffer.write('\n');
        buffer.write(map['text']);
      }
    }
    return buffer.toString();
  }

  Map<String, Object?> _arguments(Object? raw) {
    if (raw is Map) return raw.cast<String, Object?>();
    if (raw is! String || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map
          ? decoded.cast<String, Object?>()
          : const <String, Object?>{};
    } on FormatException {
      return const {};
    }
  }

  ChatItem _toolItem(
    String name,
    Map<String, Object?> input, {
    required String output,
    required ToolStatus status,
  }) {
    final command = input['command'];
    if (name == 'pwsh' || name == 'bash' || command is String) {
      return TerminalItem(
        command: command is String ? command : name,
        description: input['description'] as String?,
        output: output,
        status: switch (status) {
          ToolStatus.failed => CommandStatus.failed,
          ToolStatus.running => CommandStatus.running,
          _ => CommandStatus.succeeded,
        },
      );
    }
    final path = input['file_path'] as String? ?? input['path'] as String?;
    final target = path == null ? name : path.split(RegExp(r'[/\\]')).last;
    return ToolCallItem(
      kind: _kind(name),
      target: target,
      path: path,
      detail: input['description'] as String?,
      status: status,
      output: output.isEmpty ? null : output,
      tool: name,
      input: input,
    );
  }

  ChatItem _updateTool(
    ChatItem item, {
    required String output,
    required ToolStatus status,
  }) {
    if (item is TerminalItem) {
      return TerminalItem(
        command: item.command,
        description: item.description,
        output: output,
        status: switch (status) {
          ToolStatus.failed => CommandStatus.failed,
          ToolStatus.running => CommandStatus.running,
          _ => CommandStatus.succeeded,
        },
        startedAt: item.startedAt,
      );
    }
    if (item is ToolCallItem) {
      return ToolCallItem(
        kind: item.kind,
        target: item.target,
        path: item.path,
        detail: item.detail,
        results: item.results,
        label: item.label,
        status: status,
        output: output.isEmpty ? null : output,
        tool: item.tool,
        callId: item.callId,
        input: item.input,
        images: item.images,
        imageFiles: item.imageFiles,
      );
    }
    return item;
  }

  ToolKind _kind(String name) => switch (name) {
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

  String? _excerpt(String? text) {
    if (text == null) return null;
    final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.isEmpty) return null;
    return line.length <= 80 ? line : '${line.substring(0, 79)}…';
  }

  bool _samePath(String a, String b) {
    final left = p.normalize(a);
    final right = p.normalize(b);
    return p.equals(left, right) || left.toLowerCase() == right.toLowerCase();
  }

  DateTime? _date(int? milliseconds) => milliseconds == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(milliseconds);

  int? _int(Object? value) => value is num ? value.toInt() : null;
}

/// Opens the plain-JSONL session store under [root].
DshSessionStore openDshSessionStore(String root) => JsonDshSessionStore(root);
