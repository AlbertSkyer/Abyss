import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/dispatch/claude_worker_adapter.dart';
import 'package:baocode/dispatch/dispatch_models.dart';
import 'package:baocode/dispatch/dispatch_scheduler.dart';
import 'package:baocode/dispatch/dispatch_store.dart';
import 'package:baocode/dispatch/repo_identity.dart';
import 'package:baocode/usage/usage_capture.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

void main() {
  if (!Platform.isWindows) {
    test('ClaudeWorkerAdapter is Windows-only', () {
      expect(
        () => ClaudeWorkerAdapter(executable: r'C:\x.exe'),
        returnsNormally,
      );
    });
    return;
  }

  late String fixture;
  late Directory scratch;
  late Directory sandbox;
  var repoCount = 0;

  setUpAll(() async {
    final dart = _flutterSdkDart();
    final compiled = Directory.systemTemp.createTempSync('dispatch-worker-exe-');
    addTearDown(() => compiled.deleteSync(recursive: true));
    fixture = p.join(compiled.path, 'worker fixture.exe');
    final result = await Process.run(dart, [
      'compile',
      'exe',
      p.join(
        Directory.current.path,
        'test',
        'dispatch',
        'fixtures',
        'claude_worker_fixture.dart',
      ),
      '-o',
      fixture,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('dispatch-worker-');
    // The adapter writes each attempt under <sandbox>/<taskId>/<attemptId>.
    sandbox = Directory(p.join(scratch.path, 'sandbox'));
  });

  tearDown(() {
    if (scratch.existsSync()) {
      try {
        scratch.deleteSync(recursive: true);
      } on FileSystemException {
        // A late grandchild may still hold a file; the OS temp cleanup wins.
      }
    }
  });

  String tmpOf(String taskId, [String attemptId = 'attempt-1']) {
    final prefix = '$taskId-$attemptId-'
        .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final matches = sandbox
        .listSync()
        .whereType<Directory>()
        .where((entry) => p.basename(entry.path).startsWith(prefix))
        .toList();
    if (matches.length != 1) {
      throw StateError('Expected one attempt sandbox for $prefix');
    }
    return p.join(matches.single.path, 'tmp');
  }

  Directory repo() =>
      Directory(p.join(scratch.path, 'repo-${repoCount++}'))..createSync();

  DispatchTask task(
    Directory project, {
    String taskId = 'task-1',
    DispatchTaskSpec? spec,
  }) => DispatchTask(
    taskId: taskId,
    requestId: 'request-$taskId',
    enqueueSeq: 1,
    title: 'fixture',
    prompt: 'do it',
    projectPath: project.path,
    resourceKey: 'key',
    stage: DispatchStage.implement,
    runState: DispatchRunState.claimed,
    stages: DispatchStage.lightweight,
    activeAttemptId: 'attempt-1',
    spec: spec,
  );

  test('managed profile forces strict empty MCP and no commit tools', () {
    final args = ClaudeWorkerAdapter.managedArguments(r'C:\tmp\empty.json');
    expect(args, contains('--strict-mcp-config'));
    expect(args[args.indexOf('--mcp-config') + 1], r'C:\tmp\empty.json');
    expect(args[args.indexOf('--setting-sources') + 1], '');
    expect(args[args.indexOf('--tools') + 1], 'Read,Edit');
    expect(args[args.indexOf('--permission-mode') + 1], 'acceptEdits');
    expect(args.any((a) => a.contains('mcp__')), isFalse);
    expect(args.join(' '), isNot(contains('Bash')));
    expect(args.join(' ').toLowerCase(), isNot(contains('git')));
    expect(args, isNot(contains('--dangerously-skip-permissions')));
  });

  test('provider environment accepts only explicit provider variables', () {
    expect(
      () => ClaudeWorkerAdapter(
        executable: fixture,
        providerEnvironment: const {'ANTHROPIC_BASE_URL': 'http://127.0.0.1:1'},
      ),
      returnsNormally,
    );
    for (final key in [
      'CLAUDE_CONFIG_DIR',
      'PATH',
      'HOME',
      'USERPROFILE',
      'ANTHROPIC_UNRECOGNIZED',
    ]) {
      expect(
        () => ClaudeWorkerAdapter(
          executable: fixture,
          providerEnvironment: {key: r'C:\escape'},
        ),
        throwsArgumentError,
        reason: key,
      );
    }
  });

  test('provider overrides cannot enable cloud routing or contain NUL', () {
    for (final env in const [
      {'CLAUDE_CODE_USE_BEDROCK': '1'},
      {'CLAUDE_CODE_USE_VERTEX': '1'},
      {'CLAUDE_CODE_USE_FOUNDRY': '1'},
      {'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '0'},
      {'ANTHROPIC_AUTH_TOKEN': 'fake\u0000token'},
    ]) {
      expect(
        () => ClaudeWorkerAdapter(executable: fixture, providerEnvironment: env),
        throwsArgumentError,
      );
    }
  });

  test('rejects .cmd, .bat, relative and missing executables', () async {
    final project = repo();
    for (final path in [
      'claude',
      r'C:\Users\me\claude.cmd',
      r'C:\Users\me\claude.bat',
      r'C:\definitely\missing\claude.exe',
    ]) {
      final adapter = ClaudeWorkerAdapter(
        executable: path,
        sandboxRoot: sandbox,
      );
      await expectLater(
        adapter.start(task(project), (_) async => true),
        throwsArgumentError,
        reason: path,
      );
    }
    expect(
      sandbox.existsSync(),
      isFalse,
      reason: 'validation precedes any sandbox or sentinel creation',
    );
  });

  test(
    'normal completion: result before exit, exit only after the tree is empty',
    () async {
      final project = repo();
      final events = <DispatchEvent>[];
      final adapter = ClaudeWorkerAdapter(
        executable: fixture,
        sandboxRoot: sandbox,
      );
      await adapter.start(task(project), (event) async {
        events.add(event);
        return true;
      });
      await _until(
        () => events.any((e) => e.kind == DispatchEventKind.exited),
        const Duration(seconds: 30),
      );
      final tmp = tmpOf('task-1');
      final probe = _json(p.join(tmp, 'probe.json'));
      final child = _json(p.join(tmp, 'child.json'));
      final grandchild = _json(p.join(tmp, 'grandchild.json'));
      final resultIndex = events.indexWhere(
        (e) => e.kind == DispatchEventKind.result,
      );
      final exitIndex = events.indexWhere(
        (e) => e.kind == DispatchEventKind.exited,
      );
      expect(resultIndex, greaterThanOrEqualTo(0));
      expect(exitIndex, greaterThan(resultIndex));
      expect(events[resultIndex].result?.outcome, DispatchOutcome.success);
      final start = events.firstWhere(
        (e) => e.kind == DispatchEventKind.started,
      );
      expect(start.detail, contains('pid=${probe['pid']}'));
      expect(start.detail, contains('creationTime100ns='));
      // The grandchild lives 2.5 s past the root; by the exit event it is gone.
      expect(_isAlive(probe['pid'] as int), isFalse);
      expect(_isAlive(child['pid'] as int), isFalse);
      expect(_isAlive(grandchild['pid'] as int), isFalse);
      expect(grandchild['inJob'], isTrue);

      final arguments = (probe['arguments'] as List).cast<String>();
      expect(
        arguments,
        containsAll([
          '--strict-mcp-config',
          '--setting-sources',
          '',
          '--permission-mode',
          'acceptEdits',
        ]),
      );
      final mcpPath = arguments[arguments.indexOf('--mcp-config') + 1];
      expect(p.basename(mcpPath), 'empty-mcp.json');
      expect(
        File(mcpPath).readAsStringSync(),
        '{"mcpServers":{}}',
        reason: 'the file handed to --mcp-config is empty',
      );
      final environment =
          (probe['environment'] as Map).cast<String, Object?>();
      expect(environment['ANTHROPIC_API_KEY'], '');
      expect(environment['ANTHROPIC_AUTH_TOKEN'], '');
      expect(environment['ANTHROPIC_BASE_URL'], '');
      expect(environment['CLAUDE_CONFIG_DIR'], contains('config'));
      expect(environment['TEMP'], tmp);
      expect(probe['currentDirectory'], project.path);
      final stdin = jsonDecode(
        File(p.join(tmp, 'stdin.json')).readAsStringSync(),
      ) as String;
      final message = jsonDecode(stdin) as Map<String, Object?>;
      expect(message['type'], 'user');
      final text = ((message['message'] as Map)['content'] as List)
          .cast<Map>()
          .first['text'] as String;
      expect(text, 'do it');
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'managed child receives the frozen contract and approved proxy environment',
    () async {
      final project = repo();
      final events = <DispatchEvent>[];
      const providerEnvironment = {
        'ANTHROPIC_BASE_URL': 'http://127.0.0.1:1',
        'CLAUDE_CODE_SUBAGENT_MODEL': 'test-model',
        'CLAUDE_CODE_SUBAGENT_MODEL_FORCE': '1',
        'CLAUDE_CODE_ALWAYS_ENABLE_EFFORT': '1',
        'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1',
        'ANTHROPIC_CUSTOM_HEADERS': 'x-baocode-session: dispatch:task-1',
        'NO_PROXY': '127.0.0.1,localhost',
        'no_proxy': '127.0.0.1,localhost',
        UsageHeaders.gatewayHintsVariable: '1',
        'CLAUDE_CODE_USE_BEDROCK': '',
        'CLAUDE_CODE_USE_VERTEX': '',
        'CLAUDE_CODE_USE_FOUNDRY': '',
        'ANTHROPIC_SMALL_FAST_MODEL': '',
      };
      final adapter = ClaudeWorkerAdapter(
        executable: fixture,
        sandboxRoot: sandbox,
        providerEnvironment: providerEnvironment,
      );
      expect(adapter.providerEnvironment, providerEnvironment);
      await adapter.start(
        task(
          project,
          spec: DispatchTaskSpec(
            goal: '海堤范围',
            plannedFiles: const ['lib/a.dart'],
            revisions: const ['首轮：补边界测试'],
          ),
        ),
        (event) async {
          events.add(event);
          return true;
        },
      );
      await _until(
        () => events.any((e) => e.kind == DispatchEventKind.exited),
        const Duration(seconds: 30),
      );
      final tmp = tmpOf('task-1');
      final probe = _json(p.join(tmp, 'probe.json'));
      final environment = (probe['environment'] as Map).cast<String, String>();
      for (final MapEntry(:key, :value) in providerEnvironment.entries) {
        // Windows/Dart may normalize the spelling of environment names.
        expect(environment[key.toUpperCase()], value, reason: key);
      }
      expect(environment['CLAUDE_CONFIG_DIR'], p.join(p.dirname(tmp), 'config'));
      final stdin = jsonDecode(
        File(p.join(tmp, 'stdin.json')).readAsStringSync(),
      ) as String;
      final content =
          ((jsonDecode(stdin) as Map)['message'] as Map)['content'] as List;
      final prompt = (content.first as Map)['text'] as String;
      expect(prompt, startsWith('# 任务契约'));
      expect(prompt, contains('lib/a.dart'));
      expect(prompt, contains('首轮：补边界测试'));
      expect(prompt, endsWith('do it'));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'cancel kills the whole tree including a long-lived grandchild',
    () async {
      final project = repo();
      // Marker files select a 30 s grandchild and suppress the result.
      File(p.join(project.path, 'fixture-long-grandchild')).createSync();
      File(p.join(project.path, 'fixture-no-result')).createSync();
      final events = <DispatchEvent>[];
      final adapter = ClaudeWorkerAdapter(
        executable: fixture,
        sandboxRoot: sandbox,
      );
      final bound = task(project);
      await adapter.start(bound, (event) async {
        events.add(event);
        return true;
      });
      final tmp = tmpOf('task-1');
      await _until(
        () => File(p.join(tmp, 'grandchild.json')).existsSync(),
        const Duration(seconds: 30),
      );
      final probe = _json(p.join(tmp, 'probe.json'));
      final child = _json(p.join(tmp, 'child.json'));
      final grandchild = _json(p.join(tmp, 'grandchild.json'));
      await _until(
        () =>
            _isAlive(child['pid'] as int) &&
            _isAlive(grandchild['pid'] as int),
        const Duration(seconds: 10),
      );
      await adapter.cancel(bound.taskId, bound.activeAttemptId!);
      expect(events.where((e) => e.kind == DispatchEventKind.result), isEmpty);
      expect(events.map((e) => e.kind), contains(DispatchEventKind.uncertain));
      expect(events.last.kind, DispatchEventKind.exited,
        reason: 'cancel emits exit only after proving the tree empty');
      await _until(
        () =>
            !_isAlive(probe['pid'] as int) &&
            !_isAlive(child['pid'] as int) &&
            !_isAlive(grandchild['pid'] as int),
        const Duration(seconds: 5),
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  for (final variant in ['no-result', 'no-init', 'exit-3', 'control-request']) {
    test('protocol $variant fails closed without exit completion', () async {
      final project = repo();
      File(p.join(project.path, 'fixture-$variant')).createSync();
      final adapter = ClaudeWorkerAdapter(executable: fixture, sandboxRoot: sandbox);
      final events = <DispatchEvent>[];
      await adapter.start(task(project), (event) async {
        events.add(event);
        return true;
      });
      await _until(() => events.any((e) => e.kind == DispatchEventKind.uncertain),
        const Duration(seconds: 15));
      expect(events.where((e) => e.kind == DispatchEventKind.exited), isEmpty);
      if (variant != 'exit-3') {
        expect(events.where((e) => e.kind == DispatchEventKind.result), isEmpty);
      }
      await adapter.cancel('task-1', 'attempt-1');
    });
  }

  test('duplicate start is reserved and pre-launch cancellation runs no PE', () async {
    final project = repo();
    final adapter = ClaudeWorkerAdapter(executable: fixture, sandboxRoot: sandbox);
    final bound = task(project);
    final events = <DispatchEvent>[];
    final starting = adapter.start(bound, (event) async {
      events.add(event);
      return true;
    });
    final duplicate = adapter.start(bound, (_) async => true);
    await expectLater(duplicate, throwsStateError);
    await adapter.cancel(bound.taskId, bound.activeAttemptId!);
    await starting;
    expect(events.where((e) => e.kind == DispatchEventKind.started), isEmpty);
    expect(events.where((e) => e.kind == DispatchEventKind.result), isEmpty);
    expect(events.last.kind, DispatchEventKind.uncertain);
    final sentinels = sandbox.existsSync()
        ? sandbox.listSync(recursive: true).where((e) => p.basename(e.path) == 'probe.json')
        : const <FileSystemEntity>[];
    expect(sentinels, isEmpty);
  });

  test('throwing started callback kills the newly owned tree', () async {
    final project = repo();
    final adapter = ClaudeWorkerAdapter(executable: fixture, sandboxRoot: sandbox);
    int? rootPid;
    final events = <DispatchEvent>[];
    await adapter.start(task(project), (event) async {
      events.add(event);
      if (event.kind == DispatchEventKind.started) {
        rootPid = int.parse(RegExp(r'pid=(\d+)').firstMatch(event.detail!)![1]!);
        throw StateError('fixture persistence failure');
      }
      return true;
    });
    await _until(() => events.any((e) => e.kind == DispatchEventKind.uncertain),
      const Duration(seconds: 15));
    expect(rootPid, isNotNull);
    expect(_isAlive(rootPid!), isFalse);
    expect(events.where((e) => e.kind == DispatchEventKind.result), isEmpty);
    await adapter.cancel('task-1', 'attempt-1');
  });

  test('cancel after result never releases scheduler lease as success', () async {
    final project = repo();
    File(p.join(project.path, 'fixture-long-grandchild')).createSync();
    final adapter = ClaudeWorkerAdapter(executable: fixture, sandboxRoot: sandbox);
    final scheduler = DispatchScheduler(store: SerialDispatchStore.memory(),
      identity: _Identity(), worker: adapter);
    await scheduler.start();
    final queued = await scheduler.enqueue(requestId: 'cancel-result', title: 'cancel',
      prompt: 'work', projectPath: project.path);
    await scheduler.settle();
    await _until(() async => (await scheduler.tasks()).single.runState == DispatchRunState.finalizing,
      const Duration(seconds: 15));
    final running = (await scheduler.tasks()).single;
    await adapter.cancel(queued.taskId, running.activeAttemptId!);
    final cancelled = (await scheduler.tasks()).single;
    expect(cancelled.runState, DispatchRunState.unknown);
    expect(cancelled.stage, DispatchStage.implement);
    expect(cancelled.activeAttemptId, running.activeAttemptId);
  });

  test('a rejected launch leaves no sentinel and starts nothing', () async {
    final project = repo();
    final adapter = ClaudeWorkerAdapter(
      executable: p.join(scratch.path, 'missing.exe'),
      sandboxRoot: sandbox,
    );
    final events = <DispatchEvent>[];
    await expectLater(
      adapter.start(task(project), (event) async {
        events.add(event);
        return true;
      }),
      throwsArgumentError,
    );
    expect(events, isEmpty);
    expect(sandbox.existsSync(), isFalse);
  });

  test(
    'scheduler + adapter: the same repository waits on the lease, no Router',
    () async {
      final project = repo();
      final adapter = ClaudeWorkerAdapter(
        executable: fixture,
        sandboxRoot: sandbox,
      );
      final scheduler = DispatchScheduler(
        store: await SerialDispatchStore.openJson(
          Directory(p.join(scratch.path, 'journal')),
        ),
        identity: _Identity(),
        worker: adapter,
      );
      await scheduler.start();
      final first = await scheduler.enqueue(
        requestId: 'r1',
        title: 'first',
        prompt: 'run it',
        projectPath: project.path,
      );
      final second = await scheduler.enqueue(
        requestId: 'r2',
        title: 'second',
        prompt: 'run it next',
        projectPath: project.path,
      );
      await scheduler.settle();
      var tasks = await scheduler.tasks();
      expect(
        tasks.firstWhere((t) => t.taskId == first.taskId).runState,
        isNot(DispatchRunState.queued),
      );
      final blocked = tasks.firstWhere((t) => t.taskId == second.taskId);
      expect(blocked.runState, DispatchRunState.queued);
      expect(blocked.blockingTaskTitle, 'first');
      await _until(
        () async =>
            (await scheduler.tasks())
                .firstWhere((t) => t.taskId == first.taskId)
                .runState ==
            DispatchRunState.idle,
        const Duration(seconds: 40),
      );
      tasks = await scheduler.tasks();
      final done = tasks.firstWhere((t) => t.taskId == first.taskId);
      expect(done.stage, DispatchStage.humanReview);
      await scheduler.settle();
      final waiting = (await scheduler.tasks()).firstWhere(
        (t) => t.taskId == second.taskId,
      );
      expect(waiting.activeAttemptId, isNull);
      expect(waiting.waitingReason, '等待「first」释放仓库');
      // Tree exit alone does not release the work order's reservation.
      await scheduler.cancelTask(first.taskId);
      await _until(
        () async =>
            (await scheduler.tasks())
                .firstWhere((t) => t.taskId == second.taskId)
                .activeAttemptId !=
            null,
        const Duration(seconds: 40),
      );
      final next = (await scheduler.tasks())
          .firstWhere((t) => t.taskId == second.taskId);
      expect(next.activeAttemptId, isNot(first.activeAttemptId));
      // Scheduler-assigned ids: task-<seq>, attempt-<n>.
      await _until(
        () {
          try {
            return File(p.join(tmpOf('task-2', next.activeAttemptId!), 'probe.json')).existsSync();
          } on StateError {
            return false; // Claimed, but start has not created its sandbox yet.
          }
        },
        const Duration(seconds: 30),
      );
      await adapter.cancel(second.taskId, next.activeAttemptId!);
      // After cancellation the second attempt must be in manual verification,
      // holding the repository lease: nothing is silently re-dispatched.
      final after = (await scheduler.tasks())
          .firstWhere((t) => t.taskId == second.taskId);
      expect(after.runState, DispatchRunState.unknown);
      expect(after.activeAttemptId, next.activeAttemptId);
    },
    timeout: const Timeout(Duration(seconds: 150)),
  );

  test(
    'host crash proves KILL_ON_JOB_CLOSE ends the whole managed tree',
    () async {
      final tree = Directory(p.join(scratch.path, 'tree'))..createSync();
      final host = await Process.start(fixture, ['host', tree.path]);
      addTearDown(host.kill);
      final info = await _jsonFile(p.join(tree.path, 'host.json'));
      final child = await _jsonFile(p.join(tree.path, 'child.json'));
      final grandchild = await _jsonFile(p.join(tree.path, 'grandchild.json'));
      final hostPid = info['hostPid'] as int;
      final workerPid = info['workerPid'] as int;
      final childPid = child['pid'] as int;
      final grandchildPid = grandchild['pid'] as int;
      expect(_isAlive(workerPid), isTrue);
      expect(_isAlive(childPid), isTrue);
      expect(_isAlive(grandchildPid), isTrue);
      expect(grandchild['inJob'], isTrue);
      // Kill only this test's temporary host, never a tree member.
      host.kill(ProcessSignal.sigkill);
      await host.exitCode;
      expect(_isAlive(hostPid), isFalse);
      await _until(
        () =>
            !_isAlive(workerPid) &&
            !_isAlive(childPid) &&
            !_isAlive(grandchildPid),
        const Duration(seconds: 10),
      );
      // KILL_ON_JOB_CLOSE ended root, child AND grandchild.
      expect(_isAlive(workerPid), isFalse);
      expect(_isAlive(childPid), isFalse);
      expect(_isAlive(grandchildPid), isFalse);

      // A restart must keep the unfinished lease locked and mark the task
      // unknown instead of re-dispatching it.
      final journal = Directory(p.join(scratch.path, 'journal'));
      final project = repo();
      var store = await SerialDispatchStore.openJson(journal);
      // Freeze the crash window: a claimed attempt with start intent, as if
      // the host died after launching and before any report. (No live
      // scheduler exists for this state, so nothing can race it.)
      await store.transaction((tx) {
        final seq = tx.nextSequence();
        final attempt = tx.nextAttemptId();
        final pending = DispatchTask(
          taskId: 'task-crash',
          requestId: 'crash',
          enqueueSeq: seq,
          title: 'crash',
          prompt: 'was running',
          projectPath: project.path,
          resourceKey: 'key',
          stage: DispatchStage.implement,
          runState: DispatchRunState.claimed,
          stages: DispatchStage.lightweight,
          activeAttemptId: attempt,
        );
        expect(
          tx.claim(
            'key',
            DispatchLease(
              taskId: pending.taskId,
              attemptId: attempt,
              startIntent: true,
            ),
          ),
          isTrue,
        );
        tx.putTask(pending);
      });
      store = await SerialDispatchStore.openJson(journal);
      final restartedWorker = _RecordingWorker();
      final scheduler = DispatchScheduler(
        store: store,
        identity: _Identity(),
        worker: restartedWorker,
      );
      await scheduler.start(previousOwnerConfirmedExited: true);
      await scheduler.settle();
      final recovered = (await scheduler.tasks()).single;
      expect(recovered.runState, DispatchRunState.unknown);
      expect(recovered.activeAttemptId, 'attempt-1');
      expect(restartedWorker.starts, isEmpty, reason: 'never re-dispatch');
      // The lease is still held, so a successor cannot start.
      final waiting = await scheduler.enqueue(
        requestId: 'after-crash',
        title: 'after',
        prompt: 'must wait',
        projectPath: project.path,
      );
      await scheduler.settle();
      final queued = (await scheduler.tasks())
          .firstWhere((t) => t.taskId == waiting.taskId);
      expect(queued.runState, DispatchRunState.queued);
      expect(queued.blockingTaskTitle, 'crash');
      expect(restartedWorker.starts, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}

final class _RecordingWorker implements DispatchWorkerAdapter {
  final starts = <String>[];

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    starts.add(task.taskId);
  }
}

final class _Identity implements RepoIdentityResolver {
  @override
  Future<String> resolve(String path) async => 'key';
}

String _flutterSdkDart() {
  final configFile = File(
    p.join(Directory.current.path, '.dart_tool', 'package_config.json'),
  );
  final config = jsonDecode(configFile.readAsStringSync()) as Map<String, Object?>;
  final flutterTest = (config['packages'] as List)
      .cast<Map<String, Object?>>()
      .singleWhere((entry) => entry['name'] == 'flutter_test');
  final root = configFile.uri
      .resolve(flutterTest['rootUri'] as String)
      .toFilePath();
  final flutterRoot = p.dirname(p.dirname(p.normalize(root)));
  return p.join(flutterRoot, 'bin', 'cache', 'dart-sdk', 'bin', 'dart.exe');
}

Map<String, Object?> _json(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;

Future<Map<String, Object?>> _jsonFile(String path) async {
  final file = File(path);
  final deadline = Stopwatch()..start();
  while (true) {
    if (file.existsSync()) {
      try {
        return _json(path);
      } on FormatException {
        // Still being written.
      }
    }
    if (deadline.elapsed > const Duration(seconds: 10)) {
      throw TimeoutException('$path did not appear');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> _until(
  FutureOr<bool> Function() condition,
  Duration timeout,
) async {
  final deadline = Stopwatch()..start();
  while (!await condition()) {
    if (deadline.elapsed > timeout) {
      throw TimeoutException('Condition not met', timeout);
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

bool _isAlive(int pid) {
  if (pid <= 0) return false;
  final handle = OpenProcess(PROCESS_SYNCHRONIZE, false, pid);
  if (handle.value.isNull) return false;
  try {
    return WaitForSingleObject(handle.value, 0).value == WAIT_TIMEOUT;
  } finally {
    CloseHandle(handle.value);
  }
}
