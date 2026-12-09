import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'dispatch_models.dart';
import 'dispatch_store.dart';

/// Why a [SqliteDispatchStore] refused to open or run a transaction.
enum DispatchStoreFailure {
  /// The configured database path is not a fixed absolute file path.
  configuration,

  /// A connection setting or the WAL journal mode was refused.
  open,

  /// The database file is not a SQLite database, or failed SQLite's checks.
  corrupt,

  /// The file holds a schema this build does not know how to migrate.
  unsupportedSchema,

  /// A statement or commit broke a declared constraint.
  constraint,

  /// Another connection kept the write lock beyond the bounded retries.
  busy,

  /// Reading or writing the database file failed.
  io,

  /// SQLite rejected a statement for another reason.
  database,

  /// The store was closed, or closed itself after an unrecoverable failure.
  closed,
}

class DispatchStoreException implements Exception {
  DispatchStoreException(this.failure, this.message, {this.cause});

  final DispatchStoreFailure failure;
  final String message;
  final Object? cause;

  @override
  String toString() {
    final suffix = cause == null ? '' : ' ($cause)';
    return 'DispatchStoreException(${failure.name}): $message$suffix';
  }
}

/// The cross-process Dispatch queue store: one fixed SQLite database file,
/// hosted with the `sqlite3` package's Dart build hook (a bundled code asset).
///
/// The database file, its `-wal` and `-shm` files always live in the given
/// directory; this store never falls back to an in-memory database, never
/// deletes WAL/SHM files to break a lock, and never looks a `sqlite3.dll` up
/// through the current directory or the PATH.
///
/// Every connection verifies `journal_mode=wal`, `synchronous=FULL`,
/// `foreign_keys=ON` and a finite `busy_timeout` before the schema is touched.
/// The schema is migrated inside `BEGIN IMMEDIATE`, so concurrent processes
/// serialize; an unknown or newer `user_version`, a database that is not a
/// Dispatch store, a corrupt file and I/O failures all refuse explicitly
/// without replacing the file or discarding any of its data.
///
/// [transaction] runs the callback inside one short `BEGIN IMMEDIATE`
/// transaction: the callback's writes and the invariants checked just before
/// `COMMIT` are durable before the future completes, and no write transaction
/// is held while a Worker runs. When SQLite reports `SQLITE_BUSY` the whole
/// transaction is rolled back, the callback is invoked again in a new
/// transaction (so it must be replayable and must not perform non-database
/// side effects), after a bounded exponential backoff.
final class SqliteDispatchStore implements DispatchStore {
  SqliteDispatchStore._(
    this._database,
    this.databasePath,
    this._busyTimeout,
    this._maxBusyRetries,
    this._retryBaseDelay,
    this._retryMaxDelay,
  );

  /// The schema this build reads and writes (`PRAGMA user_version`).
  static const int schemaVersion = 1;

  static const String _sequenceCounter = 'sequence';
  static const String _attemptCounter = 'attempt';

  /// Opens (creating if needed) the Dispatch database at [databasePath].
  ///
  /// The path must be absolute and local; `:memory:`, URIs, relative paths
  /// and Windows UNC/device paths are refused. The caller must provide a
  /// directory on a local filesystem with WAL support. [busyTimeout] bounds how long SQLite
  /// itself waits for a lock; [maxBusyRetries] bounds how often a whole
  /// transaction is replayed after `SQLITE_BUSY`.
  static Future<SqliteDispatchStore> open(
    String databasePath, {
    Duration busyTimeout = const Duration(milliseconds: 25),
    int maxBusyRetries = 12,
    Duration retryBaseDelay = const Duration(milliseconds: 10),
    Duration retryMaxDelay = const Duration(milliseconds: 400),
  }) async {
    if (busyTimeout.inMilliseconds < 1 || busyTimeout.inMilliseconds > 1000) {
      throw ArgumentError.value(
        busyTimeout,
        'busyTimeout',
        'must be 1–1000 ms',
      );
    }
    if (maxBusyRetries < 0) {
      throw ArgumentError.value(
        maxBusyRetries,
        'maxBusyRetries',
        'must be >= 0',
      );
    }
    if (retryBaseDelay <= Duration.zero || retryMaxDelay < retryBaseDelay) {
      throw ArgumentError('Invalid dispatch store retry delays');
    }
    final path = _validatePath(databasePath);
    final Database database;
    try {
      database = sqlite3.open(path);
    } on SqliteException catch (error) {
      throw _translate(error, 'opening the database file');
    }
    final store = SqliteDispatchStore._(
      database,
      path,
      busyTimeout,
      maxBusyRetries,
      retryBaseDelay,
      retryMaxDelay,
    );
    try {
      await store._initialize();
    } catch (error) {
      store._fail(error);
      rethrow;
    }
    return store;
  }

