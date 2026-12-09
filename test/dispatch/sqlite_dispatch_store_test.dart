import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_scheduler.dart';
import 'package:baocode/dispatch/dispatch_store.dart';
import 'package:baocode/dispatch/repo_identity.dart';
import 'package:baocode/dispatch/sqlite_dispatch_store.dart';

class _Identity implements RepoIdentityResolver {
  @override
  Future<String> resolve(String projectPath) async => projectPath;
}

class _Worker implements DispatchWorkerAdapter {
  final runs = <({DispatchTask task, DispatchReport report})>[];

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    runs.add((task: task, report: report));
    await report((
      attemptId: task.activeAttemptId,
      kind: DispatchEventKind.started,
      detail: 'sqlite-test-worker',
      result: null,
    ));
  }
}

const _success = (
  outcome: DispatchOutcome.success,
  error: null,
  commitHash: null,
);

Future<void> _finish(({DispatchTask task, DispatchReport report}) run) async {
  expect(
    await run.report((
      attemptId: run.task.activeAttemptId,
      kind: DispatchEventKind.result,
      detail: null,
      result: _success,
    )),
    isTrue,
  );
  expect(
    await run.report((
      attemptId: run.task.activeAttemptId,
      kind: DispatchEventKind.exited,
      detail: null,
      result: null,
    )),
    isTrue,
  );
}

