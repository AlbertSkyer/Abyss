// Isolated executable target for windows_job_process_test.dart. Never launches
// the app, uses user configuration, or signals any process it did not create.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

Future<void> main(List<String> args) async {
  final mode = args[0];
  final directory = args[1];
  if (mode == 'echo') {
    // stdio probe: report the explicit environment, stdin lines echoed back
    // on stdout; exit once stdin reaches end of file.
    File('$directory/environment.json').writeAsStringSync(
      jsonEncode(Platform.environment),
    );
    await for (final line in stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())) {
      // Explicit UTF-8, not the console code page.
      stdout.add(utf8.encode('got:$line\n'));
      await stdout.flush();
    }
    stderr.writeln('echo done');
    await stderr.flush();
    exit(0);
  }
  if (mode == 'child') {
    final member = using((arena) {
      final value = arena<Int32>();
      final result = IsProcessInJob(GetCurrentProcess(), null, value);
      if (!result.value) throw StateError('IsProcessInJob: ${result.error}');
      return value.value != 0;
    });
    File('$directory/child.json').writeAsStringSync(
      jsonEncode({'pid': pid, 'inJob': member, 'arguments': args.sublist(3)}),
    );
    await Future<void>.delayed(Duration(milliseconds: int.parse(args[2])));
    exit(0);
  }
  using((arena) {
    final startup = arena<STARTUPINFO>();
    startup.ref.cb = sizeOf<STARTUPINFO>();
    final info = arena<PROCESS_INFORMATION>();
    final command = [
      Platform.resolvedExecutable,
      'child',
      directory,
      mode == 'natural' ? '1500' : '30000',
    ].map((arg) => '"$arg"').join(' ');
    final result = CreateProcess(
      PCWSTR(Platform.resolvedExecutable.toNativeUtf16(allocator: arena)),
      PWSTR(command.toNativeUtf16(allocator: arena)),
      null,
      null,
      false,
      mode == 'breakaway'
          ? CREATE_BREAKAWAY_FROM_JOB | CREATE_SUSPENDED | CREATE_NO_WINDOW
          : CREATE_NO_WINDOW,
      null,
      null,
      startup,
      info,
    );
    if (mode == 'breakaway') {
      // Even if the platform unexpectedly permits breakaway, the test cannot
      // leave a running escapee: it is suspended and this owned handle kills it.
      if (result.value) {
        TerminateProcess(info.ref.hProcess, 1);
        CloseHandle(info.ref.hThread);
        CloseHandle(info.ref.hProcess);
      }
      File('$directory/breakaway.json').writeAsStringSync(
        jsonEncode({'created': result.value, 'error': result.error}),
      );
    } else {
      if (!result.value) throw StateError('CreateProcessW: ${result.error}');
      CloseHandle(info.ref.hThread);
      CloseHandle(info.ref.hProcess);
    }
  });
  if (mode == 'breakaway') exit(0);
  final deadline = Stopwatch()..start();
  while (!File('$directory/child.json').existsSync()) {
    if (deadline.elapsed > const Duration(seconds: 10)) exit(2);
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  if (mode == 'natural') exit(0);
  await Future<void>.delayed(const Duration(seconds: 30));
}