  static String _validatePath(String databasePath) {
    if (databasePath.isEmpty ||
        databasePath == ':memory:' ||
        databasePath.toLowerCase().startsWith('file:')) {
      throw DispatchStoreException(
        DispatchStoreFailure.configuration,
        'The dispatch store needs a fixed database file, not "$databasePath"',
      );
    }
    if (!p.isAbsolute(databasePath)) {
      throw DispatchStoreException(
        DispatchStoreFailure.configuration,
        'The dispatch database path must be absolute: "$databasePath"',
      );
    }
    final path = p.normalize(databasePath);
    if (Platform.isWindows && !RegExp(r'^[A-Za-z]:\\').hasMatch(path)) {
      throw DispatchStoreException(
        DispatchStoreFailure.configuration,
        'The dispatch database must be on a local drive: "$databasePath"',
      );
    }
    if (FileSystemEntity.isDirectorySync(path)) {
      throw DispatchStoreException(
        DispatchStoreFailure.configuration,
        'The dispatch database path is a directory: "$path"',
      );
    }
    try {
      Directory(p.dirname(path)).createSync(recursive: true);
    } on FileSystemException catch (error) {
      throw DispatchStoreException(
        DispatchStoreFailure.io,
        'Could not create the dispatch database directory for "$path"',
        cause: error,
      );
    }
    return path;
  }

  final Database _database;

  /// The absolute database file this store opened.
  final String databasePath;

  final Duration _busyTimeout;
  final int _maxBusyRetries;
  final Duration _retryBaseDelay;
  final Duration _retryMaxDelay;

  Future<void> _tail = Future<void>.value();
  int _busyRetryCount = 0;
  bool _closed = false;
  Future<void>? _closing;
  Object? _failure;

  /// How often a transaction or connection step was replayed because SQLite
  /// reported busy. Diagnostic only.
  int get busyRetryCount => _busyRetryCount;

  /// The connection's journal mode, as SQLite reports it (`wal` once open).
  String get journalMode {
    _requireOpen();
    return _scalarString('PRAGMA journal_mode', 'reading the journal mode');
  }

  /// `PRAGMA synchronous` for this connection (`2` is FULL).
  int get synchronous {
    _requireOpen();
    return _scalarInt('PRAGMA synchronous', 'reading synchronous');
  }

  /// Whether foreign key enforcement is on for this connection (`1` when on).
  int get foreignKeysEnabled {
    _requireOpen();
    return _scalarInt('PRAGMA foreign_keys', 'reading foreign_keys');
  }

  /// The connection's busy timeout, in milliseconds.
  int get busyTimeoutMilliseconds {
    _requireOpen();
    return _scalarInt('PRAGMA busy_timeout', 'reading busy_timeout');
  }

