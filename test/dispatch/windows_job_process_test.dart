import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/dispatch/windows_job_process.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

void main() {
  if (!Platform.isWindows) {
    test('WindowsJobProcess is Windows-only', () {
      expect(
        () => WindowsJobProcess.start(executable: r'C:\x.exe'),
        throwsUnsupportedError,
      );
    });
    return;
  }

  late Directory scratch;
  late String fixture;
  late String dart;
  late Directory compiledFixture;
  final jobs = <WindowsJobProcess>[];

  setUpAll(() async {
    fixture = p.join(
      Directory.current.path,
      'test',
      'dispatch',
      'fixtures',
      'windows_job_fixture.dart',
    );
    final packageConfig = File(
      p.join(Directory.current.path, '.dart_tool', 'package_config.json'),
    );
    final config =
        jsonDecode(packageConfig.readAsStringSync()) as Map<String, Object?>;
    final flutterTest = (config['packages'] as List)
        .cast<Map<String, Object?>>()
        .singleWhere((entry) => entry['name'] == 'flutter_test');
    final flutterTestRoot = packageConfig.uri
        .resolve(flutterTest['rootUri'] as String)
        .toFilePath();
    final flutterRoot = p.dirname(p.dirname(p.normalize(flutterTestRoot)));
    dart = p.join(flutterRoot, 'bin', 'cache', 'dart-sdk', 'bin', 'dart.exe');
    expect(File(dart).existsSync(), isTrue);
    compiledFixture = Directory.systemTemp.createTempSync(
      'dispatch-job-target-',
    );
    addTearDown(() => compiledFixture.deleteSync(recursive: true));
    final output = p.join(compiledFixture.path, 'job fixture.exe');
    final result = await Process.run(dart, [
      'compile',
      'exe',
      fixture,
      '-o',
      output,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    dart = output;
  });

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('dispatch-job-');
  });

  tearDown(() async {
    for (final job in jobs) {
      await job.dispose();
    }
    jobs.clear();
    scratch.deleteSync(recursive: true);
  });

  test(
    'root exit with a grandchild still live: count stays > 0 until tree exit',
    () async {
      final job = _start(jobs, dart, scratch, 'natural');
      final child = await _childInfo(scratch);
      expect(child['inJob'], isTrue, reason: 'inherited job boundary');
      final childPid = child['pid'] as int;
      await _until(() => job.hasRootExited, const Duration(seconds: 5));
      expect(job.hasRootExited, isTrue);
      final afterRoot = job.queryActiveProcessCount();
      final childAlive = _isAlive(childPid);
      // ignore: avoid_print
      print(
        'root ${job.pid} exited; ActiveProcesses=$afterRoot; '
        'grandchild $childPid alive=$childAlive',
      );
      expect(afterRoot, greaterThan(0));
      expect(childAlive, isTrue);
      await expectLater(
        job.waitForTreeExit(timeout: const Duration(milliseconds: 50)),
        throwsA(isA<TimeoutException>()),
      );
      expect(job.queryActiveProcessCount(), greaterThan(0));

      final elapsed = Stopwatch()..start();
      await job.waitForTreeExit(
        pollInterval: const Duration(milliseconds: 25),
        timeout: const Duration(seconds: 5),
      );
      elapsed.stop();
      final remaining = job.queryActiveProcessCount();
      final aliveAfter = _isAlive(childPid);
      // ignore: avoid_print
      print(
        'waitForTreeExit returned after ${elapsed.elapsedMilliseconds} ms; '
        'ActiveProcesses=$remaining; grandchild alive=$aliveAfter; '
        'root creationTime=${job.creationTime100ns}',
      );
      expect(remaining, 0);
      expect(aliveAfter, isFalse);
      // The grandchild lives 1.5 s; early root-only release would return fast.
      expect(elapsed.elapsed, greaterThan(const Duration(milliseconds: 700)));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'terminateTree cancels the whole tree, leaving no orphan grandchild',
    () async {
      final job = _start(jobs, dart, scratch, 'long');
      final child = await _childInfo(scratch);
      final childPid = child['pid'] as int;
      expect(job.queryActiveProcessCount(), greaterThanOrEqualTo(2));

      final elapsed = Stopwatch()..start();
      await job.terminateTree(
        pollInterval: const Duration(milliseconds: 20),
        timeout: const Duration(seconds: 5),
      );
      elapsed.stop();
      final remaining = job.queryActiveProcessCount();
      final rootAlive = _isAlive(job.pid);
      final childAlive = _isAlive(childPid);
      // ignore: avoid_print
      print(
        'terminateTree returned after ${elapsed.elapsedMilliseconds} ms; '
        'ActiveProcesses=$remaining; root alive=$rootAlive; '
        'grandchild $childPid alive=$childAlive',
      );
      expect(remaining, 0);
      expect(rootAlive, isFalse);
      expect(childAlive, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('a child requesting breakaway is refused by the job', () async {
    final job = _start(jobs, dart, scratch, 'breakaway');
    final result = await _jsonFile(scratch, 'breakaway.json');
    // ignore: avoid_print
    print(
      'CREATE_BREAKAWAY_FROM_JOB result: created=${result['created']} '
      'error=${result['error']}',
    );
    expect(result['created'], isFalse);
    expect(result['error'], ERROR_ACCESS_DENIED);
    await job.waitForTreeExit(timeout: const Duration(seconds: 5));
    expect(job.queryActiveProcessCount(), 0);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('dispose stops a live tree and is idempotent', () async {
    final job = _start(jobs, dart, scratch, 'long');
    final child = await _childInfo(scratch);
    await job.dispose();
    await job.dispose();
    expect(_isAlive(job.pid), isFalse);
    expect(_isAlive(child['pid'] as int), isFalse);
    expect(job.queryActiveProcessCount, throwsStateError);
  });

  test(
    'native argv preserves empty, Unicode, quotes and trailing slashes',
    () async {
      const arguments = ['', '空 格', 'quote"here', 'trail\\', 'slash\\"quote'];
      final job = WindowsJobProcess.start(
        executable: dart,
        arguments: ['child', scratch.path, '30000', ...arguments],
        workingDirectory: scratch.path,
      );
      jobs.add(job);
      final child = await _childInfo(scratch);
      expect(child['pid'], job.pid);
      expect(child['arguments'], arguments);
      expect(job.creationTime100ns, greaterThan(0));
      await job.terminateTree();
    },
  );

  test('rejects non-native or relative executables without launching', () {
    expect(
      () => WindowsJobProcess.start(executable: 'cmd.exe'),
      throwsArgumentError,
    );
    expect(
      () => WindowsJobProcess.start(executable: r'C:\Windows\System32\cmd.bat'),
      throwsArgumentError,
    );
  });

  test(
    'captured stdio round-trips and the explicit environment is exact',
    () async {
      final job = WindowsJobProcess.start(
        executable: dart,
        arguments: ['echo', scratch.path],
        environment: {
          'SystemRoot': Platform.environment['SystemRoot'] ?? r'C:\Windows',
          'TEMP': scratch.path,
          'WINDOWS_JOB_PROBE': 'only this',
        },
        captureStandardIo: true,
      );
      jobs.add(job);
      final out = StringBuffer();
      final err = StringBuffer();
      final outDone = job.standardOutput
          .transform(utf8.decoder)
          .forEach(out.write);
      final errDone = job.standardError
          .transform(utf8.decoder)
          .forEach(err.write);
      await job.writeStandardInput(utf8.encode('one\n空 格\n'));
      await job.closeStandardInput();
      await job.waitForTreeExit(timeout: const Duration(seconds: 10));
      await outDone;
      await errDone;
      expect(out.toString().split('\n').where((l) => l.isNotEmpty), [
        'got:one',
        'got:空 格',
      ]);
      expect(err.toString(), contains('echo done'));
      expect(job.rootExitCode, 0);
      final environment = jsonDecode(
        File(p.join(scratch.path, 'environment.json')).readAsStringSync(),
      ) as Map<String, Object?>;
      // CREATE_UNICODE_ENVIRONMENT replaced the block: no parent variables.
      expect(environment['WINDOWS_JOB_PROBE'], 'only this');
      expect(environment['TEMP'], scratch.path);
      expect(environment.keys, isNot(contains('PATH')));
      expect(environment.keys, isNot(contains('USERNAME')));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a full stdin pipe does not block the caller (write isolate)',
    () async {
      // The child never reads; more than a pipe buffer must still queue.
      final job = WindowsJobProcess.start(
        executable: dart,
        arguments: ['grandchild', scratch.path, '30000'],
        captureStandardIo: true,
      );
      jobs.add(job);
      final chunk = List<int>.filled(1024 * 1024, 0x41);
      var settled = false;
      final write = job
          .writeStandardInput(chunk)
          .then((_) => settled = true, onError: (Object _) => settled = true);
      // Let the event loop run while the pipe is full.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(settled, isFalse, reason: 'the write is still blocked');
      await job.terminateTree();
      // Once the reader end is gone the blocking WriteFile fails, and the
      // isolate reports it back instead of hanging the caller forever.
      await write.timeout(const Duration(seconds: 15));
      // Either outcome is fine; what must not happen is a silent hang.
      expect(settled, isTrue);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}

WindowsJobProcess _start(
  List<WindowsJobProcess> jobs,
  String dart,
  Directory scratch,
  String mode,
) {
  final job = WindowsJobProcess.start(
    executable: dart,
    arguments: [mode, scratch.path],
  );
  jobs.add(job);
  return job;
}

Future<Map<String, Object?>> _childInfo(Directory scratch) =>
    _jsonFile(scratch, 'child.json');

Future<Map<String, Object?>> _jsonFile(Directory scratch, String name) async {
  final file = File(p.join(scratch.path, name));
  final deadline = Stopwatch()..start();
  while (true) {
    if (file.existsSync()) {
      try {
        return jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      } on FormatException {
        // Partially written; read it again.
      }
    }
    if (deadline.elapsed > const Duration(seconds: 10)) {
      throw TimeoutException(
        '$name did not appear',
        const Duration(seconds: 10),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _until(bool Function() condition, Duration timeout) async {
  final deadline = Stopwatch()..start();
  while (!condition()) {
    if (deadline.elapsed > timeout) {
      throw TimeoutException('Condition not met', timeout);
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

bool _isAlive(int pid) {
  if (pid <= 0) return false;
  final handle = OpenProcess(PROCESS_SYNCHRONIZE, false, pid);
  if (handle.value.isNull) {
    expect(
      handle.error,
      ERROR_INVALID_PARAMETER,
      reason: 'cannot inspect PID $pid',
    );
    return false;
  }
  try {
    final wait = WaitForSingleObject(handle.value, 0);
    expect(wait.value, anyOf(WAIT_TIMEOUT, WAIT_OBJECT_0));
    return wait.value == WAIT_TIMEOUT;
  } finally {
    CloseHandle(handle.value);
  }
}
