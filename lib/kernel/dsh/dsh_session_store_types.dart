import '../../chat/chat_models.dart';
import '../agent_kernel.dart';

/// One persisted dsh session, read from its plain v4 JSONL log.
class DshSession {
  const DshSession({required this.record, required this.entries});

  final SessionRecord record;

  /// Ids and items in conversation order, for `HistoryPrepended`.
  final List<(String, ChatItem)> entries;
}

/// A store of dsh sessions, for a `SessionCatalog` and `LoadsHistory`.
abstract interface class DshSessionStore {
  /// The sessions kept here, newest first.
  Future<List<SessionRecord>> sessions();

  /// The sessions of [cwd], newest first.
  Future<List<SessionRecord>> sessionsIn(String cwd);

  /// Every directory with sessions and those sessions, newest first.
  Future<List<ProjectRecord>> projects();

  /// Reads [id]'s conversation, or null when it is not kept here.
  Future<DshSession?> read(String id);

  /// Removes [id] and everything kept with it.
  Future<void> delete(String id);
}

/// The descriptor's session list, backed by a [DshSessionStore].
class DshSessionCatalog implements SessionCatalog {
  const DshSessionCatalog(this.store);

  final DshSessionStore store;

  @override
  Future<List<ProjectRecord>> projects() => store.projects();

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) => store.sessionsIn(cwd);

  @override
  Future<void> delete(String id) => store.delete(id);
}