  Future<void> _initialize() async {
    await _runWithRetries('setting a finite busy timeout', () {
      _step('setting a finite busy timeout', () {
        _database.execute(
          'PRAGMA busy_timeout = ${_busyTimeout.inMilliseconds}',
        );
        final applied = _scalarInt('PRAGMA busy_timeout', 'busy_timeout');
        if (applied != _busyTimeout.inMilliseconds) {
          throw DispatchStoreException(
            DispatchStoreFailure.open,
            'SQLite answered busy_timeout $applied instead of '
            '${_busyTimeout.inMilliseconds}',
          );
        }
      });
    });
    // Refuse foreign files before changing their persistent journal mode.
    await _runWithRetries('checking the schema before enabling WAL', () {
      _step('checking the schema before enabling WAL', _checkVersion);
    });
    final mode = await _runWithRetries('enabling WAL', () {
      return _step('enabling WAL', () {
        final rows = _database.select('PRAGMA journal_mode = WAL');
        return rows.isEmpty ? '' : '${rows.first.values.first}'.toLowerCase();
      });
    });
    if (mode != 'wal') {
      throw DispatchStoreException(
        DispatchStoreFailure.open,
        'SQLite answered journal_mode "$mode" instead of "wal"; the dispatch '
        'store requires a WAL database it can write',
      );
    }
    await _runWithRetries('requiring synchronous=FULL', () {
      _step('requiring synchronous=FULL', () {
        _database.execute('PRAGMA synchronous = FULL');
        final applied = _scalarInt('PRAGMA synchronous', 'synchronous');
        if (applied != 2) {
          throw DispatchStoreException(
            DispatchStoreFailure.open,
            'SQLite answered synchronous $applied instead of FULL (2)',
          );
        }
      });
    });
    await _runWithRetries('enabling foreign keys', () {
      _step('enabling foreign keys', () {
        _database.execute('PRAGMA foreign_keys = ON');
        final applied = _scalarInt('PRAGMA foreign_keys', 'foreign_keys');
        if (applied != 1) {
          throw DispatchStoreException(
            DispatchStoreFailure.open,
            'SQLite did not enable foreign key enforcement',
          );
        }
      });
    });
    await _runWithRetries('migrating the dispatch schema', () {
      _step('migrating the dispatch schema', _migrate);
    });
    await _runWithRetries('checking the database file', () {
      _step('checking the database file', () {
        final rows = _database
            .select('PRAGMA quick_check(1)')
            .map((row) => row.values.first)
            .toList();
        if (rows.length != 1 || rows.single != 'ok') {
          throw DispatchStoreException(
            DispatchStoreFailure.corrupt,
            'SQLite quick_check reported: ${rows.join('; ')}',
          );
        }
      });
    });
  }

