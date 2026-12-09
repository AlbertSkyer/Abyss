// Isolated native target for claude_worker_adapter_test.dart. It never launches
// the app, reads user configuration, or signals any process it did not create.
//
// When started with a CLI-style argument (the adapter always sends `-p ...`),
// it behaves as a managed stream-json worker: it records its arguments and
// environment into `%TEMP%\probe.json`, starts a grandchild, reads one stdin
// line, prints one `result` message and exits. Marker files in the current
// working directory select variants:
//   fixture-long-grandchild   grandchild lives 30 s instead of 2.5 s
//   fixture-no-result         print no result message
//
// Explicit modes (first argument is not a flag):
//   grandchild <dir> <ms>     records its PID and Job membership, sleeps
//   tree-root <dir> <ms>      starts a grandchild, records its PID, sleeps
//   host <dir>                starts a `tree-root` via WindowsJobProcess and
//                             stays alive so the test can kill it (proving
//                             KILL_ON_JOB_CLOSE ends the whole tree)
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:baocode/dispatch/windows_job_process.dart';
import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

Future<void> main(List<String> args) async {
  if (args.isNotEmpty && args.first.startsWith('-')) {
    await _cli(args);
    return;
  }
  switch (args[0]) {
    case 'grandchild':
      await _grandchild(args);
    case 'child':
      File('${args[1]}/child.json').writeAsStringSync(jsonEncode({'pid': pid}));
      _spawnDescendant(args[1], args[2], 'grandchild');
      await Future<void>.delayed(Duration(milliseconds: int.parse(args[2])));
      exit(0);
    case 'tree-root':
      await _treeRoot(args);
    case 'host':
      await _host(args);
    default:
      stderr.writeln('unknown mode ${args[0]}');
      exit(64);
  }
}

Future<void> _cli(List<String> args) async {
  final scratch = Platform.environment['TEMP']!;
  final cwd = Directory.current;
  final longGrandchild = File('${cwd.path}/fixture-long-grandchild').existsSync();
  File('$scratch/probe.json').writeAsStringSync(
    jsonEncode({
      'pid': pid,
      'arguments': args,
      'environment': Platform.environment,
      'currentDirectory': cwd.path,
    }),
  );
  _spawnGrandchild(scratch, longGrandchild ? '30000' : '2500');
  final line = stdin.readLineSync(encoding: utf8);
  File('$scratch/stdin.json').writeAsStringSync(jsonEncode(line));
  final session = args[args.indexOf('--session-id') + 1];
  if (!File('${cwd.path}/fixture-no-init').existsSync()) {
    stdout.writeln(jsonEncode({
      'type': 'system', 'subtype': 'init', 'session_id': session,
      'tools': cwd.path.contains('fixture-extra-tool')
          ? ['Read', 'Edit', 'Bash']
          : ['Read', 'Edit'],
      'mcp_servers': cwd.path.contains('fixture-mcp') ? ['user'] : [],
    }));
  }
  if (File('${cwd.path}/fixture-control-request').existsSync()) {
    stdout.writeln(jsonEncode({
      'type': 'control_request', 'request_id': 'r1',
      'request': {'subtype': 'can_use_tool', 'tool_name': 'Bash'},
    }));
    await stdout.flush();
    await Future<void>.delayed(const Duration(seconds: 30));
    exit(0);
  }
  await Future<void>.delayed(const Duration(milliseconds: 100));
  if (!File('${cwd.path}/fixture-no-result').existsSync()) {
    stdout.writeln(
      jsonEncode({
        'type': 'result',
        'subtype': 'success',
        'is_error': false,
        'result': 'fixture result',
        'session_id': session,
      }),
    );
  }
  await stdout.flush();
  exit(File('${cwd.path}/fixture-exit-3').existsSync() ? 3 : 0);
}

void _spawnGrandchild(String scratch, String ms) =>
    _spawnDescendant(scratch, ms, 'child');

void _spawnDescendant(String scratch, String ms, String mode) {
  using((arena) {
    final startup = arena<STARTUPINFO>();
    startup.ref.cb = sizeOf<STARTUPINFO>();
    final info = arena<PROCESS_INFORMATION>();
    final command =
        '${_quote(Platform.resolvedExecutable)} $mode '
        '${_quote(scratch)} ${_quote(ms)}';
    final result = CreateProcess(
      PCWSTR(Platform.resolvedExecutable.toNativeUtf16(allocator: arena)),
      PWSTR(command.toNativeUtf16(allocator: arena)),
      null,
      null,
      false,
      CREATE_NO_WINDOW,
      null,
      null,
      startup,
      info,
    );
    if (!result.value) throw StateError('grandchild: ${result.error}');
    // Each descendant writes its own identity after it actually starts.
    CloseHandle(info.ref.hThread);
    CloseHandle(info.ref.hProcess);
  });
}

Future<void> _grandchild(List<String> args) async {
  final scratch = args[1];
  final ms = int.parse(args[2]);
  final member = using((arena) {
    final value = arena<Int32>();
    final result = IsProcessInJob(GetCurrentProcess(), null, value);
    if (!result.value) throw StateError('IsProcessInJob: ${result.error}');
    return value.value != 0;
  });
  File('$scratch/grandchild.json').writeAsStringSync(
    jsonEncode({'pid': pid, 'inJob': member}),
  );
  await Future<void>.delayed(Duration(milliseconds: ms));
  File('$scratch/done.json').writeAsStringSync(jsonEncode({'pid': pid}));
  exit(0);
}

Future<void> _treeRoot(List<String> args) async {
  final scratch = args[1];
  _spawnGrandchild(scratch, args[2]);
  // Keep the managed root alive; the Job must end it on close.
  await Future<void>.delayed(const Duration(minutes: 5));
  exit(0);
}

Future<void> _host(List<String> args) async {
  final scratch = args[1];
  final worker = WindowsJobProcess.start(
    executable: Platform.resolvedExecutable,
    arguments: ['tree-root', scratch, '30000'],
  );
  File('$scratch/host.json').writeAsStringSync(
    jsonEncode({
      'hostPid': pid,
      'workerPid': worker.pid,
      'creationTime100ns': worker.creationTime100ns,
    }),
  );
  // Keep the Job handle open until the test kills this host process.
  await Future<void>.delayed(const Duration(minutes: 5));
  await worker.terminateTree();
}

String _quote(String value) => '"${value.replaceAll('"', r'\"')}"';