void main() {
  late Directory scratch;
  late String databasePath;
  late SqliteDispatchStore store;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('dispatch-sqlite-');
    databasePath = p.join(scratch.path, 'dispatch.sqlite3');
    store = await SqliteDispatchStore.open(databasePath);
  });

  tearDown(() async {
    await store.close();
    await scratch.delete(recursive: true);
  });

  DispatchTask task({
    required String id,
    required int sequence,
    String resource = 'repo-a',
    DispatchRunState state = DispatchRunState.queued,
    String? attempt,
    DispatchTaskSpec? spec,
  }) => DispatchTask(
    taskId: 'task-$id',
    requestId: 'request-$id',
    enqueueSeq: sequence,
    title: 'Task $id',
    prompt: 'Do $id',
    projectPath: resource,
    resourceKey: resource,
    stage: DispatchStage.implement,
    runState: state,
    stages: DispatchStage.lightweight,
    activeAttemptId: attempt,
    spec: spec,
    history: ['created'],
  );

  test('opens a real WAL database with durable PRAGMAs and fixed sidecars', () {
    expect(store.databasePath, databasePath);
    expect(store.journalMode, 'wal');
    expect(store.synchronous, 2);
    expect(store.foreignKeysEnabled, 1);
    expect(store.busyTimeoutMilliseconds, 25);
  });

  test('persists all task and lease fields and reopens them', () async {
    final spec = DispatchTaskSpec(
      goal: 'persist contract',
      plannedFiles: const ['lib/dispatch'],
      scopeMode: DispatchScopeMode.strict,
      acceptanceCriteria: const ['tests'],
      revisions: const ['first review'],
    );
    await store.transaction((tx) {
      final sequence = tx.nextSequence();
      final attempt = tx.nextAttemptId();
      final claimed = task(
        id: 'one',
        sequence: sequence,
        state: DispatchRunState.claimed,
        attempt: attempt,
        spec: spec,
      );
      expect(
        tx.claim(
          'repo-a',
          DispatchLease(taskId: claimed.taskId, attemptId: attempt),
        ),
        isTrue,
      );
      tx.putTask(claimed);
    });
    final original = (await store.transaction((tx) => tx.task('task-one')))!;
    await store.close();
    store = await SqliteDispatchStore.open(databasePath);
    final restored = await store.transaction((tx) => tx.task(original.taskId));
    expect(restored?.toJson(), isNotNull);
    expect(restored?.spec?.toJson(), spec.toJson());
    expect(restored?.activeAttemptId, 'attempt-1');
    expect(
      (await store.transaction((tx) => tx.lease('repo-a')))?.taskId,
      original.taskId,
    );
  });

  test(
    'transaction callback throws and rolls back counters and rows',
    () async {
      await expectLater(
        store.transaction<void>((tx) {
          tx.nextSequence();
          tx.putTask(task(id: 'rolled-back', sequence: 1));
          throw StateError('abort');
        }),
        throwsStateError,
      );
      expect(await store.transaction((tx) => tx.nextSequence()), 1);
      expect(await store.transaction((tx) => tx.tasks), isEmpty);
    },
  );

  test(
    'unique request, resource lease, and attempt owner conditions are enforced',
    () async {
      await store.transaction((tx) {
        tx.putTask(task(id: 'one', sequence: tx.nextSequence()));
        tx.putTask(
          task(id: 'two', sequence: tx.nextSequence(), resource: 'repo-b'),
        );
      });
      // A duplicate request id is a constraint violation, not an overwrite.
      await expectLater(
        store.transaction((tx) {
          tx.putTask(
            DispatchTask(
              taskId: 'task-duplicate',
              requestId: 'request-one',
              enqueueSeq: tx.nextSequence(),
              title: 'duplicate',
              prompt: 'duplicate',
              projectPath: 'repo-c',
              resourceKey: 'repo-c',
              stage: DispatchStage.implement,
              runState: DispatchRunState.queued,
              stages: DispatchStage.lightweight,
            ),
          );
        }),
        throwsA(
          isA<DispatchStoreException>().having(
            (error) => error.failure,
            'failure',
            DispatchStoreFailure.constraint,
          ),
        ),
      );
      // A duplicate queue number likewise rolls the whole transaction back.
      await expectLater(
        store.transaction((tx) {
          tx.putTask(
            DispatchTask(
              taskId: 'task-numbered',
              requestId: 'request-numbered',
              enqueueSeq: 1,
              title: 'numbered',
              prompt: 'numbered',
              projectPath: 'repo-c',
              resourceKey: 'repo-c',
              stage: DispatchStage.implement,
              runState: DispatchRunState.queued,
              stages: DispatchStage.lightweight,
            ),
          );
        }),
        throwsA(
          isA<DispatchStoreException>().having(
            (error) => error.failure,
            'failure',
            DispatchStoreFailure.constraint,
          ),
        ),
      );
      expect(await store.transaction((tx) => tx.task('task-numbered')), isNull);
      // One lease per repository; ownership conditions are taskId + attemptId.
      expect(
        await store.transaction((tx) {
          final attempt = tx.nextAttemptId();
          final existing = tx.task('task-one')!;
          tx.putTask(
            existing.copyWith(
              runState: DispatchRunState.claimed,
              activeAttemptId: () => attempt,
            ),
          );
          return tx.claim(
            'repo-a',
            DispatchLease(taskId: 'task-one', attemptId: attempt),
          );
        }),
        isTrue,
      );
      expect(
        await store.transaction(
          (tx) => tx.claim(
            'repo-a',
            const DispatchLease(taskId: 'task-one', attemptId: 'attempt-9'),
          ),
        ),
        isFalse,
      );
      expect(
        await store.transaction(
          (tx) => tx.updateLease(
            'repo-a',
            const DispatchLease(taskId: 'task-one', attemptId: 'attempt-wrong'),
          ),
        ),
        isFalse,
      );
      expect(
        await store.transaction(
          (tx) => tx.release('repo-a', 'other', 'attempt-1'),
        ),
        isFalse,
      );
      // Releasing the lease while the task still holds its attempt is an
      // invariant violation, caught before COMMIT and rolled back.
      await expectLater(
        store.transaction(
          (tx) => tx.release('repo-a', 'task-one', 'attempt-1'),
        ),
        throwsStateError,
      );
      expect(
        await store.transaction((tx) {
          final task = tx.task('task-one')!;
          tx.putTask(
            task.copyWith(
              runState: DispatchRunState.queued,
              activeAttemptId: () => null,
            ),
          );
          return tx.release('repo-a', 'task-one', 'attempt-1');
        }),
        isTrue,
      );
    },
  );

  test(
    'scheduler state transitions and send-back spec revisions survive reopen',
    () async {
      final worker = _Worker();
      final scheduler = DispatchScheduler(
        store: store,
        identity: _Identity(),
        worker: worker,
      );
      await scheduler.start();
      final spec = DispatchTaskSpec(
        goal: 'goal',
        plannedFiles: const ['lib/a.dart'],
      );
      final queued = await scheduler.enqueue(
        requestId: 'scheduler-request',
        title: 'scheduler task',
        prompt: 'implement',
        projectPath: 'repo-a',
        stages: DispatchStage.standard,
        spec: spec,
      );
      await scheduler.skip(queued.taskId);
      await scheduler.settle();
      await _finish(worker.runs.single);
      await scheduler.settle();
      expect((await scheduler.tasks()).single.stage, DispatchStage.aiReview);
      await scheduler.queueStage(queued.taskId);
      await scheduler.settle();
      await _finish(worker.runs.last);
      await scheduler.settle();
      await scheduler.sendBack(queued.taskId, 'fix boundary');
      await scheduler.settle();
      final retried = (await scheduler.tasks()).single;
      expect(retried.runState, DispatchRunState.running);
      expect(retried.spec?.revisions, ['fix boundary']);

      await store.close();
      store = await SqliteDispatchStore.open(databasePath);
      final reopened = await store.transaction((tx) => tx.task(queued.taskId));
      expect(reopened?.spec?.revisions, ['fix boundary']);
      expect(reopened?.activeAttemptId, retried.activeAttemptId);
    },
  );

  test('unknown schema version, non-empty unversioned file, and corrupt file refuse', () async {
    await store.close();
    final schemaDb = sqlite3.open(databasePath);
    schemaDb.execute('PRAGMA user_version = 99');
    schemaDb.close();
    await expectLater(
      SqliteDispatchStore.open(databasePath),
      throwsA(
        isA<DispatchStoreException>().having(
          (error) => error.failure,
          'failure',
          DispatchStoreFailure.unsupportedSchema,
        ),
      ),
    );
    await scratch.delete(recursive: true);
    scratch = await Directory.systemTemp.createTemp('dispatch-sqlite-corrupt-');
    databasePath = p.join(scratch.path, 'dispatch.sqlite3');
    File(databasePath).writeAsStringSync('not sqlite');
    await expectLater(
      SqliteDispatchStore.open(databasePath),
      throwsA(isA<DispatchStoreException>()),
    );
    final nonEmpty = p.join(scratch.path, 'non-empty.sqlite3');
    final raw = sqlite3.open(nonEmpty);
    raw.execute('CREATE TABLE unrelated (id INTEGER)');
    raw.close();
    await expectLater(
      SqliteDispatchStore.open(nonEmpty),
      throwsA(
        isA<DispatchStoreException>().having(
          (error) => error.failure,
          'failure',
          DispatchStoreFailure.corrupt,
        ),
      ),
    );
  });

  test('two real processes contend, back off, and a fresh process sees committed state', () async {
    final fixture = await _buildFixture(scratch);
    // Two fresh processes concurrently migrate an uninitialized database.
    final newPath = p.join(scratch.path, 'new.sqlite3');
    final opens = await Future.wait([
      for (var i = 0; i < 2; i++)
        Process.run(fixture, [
          'count',
          newPath,
          p.join(scratch.path, 'open-$i.json'),
        ], workingDirectory: scratch.path),
    ]);
    for (final result in opens) {
      expect(result.exitCode, 0, reason: '${result.stdout} ${result.stderr}');
    }
    final migrated = sqlite3.open(newPath);
    try {
      expect(migrated.userVersion, SqliteDispatchStore.schemaVersion);
    } finally {
      migrated.close();
    }
    // A task the writer process updates through the store.
    await store.transaction(
      (tx) => tx.putTask(task(id: 'writer', sequence: tx.nextSequence())),
    );
    await store.transaction((tx) {
      for (final (id, resource) in [
        ('race-1', 'same-resource'),
        ('race-2', 'same-resource'),
        ('independent', 'other-resource'),
      ]) {
        tx.putTask(
          task(id: id, sequence: tx.nextSequence(), resource: resource),
        );
      }
    });
    final release = p.join(scratch.path, 'release');
    final holderReport = p.join(scratch.path, 'holder.json');
    final writerReport = p.join(scratch.path, 'writer.json');
    final writerGo = p.join(scratch.path, 'writer-go');
    // The writer process opens the real store first; migration and PRAGMAs
    // run unconstrained.
    final writer = await Process.start(fixture, [
      'open-then-write',
      databasePath,
      writerReport,
      'task-writer',
      writerGo,
    ]);
    final writerReady = await _waitForReportOrExit(
      writerReport,
      writer,
      (data) => data['opened'] == true,
    );
    expect(
      writerReady,
      isNotNull,
      reason: File(writerReport).existsSync()
          ? File(writerReport).readAsStringSync()
          : '$writerReport never appeared',
    );
    // Another process holds the write lock; then the writer's transaction
    // starts. The store must replay it on SQLITE_BUSY until the holder
    // releases, then commit.
    final holder = await Process.start(fixture, [
      'hold-write',
      databasePath,
      holderReport,
      release,
      '8000',
    ]);
    await _waitForFile(holderReport);
    expect(jsonDecode(File(holderReport).readAsStringSync())['locked'], true);
    File(writerGo).writeAsStringSync('go');
    // Give the writer time to hit the lock and enter its retry loop.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    File(release).writeAsStringSync('release');
    expect(await holder.exitCode, 0);
    expect(
      await writer.exitCode,
      0,
      reason: File(writerReport).existsSync()
          ? File(writerReport).readAsStringSync()
          : '$writerReport never appeared',
    );
    final writerResult =
        jsonDecode(File(writerReport).readAsStringSync()) as Map;
    expect(writerResult['outcome'], 'committed');
    expect(writerResult['busyRetries'], greaterThan(0));

    // Two claimants race for one resource while a third claims another.
    final claimReports = <File>[];
    final claimGo = p.join(scratch.path, 'claim-go');
    final contenders = <Future<Process>>[];
    for (final (id, resource) in [
      ('race-1', 'same-resource'),
      ('race-2', 'same-resource'),
      ('independent', 'other-resource'),
    ]) {
      final report = File(p.join(scratch.path, '$id.json'));
      claimReports.add(report);
      contenders.add(
        Process.start(fixture, [
          'store-claim',
          databasePath,
          report.path,
          resource,
          'task-$id',
          claimGo,
        ]),
      );
    }
    final processes = await Future.wait(contenders);
    for (final report in claimReports) {
      await _waitForFile(report.path);
    }
    // All three stores are open and waiting; release them together.
    File(claimGo).writeAsStringSync('go');
    expect(
      await Future.wait(processes.map((process) => process.exitCode)),
      everyElement(0),
      reason: claimReports
          .map(
            (file) => file.existsSync()
                ? file.readAsStringSync()
                : '${file.path}: none',
          )
          .join('\n'),
    );
    final reports = claimReports
        .map((file) => jsonDecode(file.readAsStringSync()) as Map)
        .toList();
    expect(
      reports.take(2).where((report) => report['claimed'] == true),
      hasLength(1),
    );
    expect(reports.last['claimed'], isTrue);
    expect(reports.map((report) => report['pid']).toSet(), hasLength(3));

    // Reopen in a fresh process; both resources still have a live lease.
    await store.close();
    final countReport = p.join(scratch.path, 'count.json');
    final counter = await Process.run(fixture, [
      'count',
      databasePath,
      countReport,
    ], workingDirectory: scratch.path);
    expect(counter.exitCode, 0, reason: '${counter.stdout}\n${counter.stderr}');
    final count = jsonDecode(File(countReport).readAsStringSync()) as Map;
    final tasks = (count['tasks'] as List).cast<Map>();
    expect(
      tasks.singleWhere(
        (task) => task['taskId'] == 'task-writer',
      )['historyLast'],
      'verifier ${writerResult['pid']}',
    );
    final leases = (count['leases'] as List).cast<Map>();
    expect(leases, hasLength(2));
    expect(leases.map((lease) => lease['attemptId']).toSet(), hasLength(2));
    expect(
      leases.map((lease) => lease['taskId']),
      contains('task-independent'),
    );
    expect(tasks.where((task) => task['runState'] == 'claimed'), hasLength(2));
  });

  test(
    'process exits without close; restart reconciles intent and keeps lease',
    () async {
      final fixture = await _buildFixture(scratch);
      await store.transaction((tx) {
        tx.putTask(task(id: 'restart', sequence: tx.nextSequence()));
        tx.putTask(task(id: 'successor', sequence: tx.nextSequence()));
      });
      await store.close();
      final result = await Process.run(fixture, [
        'commit-then-interrupt',
        databasePath,
        p.join(scratch.path, 'interrupt.json'),
        'task-restart',
      ], workingDirectory: scratch.path);
      expect(result.exitCode, 71, reason: '${result.stdout} ${result.stderr}');
      expect(File('$databasePath-wal').existsSync(), isTrue);
      store = await SqliteDispatchStore.open(databasePath);
      final worker = _Worker();
      final scheduler = DispatchScheduler(
        store: store,
        identity: _Identity(),
        worker: worker,
      );
      await scheduler.start(previousOwnerConfirmedExited: true);
      await scheduler.settle();
      expect(worker.runs, isEmpty);
      final tasks = await scheduler.tasks();
      expect(tasks.map((task) => task.runState), [
        DispatchRunState.unknown,
        DispatchRunState.queued,
      ]);
      expect(
        await store.transaction((tx) => tx.lease('repo-a')?.startIntent),
        isTrue,
      );
    },
  );

  test(
    'reopen rejects inconsistent persisted state and leaves it intact',
    () async {
      await store.transaction(
        (tx) => tx.putTask(task(id: 'bad', sequence: tx.nextSequence())),
      );
      await store.close();
      final raw = sqlite3.open(databasePath);
      try {
        raw.execute('UPDATE dispatch_counters SET value = 0 WHERE name = ?', [
          'sequence',
        ]);
        await expectLater(
          SqliteDispatchStore.open(databasePath),
          throwsStateError,
        );
        expect(
          raw.select('SELECT task_id FROM dispatch_tasks').single['task_id'],
          'task-bad',
        );
      } finally {
        raw.close();
      }
    },
  );

  test('escaped transactions and closing stores cannot write', () async {
    final tx = await store.transaction((tx) => tx);
    expect(tx.nextSequence, throwsStateError);
    final closing = store.close();
    await expectLater(
      store.transaction((tx) => tx.nextSequence()),
      throwsA(isA<DispatchStoreException>()),
    );
    await closing;
  });
}