  /// Creates or verifies the schema inside `BEGIN IMMEDIATE`. Callers retry
  /// the whole step on busy, so every branch re-reads `user_version`.
  void _migrate() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (_checkVersion() == 0) {
        _createSchema();
        _database.userVersion = schemaVersion;
      }
      _validateState();
      _database.execute('COMMIT');
    } catch (error) {
      try {
        if (!_database.autocommit) _database.execute('ROLLBACK');
      } catch (rollbackError) {
        _fail(rollbackError);
      }
      rethrow;
    }
  }

  int _checkVersion() {
    // Read version and schema together, so a concurrent first migration can
    // never look like an unversioned, nonempty file.
    final row = _database
        .select(
          'SELECT user_version, EXISTS(SELECT 1 FROM sqlite_schema) AS nonempty '
          'FROM pragma_user_version',
        )
        .single;
    final version = row['user_version'] as int;
    if (version != 0 && version != schemaVersion) {
      throw DispatchStoreException(
        DispatchStoreFailure.unsupportedSchema,
        'Unsupported dispatch schema version $version (expected $schemaVersion)',
      );
    }
    if (version == 0 && row['nonempty'] != 0) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'Refusing to adopt a nonempty unversioned SQLite database',
      );
    }
    if (version == 0) return 0;
    if (!_hasSchema()) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'Dispatch schema version $version is missing required tables',
      );
    }
    for (final counter in [_sequenceCounter, _attemptCounter]) {
      _counter(counter);
    }
    return version;
  }

  void _createSchema() {
    for (final statement in _schema) {
      _database.execute(statement);
    }
  }

  bool _hasSchema() =>
      _database
          .select(
            "SELECT name FROM sqlite_schema WHERE type = 'table' AND name IN "
            "('dispatch_tasks', 'dispatch_leases', 'dispatch_counters')",
          )
          .length ==
      3;

  /// One schema step per entry. `dispatch_tasks.active_attempt_id` mirrors
  /// the held run states of `DispatchRunState`; changing either requires a
  /// schema version bump.
  static const List<String> _schema = [
    '''
CREATE TABLE dispatch_tasks (
  task_id TEXT PRIMARY KEY NOT NULL,
  request_id TEXT NOT NULL UNIQUE,
  enqueue_seq INTEGER NOT NULL UNIQUE CHECK (enqueue_seq > 0),
  resource_key TEXT NOT NULL,
  run_state TEXT NOT NULL,
  stage TEXT NOT NULL,
  active_attempt_id TEXT,
  task_json TEXT NOT NULL,
  CHECK (
    (active_attempt_id IS NULL) =
    (run_state NOT IN ('claimed', 'running', 'waitingUser', 'finalizing',
                       'unknown'))
  )
) STRICT''',
    'CREATE INDEX dispatch_tasks_resource '
        'ON dispatch_tasks (resource_key)',
    '''
CREATE TABLE dispatch_leases (
  resource_key TEXT PRIMARY KEY NOT NULL,
  task_id TEXT NOT NULL REFERENCES dispatch_tasks (task_id)
    ON DELETE RESTRICT ON UPDATE RESTRICT DEFERRABLE INITIALLY DEFERRED,
  attempt_id TEXT NOT NULL UNIQUE,
  lease_json TEXT NOT NULL
) STRICT''',
    '''
CREATE TABLE dispatch_counters (
  name TEXT PRIMARY KEY NOT NULL,
  value INTEGER NOT NULL CHECK (value >= 0)
) STRICT''',
    "INSERT INTO dispatch_counters (name, value) VALUES "
        "('$_sequenceCounter', 0), ('$_attemptCounter', 0)",
  ];

  @override
  Future<T> transaction<T>(T Function(DispatchTransaction tx) action) {
    if (_closing != null) {
      return Future.error(
        DispatchStoreException(
          DispatchStoreFailure.closed,
          'The dispatch store is closing',
        ),
      );
    }
    final operation = _tail.then(
      (_) => _runWithRetries(
        'running a dispatch transaction',
        () => _runOnce(action),
      ),
    );
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  T _runOnce<T>(T Function(DispatchTransaction tx) action) {
    _requireOpen();
    try {
      _database.execute('BEGIN IMMEDIATE');
    } on SqliteException catch (error) {
      if (_isBusy(error)) throw const _BusyConflict();
      final translated = _translate(error, 'beginning a dispatch transaction');
      _fail(translated);
      throw translated;
    }
    final transaction = _SqliteTransaction(this);
    try {
      transaction._startingSequence = _counter(_sequenceCounter);
      final value = action(transaction);
      if (value is Future) {
        throw ArgumentError(
          'Dispatch transaction callback must be synchronous',
        );
      }
      transaction._end();
      _validateState();
      _database.execute('COMMIT');
      return value;
    } on SqliteException catch (error, stackTrace) {
      _rollback();
      if (_isBusy(error)) throw const _BusyConflict();
      final translated = _translate(error, 'running a dispatch transaction');
      if (translated.failure != DispatchStoreFailure.constraint) {
        _fail(translated);
      }
      Error.throwWithStackTrace(translated, stackTrace);
    } catch (error, stackTrace) {
      _rollback();
      if (error is DispatchStoreException &&
          error.failure == DispatchStoreFailure.corrupt) {
        _fail(error);
      }
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      transaction._end();
    }
  }

  Future<T> _runWithRetries<T>(String operation, T Function() body) async {
    var delay = _retryBaseDelay;
    for (var attempt = 0; ; attempt++) {
      _requireOpen();
      try {
        return body();
      } on _BusyConflict {
        if (attempt >= _maxBusyRetries) {
          throw DispatchStoreException(
            DispatchStoreFailure.busy,
            'SQLite stayed busy while $operation after $attempt retries',
          );
        }
        _busyRetryCount++;
        await Future<void>.delayed(delay);
        final doubled = delay * 2;
        delay = doubled > _retryMaxDelay ? _retryMaxDelay : doubled;
      }
    }
  }

  T _step<T>(String operation, T Function() body) {
    try {
      return body();
    } on SqliteException catch (error) {
      if (_isBusy(error)) throw const _BusyConflict();
      throw _translate(error, operation);
    }
  }

  void _rollback() {
    try {
      if (!_database.autocommit) _database.execute('ROLLBACK');
    } catch (error) {
      _fail(error);
    }
  }

  /// Stops serving transactions for good: the connection is closed and every
  /// later call fails closed instead of guessing whether a write landed.
  void _fail(Object error) {
    _failure ??= error;
    if (_closed) return;
    _closed = true;
    try {
      _database.close();
    } catch (_) {
      // The original failure is what callers need to see.
    }
  }

  void _requireOpen() {
    if (_closed) {
      final cause = _failure;
      throw DispatchStoreException(
        DispatchStoreFailure.closed,
        cause == null
            ? 'The dispatch store is closed'
            : 'The dispatch store closed after an unrecoverable failure',
        cause: cause,
      );
    }
  }

  /// Closes the connection after the transactions already queued finish.
  /// Later calls fail closed; the database file is not deleted.
  Future<void> close() => _closing ??= _tail.then((_) {
    if (_closed) return;
    _closed = true;
    try {
      _database.close();
    } catch (error) {
      _failure ??= error;
    }
  });

  void _validateState() {
    validateDispatchState(
      tasks: _readTasks(),
      leases: _readLeases(),
      sequence: _counter(_sequenceCounter),
      attempt: _counter(_attemptCounter),
    );
  }

  List<DispatchTask> _readTasks() => [
    for (final row in _database.select(
      '$_taskSelect ORDER BY enqueue_seq, task_id',
    ))
      _decodeTaskRow(row),
  ];

  static const String _taskSelect =
      'SELECT task_id, request_id, enqueue_seq, resource_key, run_state, '
      'stage, active_attempt_id, task_json FROM dispatch_tasks';

  Map<String, DispatchLease> _readLeases() => {
    for (final row in _database.select(
      'SELECT resource_key, task_id, attempt_id, lease_json FROM dispatch_leases',
    ))
      row['resource_key'] as String: _decodeLeaseRow(row),
  };

  DispatchTask _decodeTaskRow(Row row) {
    try {
      final data = jsonDecode(row['task_json'] as String);
      if (data is! Map<String, dynamic>) {
        throw const FormatException('task JSON is not an object');
      }
      final task = DispatchTask.fromJson(data);
      if (task.taskId != row['task_id'] ||
          task.requestId != row['request_id'] ||
          task.enqueueSeq != row['enqueue_seq'] ||
          task.resourceKey != row['resource_key'] ||
          task.runState.name != row['run_state'] ||
          task.stage.name != row['stage'] ||
          task.activeAttemptId != row['active_attempt_id']) {
        throw const FormatException('task row and JSON disagree');
      }
      return task;
    } on DispatchStoreException {
      rethrow;
    } catch (error) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'Unreadable dispatch task row',
        cause: error,
      );
    }
  }

  DispatchLease _decodeLeaseRow(Row row) {
    try {
      final data = jsonDecode(row['lease_json'] as String);
      if (data is! Map<String, dynamic>) {
        throw const FormatException('lease JSON is not an object');
      }
      final lease = DispatchLease.fromJson(data);
      if (lease.taskId != row['task_id'] ||
          lease.attemptId != row['attempt_id']) {
        throw const FormatException('lease row and JSON disagree');
      }
      return lease;
    } on DispatchStoreException {
      rethrow;
    } catch (error) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'Unreadable dispatch lease row',
        cause: error,
      );
    }
  }

  int _counter(String name) {
    final rows = _database.select(
      'SELECT value FROM dispatch_counters WHERE name = ?',
      [name],
    );
    if (rows.length != 1) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'The dispatch counter "$name" is missing',
      );
    }
    final value = rows.single.values.first;
    if (value is! int || value < 0) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'The dispatch counter "$name" is unreadable: $value',
      );
    }
    return value;
  }

  int _nextSequenceValue() => _bumpCounter(_sequenceCounter);

  String _nextAttemptValue() => 'attempt-${_bumpCounter(_attemptCounter)}';

  /// Reads the counter back after the increment, so concurrent processes
  /// (which write through `BEGIN IMMEDIATE`) never share a number.
  int _bumpCounter(String name) {
    _database.execute(
      'UPDATE dispatch_counters SET value = value + 1 WHERE name = ?',
      [name],
    );
    if (_database.updatedRows != 1) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'The dispatch counter "$name" is missing',
      );
    }
    return _counter(name);
  }

  void _putTaskRow(DispatchTask task) {
    _database.execute(
      'INSERT INTO dispatch_tasks (task_id, request_id, enqueue_seq, '
      'resource_key, run_state, stage, active_attempt_id, task_json) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT (task_id) DO UPDATE SET '
      'request_id = excluded.request_id, '
      'enqueue_seq = excluded.enqueue_seq, '
      'resource_key = excluded.resource_key, '
      'run_state = excluded.run_state, stage = excluded.stage, '
      'active_attempt_id = excluded.active_attempt_id, '
      'task_json = excluded.task_json',
      [
        task.taskId,
        task.requestId,
        task.enqueueSeq,
        task.resourceKey,
        task.runState.name,
        task.stage.name,
        task.activeAttemptId,
        jsonEncode(task.toJson()),
      ],
    );
  }

  bool _claimRow(String resourceKey, DispatchLease lease) {
    _database.execute(
      'INSERT INTO dispatch_leases '
      '(resource_key, task_id, attempt_id, lease_json) VALUES (?, ?, ?, ?) '
      'ON CONFLICT (resource_key) DO NOTHING',
      [resourceKey, lease.taskId, lease.attemptId, jsonEncode(lease.toJson())],
    );
    return _database.updatedRows == 1;
  }

  bool _updateLeaseRow(String resourceKey, DispatchLease lease) {
    _database.execute(
      'UPDATE dispatch_leases SET lease_json = ? WHERE resource_key = ? '
      'AND task_id = ? AND attempt_id = ?',
      [jsonEncode(lease.toJson()), resourceKey, lease.taskId, lease.attemptId],
    );
    return _database.updatedRows == 1;
  }

  bool _releaseRow(String resourceKey, String taskId, String attemptId) {
    _database.execute(
      'DELETE FROM dispatch_leases WHERE resource_key = ? '
      'AND task_id = ? AND attempt_id = ?',
      [resourceKey, taskId, attemptId],
    );
    return _database.updatedRows == 1;
  }

  int _scalarInt(String sql, String operation) {
    final rows = _step(operation, () => _database.select(sql));
    if (rows.length != 1) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'SQLite answered $operation with ${rows.length} rows',
      );
    }
    final value = rows.single.values.first;
    if (value is! int) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'SQLite answered $operation with "$value"',
      );
    }
    return value;
  }

  String _scalarString(String sql, String operation) {
    final rows = _step(operation, () => _database.select(sql));
    if (rows.length != 1) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'SQLite answered $operation with ${rows.length} rows',
      );
    }
    final value = rows.single.values.first;
    if (value is! String) {
      throw DispatchStoreException(
        DispatchStoreFailure.corrupt,
        'SQLite answered $operation with "$value"',
      );
    }
    return value;
  }
}

