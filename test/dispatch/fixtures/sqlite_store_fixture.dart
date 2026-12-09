// A separate OS process for sqlite_dispatch_store_test.dart's dual-process
// tests. It opens the same SQLite database file the test process opened and
// contends for its write lock, through the real SqliteDispatchStore (except
// `hold-write`, which needs a raw connection to keep a transaction open).
// It never launches the app, uses no user configuration, and only touches the
// database path and report path it is given. Build it with
// `dart build cli --target ...` so the sqlite3 build hook's code asset is
// bundled beside it.
import 'dart:convert';
import 'dart:io';

import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_store.dart';
import 'package:baocode/dispatch/sqlite_dispatch_store.dart';
import 'package:sqlite3/sqlite3.dart';

/// Bounds every busy wait to a finite time; the test asserts on the report.
const _busyTimeoutMs = 150;

Future<void> main(List<String> args) async {
  final mode = args[0];
  final database = args[1];
  final reportPath = args[2];
  final report = <String, Object?>{'mode': mode, 'pid': pid};
  try {
    switch (mode) {
      case 'hold-write':
        // Locks the database for writes on a raw connection by touching a
        // counter (a legal row every store can read), announces it, and holds
        // until [releasePath] appears (or gives up after holdMs).
        final releasePath = args[3];
        final holdMs = int.parse(args[4]);
        final db = sqlite3.open(database);
        try {
          db.execute('PRAGMA busy_timeout = $_busyTimeoutMs');
          db.execute('BEGIN IMMEDIATE');
          db.execute(
            "UPDATE dispatch_counters SET value = value WHERE name = 'attempt'",
          );
          report['locked'] = true;
          _write(reportPath, report);
          final deadline = DateTime.now().add(Duration(milliseconds: holdMs));
          while (!File(releasePath).existsSync() &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          if (db.autocommit) throw StateError('lock lost before release');
          db.execute('COMMIT');
        } on SqliteException catch (error) {
          report['holdError'] = '${error.resultCode}: ${error.message}';
          if (!db.autocommit) db.execute('ROLLBACK');
          rethrow;
        } finally {
          db.close();
        }
        report['released'] = true;
        _write(reportPath, report);
      case 'open-then-write':
        // Opens the store, announces it, waits for the [go] file, then runs
        // one real store transaction while another process holds the write
        // lock. The store's own busy retry must carry it through.
        final taskId = args[3];
        final go = args[4];
        final store = await SqliteDispatchStore.open(
          database,
          busyTimeout: const Duration(milliseconds: _busyTimeoutMs),
        );
        try {
          report['opened'] = true;
          _write(reportPath, report);
          await _waitFor(go);
          final before = store.busyRetryCount;
          await store.transaction((tx) {
            final task = tx.task(taskId);
            if (task == null) throw StateError('missing $taskId');
            tx.putTask(
              task.copyWith(historyEntry: 'verifier ${report['pid']}'),
            );
          });
          report
            ..['outcome'] = 'committed'
            ..['busyRetries'] = store.busyRetryCount - before;
        } finally {
          await store.close();
        }
        _write(reportPath, report);
      case 'store-claim':
        // Races other processes to claim [resourceKey] for [taskId] through
        // the real store: only one process may win the lease. [go] holds the
        // shared start file all contenders wait for.
        final resourceKey = args[3];
        final taskId = args[4];
        final go = args[5];
        final store = await SqliteDispatchStore.open(
          database,
          busyTimeout: const Duration(milliseconds: _busyTimeoutMs),
        );
        try {
          report['opened'] = true;
          _write(reportPath, report);
          await _waitFor(go);
          report['claimed'] = await store.transaction((tx) {
            final task = tx.task(taskId)!;
            final attempt = tx.nextAttemptId();
            if (!tx.claim(
              resourceKey,
              DispatchLease(taskId: taskId, attemptId: attempt),
            )) {
              return false;
            }
            tx.putTask(
              task.copyWith(
                runState: DispatchRunState.claimed,
                activeAttemptId: () => attempt,
              ),
            );
            return true;
          });
        } finally {
          await store.close();
        }
        _write(reportPath, report);
      case 'commit-then-interrupt':
        final store = await SqliteDispatchStore.open(database);
        await store.transaction((tx) {
          final task = tx.task(args[3])!;
          final attempt = tx.nextAttemptId();
          if (!tx.claim(
            task.resourceKey,
            DispatchLease(
              taskId: task.taskId,
              attemptId: attempt,
              startIntent: true,
            ),
          )) {
            throw StateError('Could not claim crash fixture');
          }
          tx.putTask(
            task.copyWith(
              runState: DispatchRunState.running,
              activeAttemptId: () => attempt,
            ),
          );
        });
        _write(reportPath, report);
        // Deliberately skip connection shutdown and checkpoint on exit.
        exit(71);
      case 'count':
        // Reads the committed state back through a fresh process.
        final store = await SqliteDispatchStore.open(database);
        try {
          await store.transaction((tx) {
            report['tasks'] = [
              for (final task in tx.tasks)
                {
                  'taskId': task.taskId,
                  'runState': task.runState.name,
                  'attempt': task.activeAttemptId,
                  'historyLast': task.history.lastOrNull,
                },
            ];
            report['leases'] = [
              for (final lease in tx.leases)
                {
                  'taskId': lease.taskId,
                  'attemptId': lease.attemptId,
                  'startIntent': lease.startIntent,
                },
            ];
          });
          report['counted'] = true;
        } finally {
          await store.close();
        }
        _write(reportPath, report);
      default:
        throw ArgumentError.value(mode, 'mode');
    }
  } catch (error, stackTrace) {
    report['error'] = '$error';
    report['stack'] = '$stackTrace';
    _write(reportPath, report);
    exitCode = 3;
  }
}

Future<void> _waitFor(String path) async {
  final timer = Stopwatch()..start();
  while (!File(path).existsSync()) {
    if (timer.elapsed > const Duration(seconds: 12)) {
      throw StateError('Timed out waiting for $path');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void _write(String path, Map<String, Object?> report) {
  final temp = File('$path.tmp');
  temp.writeAsStringSync(jsonEncode(report), flush: true);
  temp.renameSync(path);
}