Future<String> _buildFixture(Directory scratch) async {
  final root = Directory.current.path;
  final dart = p.join(
    Platform.environment['FLUTTER_ROOT']!,
    'bin',
    'cache',
    'dart-sdk',
    'bin',
    Platform.isWindows ? 'dart.exe' : 'dart',
  );
  final output = p.join(scratch.path, 'fixture');
  final result = await Process.run(dart, [
    'build',
    'cli',
    '--target',
    p.join(root, 'test', 'dispatch', 'fixtures', 'sqlite_store_fixture.dart'),
    '-o',
    output,
  ], workingDirectory: root);
  if (result.exitCode != 0) {
    fail('Could not build SQLite fixture: ${result.stdout}\n${result.stderr}');
  }
  final executable = p.join(
    output,
    'bundle',
    'bin',
    Platform.isWindows ? 'sqlite_store_fixture.exe' : 'sqlite_store_fixture',
  );
  expect(File(executable).existsSync(), isTrue);
  return executable;
}

Future<void> _waitForFile(String path) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!File(path).existsSync()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $path');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// Waits until [path] parses as a report matching [ready] (the fixture
/// renames a temporary file into place, so a readable file is a finished one).
/// Returns the report, or null if [process] exited first.
Future<Map<String, Object?>?> _waitForReportOrExit(
  String path,
  Process process,
  bool Function(Map<String, Object?> data) ready,
) async {
  var exited = false;
  unawaited(process.exitCode.then((_) => exited = true));
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (true) {
    try {
      final data = jsonDecode(File(path).readAsStringSync());
      if (data is Map<String, Object?> && ready(data)) return data;
    } on FileSystemException {
      // Not yet.
    } on FormatException {
      // Not yet.
    }
    if (exited) {
      // Give a report written just before exit one more look.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      try {
        final data = jsonDecode(File(path).readAsStringSync());
        if (data is Map<String, Object?> && ready(data)) return data;
      } on FileSystemException {
        return null;
      } on FormatException {
        return null;
      }
      return null;
    }
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $path');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