final class _BusyConflict implements Exception {
  const _BusyConflict();
}

bool _isBusy(SqliteException error) =>
    error.resultCode == SqlError.SQLITE_BUSY ||
    error.resultCode == SqlError.SQLITE_LOCKED;

DispatchStoreException _translate(SqliteException error, String operation) {
  final failure = switch (error.resultCode) {
    SqlError.SQLITE_CORRUPT ||
    SqlError.SQLITE_NOTADB => DispatchStoreFailure.corrupt,
    SqlError.SQLITE_BUSY || SqlError.SQLITE_LOCKED => DispatchStoreFailure.busy,
    SqlError.SQLITE_CONSTRAINT => DispatchStoreFailure.constraint,
    SqlError.SQLITE_IOERR ||
    SqlError.SQLITE_CANTOPEN ||
    SqlError.SQLITE_READONLY ||
    SqlError.SQLITE_FULL => DispatchStoreFailure.io,
    _ => DispatchStoreFailure.database,
  };
  return DispatchStoreException(
    failure,
    'SQLite failed while $operation',
    cause: error,
  );
}

final class _SqliteTransaction implements DispatchTransaction {
  _SqliteTransaction(this._activeStore);

  /// Cleared when the transaction commits or rolls back; a callback that
  /// kept this object can no longer reach the connection.
  SqliteDispatchStore? _activeStore;
  SqliteDispatchStore get _store =>
      _activeStore ?? (throw StateError('Dispatch transaction has ended'));

  void _end() => _activeStore = null;

  @override
  List<DispatchTask> get tasks => _store._readTasks();

  @override
  List<DispatchLease> get leases => _store._readLeases().values.toList();

  @override
  DispatchTask? task(String taskId) {
    final rows = _store._database.select(
      '${SqliteDispatchStore._taskSelect} '
      'WHERE task_id = ?',
      [taskId],
    );
    return rows.isEmpty ? null : _store._decodeTaskRow(rows.single);
  }

  @override
  DispatchTask? request(String requestId) {
    final rows = _store._database.select(
      '${SqliteDispatchStore._taskSelect} '
      'WHERE request_id = ?',
      [requestId],
    );
    return rows.isEmpty ? null : _store._decodeTaskRow(rows.single);
  }

  @override
  DispatchLease? lease(String resourceKey) {
    final rows = _store._database.select(
      'SELECT resource_key, task_id, attempt_id, lease_json '
      'FROM dispatch_leases WHERE resource_key = ?',
      [resourceKey],
    );
    return rows.isEmpty ? null : _store._decodeLeaseRow(rows.single);
  }

  @override
  int nextSequence() => _store._nextSequenceValue();

  @override
  String nextAttemptId() => _store._nextAttemptValue();

  @override
  void putTask(DispatchTask task) {
    final previous = this.task(task.taskId);
    if (task.enqueueSeq != previous?.enqueueSeq &&
        task.enqueueSeq <= _startingSequence) {
      throw DispatchStoreException(
        DispatchStoreFailure.constraint,
        'A changed enqueue sequence must be newly allocated',
      );
    }
    _store._putTaskRow(task);
  }

  late final int _startingSequence;

  @override
  bool claim(String resourceKey, DispatchLease lease) =>
      _store._claimRow(resourceKey, lease);

  @override
  bool updateLease(String resourceKey, DispatchLease lease) =>
      _store._updateLeaseRow(resourceKey, lease);

  @override
  bool release(String resourceKey, String taskId, String attemptId) =>
      _store._releaseRow(resourceKey, taskId, attemptId);
}
