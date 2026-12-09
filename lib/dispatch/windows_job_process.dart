import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

/// An owned, non-breakaway Windows process tree, not a security sandbox.
///
/// Only native executables at absolute paths are accepted; no shell is inserted.
/// Descendants created normally inherit the job. Work delegated to an external
/// service (or tools executed inside the application) is outside this boundary.
/// Keep this object alive until exit has been observed. Closing the last job
/// handle kills members, but is not itself durable/restart-safe exit evidence.
///
/// [start] can optionally give the root process three anonymous pipes as its
/// standard handles and an explicit environment block. Only those three std
/// handles are inheritable (a process-creation handle list is used), so the
/// job, process and thread handles never leak into the child. Pipe I/O is
/// polled asynchronously; a dedicated isolate performs blocking stdin writes.
final class WindowsJobProcess {
  WindowsJobProcess._(
    this.pid,
    this.creationTime100ns,
    this._job,
    this._process,
    this._thread,
    this._stdin,
    this._stdout,
    this._stderr,
  );

  /// Root identity: PID plus raw FILETIME ticks since 1601-01-01 UTC.
  final int pid;
  final int creationTime100ns;
  final HANDLE _job;
  final HANDLE _process;
  final HANDLE _thread;
  final _StdinWriter? _stdin;
  final _PipeReader? _stdout;
  final _PipeReader? _stderr;
  bool _disposed = false;
  Future<void>? _disposing;

  /// Creates suspended, assigns and verifies membership, then resumes.
  ///
  /// All handles are non-inheritable and CreateProcessW inherits no handles.
  /// Failure never falls back to an unmanaged launch. The default environment
  /// and current directory are inherited; a production worker adapter must
  /// separately enforce its approved configuration/environment/tool policy.
  ///
  /// With [captureStandardIo] the child's standard handles are three owned
  /// pipes exposed as [standardOutput] and [standardError]; the child receives
  /// no other inheritable handle. With [environment] the child gets exactly
  /// that block (no parent variables are inherited).
  static WindowsJobProcess start({
    required String executable,
    List<String> arguments = const [],
    String? workingDirectory,
    Map<String, String>? environment,
    bool captureStandardIo = false,
  }) {
    if (!Platform.isWindows) {
      throw UnsupportedError('WindowsJobProcess requires Windows');
    }
    if (!p.windows.isAbsolute(executable) ||
        !executable.toLowerCase().endsWith('.exe') ||
        executable.contains('\u0000') ||
        arguments.any((argument) => argument.contains('\u0000')) ||
        (workingDirectory != null &&
            (!p.windows.isAbsolute(workingDirectory) ||
                workingDirectory.contains('\u0000')))) {
      throw ArgumentError('Expected absolute native .exe and valid arguments');
    }
    final environmentBlock = environment == null
        ? null
        : _environmentBlock(environment);
    return using((arena) {
      final createdJob = CreateJobObject(null, null);
      if (createdJob.value.isNull) {
        throw _error('CreateJobObjectW', createdJob.error);
      }
      final job = createdJob.value;
      final info = arena<PROCESS_INFORMATION>();
      var launched = false;
      var transferred = false;
      // Pipe ends owned by the child; closed in the parent after creation.
      HANDLE? childStdin;
      HANDLE? childStdout;
      HANDLE? childStderr;
      // Pipe ends owned by this object after a successful launch.
      HANDLE? parentStdin;
      HANDLE? parentStdout;
      HANDLE? parentStderr;
      LPPROC_THREAD_ATTRIBUTE_LIST? attributeList;
      try {
        // A zeroed structure with this flag ONLY: neither BREAKAWAY_OK nor
        // SILENT_BREAKAWAY_OK is allowed. Null SECURITY_ATTRIBUTES above also
        // makes the unnamed job handle non-inheritable.
        final limits = arena<_ExtendedLimitInformation>();
        limits.ref.basicLimitInformation.limitFlags = _killOnJobClose;
        final configured = SetInformationJobObject(
          job,
          JobObjectExtendedLimitInformation,
          limits,
          sizeOf<_ExtendedLimitInformation>(),
        );
        if (!configured.value) {
          throw _error('SetInformationJobObject', configured.error);
        }
        final readBack = QueryInformationJobObject(
          job,
          JobObjectExtendedLimitInformation,
          limits,
          sizeOf<_ExtendedLimitInformation>(),
          null,
        );
        if (!readBack.value) {
          throw _error('QueryInformationJobObject(limits)', readBack.error);
        }
        if (limits.ref.basicLimitInformation.limitFlags != _killOnJobClose) {
          throw StateError('Job limits did not retain non-breakaway policy');
        }
        final startupInfo = arena<STARTUPINFOEX>();
        final startup = startupInfo.cast<STARTUPINFO>();
        startup.ref.cb = captureStandardIo
            ? sizeOf<STARTUPINFOEX>()
            : sizeOf<STARTUPINFO>();
        if (captureStandardIo) {
          // Assign to the outer variables immediately: a later pipe creation
          // failure must still find the earlier ends in the finally cleanup.
          final stdin = _openPipe(arena);
          parentStdin = HANDLE(stdin.$2);
          childStdin = HANDLE(stdin.$1);
          final stdout = _openPipe(arena);
          parentStdout = HANDLE(stdout.$1);
          childStdout = HANDLE(stdout.$2);
          final stderr = _openPipe(arena);
          parentStderr = HANDLE(stderr.$1);
          childStderr = HANDLE(stderr.$2);
          // The parent's ends are never inherited; only the three handles in
          // the handle list below can be.
          _clearInherit(parentStdin);
          _clearInherit(parentStdout);
          _clearInherit(parentStderr);
          attributeList = _handleList(arena, [
            childStdin,
            childStdout,
            childStderr,
          ]);
          startup.ref
            ..dwFlags = STARTF_USESTDHANDLES
            ..hStdInput = childStdin
            ..hStdOutput = childStdout
            ..hStdError = childStderr;
          startupInfo.ref.lpAttributeList = attributeList;
        }
        var flags =
            CREATE_SUSPENDED.toInt() | CREATE_NO_WINDOW.toInt() |
            (captureStandardIo ? EXTENDED_STARTUPINFO_PRESENT.toInt() : 0);
        if (environmentBlock != null) {
          flags |= CREATE_UNICODE_ENVIRONMENT.toInt();
        }
        final created = CreateProcess(
          PCWSTR(executable.toNativeUtf16(allocator: arena)),
          PWSTR(
            _commandLine([executable, ...arguments])
                .toNativeUtf16(allocator: arena),
          ),
          null,
          null,
          // Inheritance is needed only to pass the three pipe ends; the
          // handle list restricts it to exactly those.
          captureStandardIo,
          PROCESS_CREATION_FLAGS(flags),
          environmentBlock?.toNativeUtf16(allocator: arena).cast(),
          workingDirectory == null
              ? null
              : PCWSTR(workingDirectory.toNativeUtf16(allocator: arena)),
          startup,
          info,
        );
        if (!created.value) throw _error('CreateProcessW', created.error);
        launched = true;
        // The child holds its own ends now.
        if (childStdin != null) CloseHandle(childStdin);
        if (childStdout != null) CloseHandle(childStdout);
        if (childStderr != null) CloseHandle(childStderr);
        childStdin = childStdout = childStderr = null;
        final assigned = AssignProcessToJobObject(job, info.ref.hProcess);
        if (!assigned.value) {
          throw _error('AssignProcessToJobObject', assigned.error);
        }
        final member = arena<Int32>();
        final checked = IsProcessInJob(info.ref.hProcess, job, member);
        if (!checked.value) throw _error('IsProcessInJob', checked.error);
        if (member.value == 0) {
          throw StateError('Root process was not assigned to the owned job');
        }
        final times = arena<FILETIME>(4);
        final timed = GetProcessTimes(
          info.ref.hProcess,
          times,
          times + 1,
          times + 2,
          times + 3,
        );
        if (!timed.value) throw _error('GetProcessTimes', timed.error);
        final creationTime =
            (times.ref.dwHighDateTime << 32) | times.ref.dwLowDateTime;
        // Clear inheritance on the process/thread handles as well: the handle
        // list already excludes them, this is defense in depth.
        _clearInheritHandle(info.ref.hThread);
        _clearInheritHandle(info.ref.hProcess);
        final resumed = ResumeThread(info.ref.hThread);
        if (resumed.value == 0xffffffff) {
          throw _error('ResumeThread', resumed.error);
        }
        final result = WindowsJobProcess._(
          info.ref.dwProcessId,
          creationTime,
          job,
          info.ref.hProcess,
          info.ref.hThread,
          switch (parentStdin) {
            final handle? => _StdinWriter(handle),
            null => null,
          },
          switch (parentStdout) {
            final handle? => _PipeReader(handle, 'stdout'),
            null => null,
          },
          switch (parentStderr) {
            final handle? => _PipeReader(handle, 'stderr'),
            null => null,
          },
        );
        transferred = true;
        parentStdin = parentStdout = parentStderr = null;
        return result;
      } finally {
        if (attributeList != null) DeleteProcThreadAttributeList(attributeList);
        for (final handle in [childStdin, childStdout, childStderr]) {
          if (handle != null) CloseHandle(handle);
        }
        if (!transferred) {
          for (final handle in [parentStdin, parentStdout, parentStderr]) {
            if (handle != null) CloseHandle(handle);
          }
          // Before ResumeThread no user code has run. Terminate even if assign
          // failed; closing the job alone cannot kill an unassigned root.
          if (launched) {
            TerminateProcess(info.ref.hProcess, 1);
            TerminateJobObject(job, 1);
            CloseHandle(info.ref.hThread);
            CloseHandle(info.ref.hProcess);
          }
          CloseHandle(job);
        }
      }
    });
  }

  /// Root exit alone is insufficient evidence of tree exit.
  bool get hasRootExited {
    _checkOpen();
    final result = WaitForSingleObject(_process, 0);
    if (result.value == WAIT_OBJECT_0) return true;
    if (result.value == WAIT_TIMEOUT) return false;
    throw _error('WaitForSingleObject', result.error);
  }

  /// The root's exit code once it has exited; null while it is running.
  /// A running process reports `STILL_ACTIVE`, which is not an exit code.
  int? get rootExitCode {
    _checkOpen();
    if (!hasRootExited) return null;
    return using((arena) {
      final code = arena<Uint32>();
      final result = GetExitCodeProcess(_process, code);
      if (!result.value) throw _error('GetExitCodeProcess', result.error);
      return code.value;
    });
  }

  /// Only available with [start]'s `captureStandardIo`.
  Stream<List<int>> get standardOutput {
    _checkOpen();
    final reader = _stdout;
    if (reader == null) {
      throw StateError('Standard I/O was not captured');
    }
    return reader.stream;
  }

  /// Only available with [start]'s `captureStandardIo`.
  Stream<List<int>> get standardError {
    _checkOpen();
    final reader = _stderr;
    if (reader == null) {
      throw StateError('Standard I/O was not captured');
    }
    return reader.stream;
  }

  /// Queues [bytes] on the child's stdin. Completes once the write isolate has
  /// written them; the isolate keeps blocking writes off this isolate.
  Future<void> writeStandardInput(List<int> bytes) {
    _checkOpen();
    final writer = _stdin;
    if (writer == null) {
      throw StateError('Standard I/O was not captured');
    }
    return writer.write(bytes);
  }

  /// Closes the child's stdin, signalling end of input.
  Future<void> closeStandardInput() {
    final writer = _stdin;
    if (writer == null) return Future<void>.value();
    return writer.close();
  }

  int queryActiveProcessCount() {
    _checkOpen();
    return using((arena) {
      final accounting = arena<_BasicAccountingInformation>();
      final result = QueryInformationJobObject(
        _job,
        JobObjectBasicAccountingInformation,
        accounting,
        sizeOf<_BasicAccountingInformation>(),
        null,
      );
      if (!result.value) {
        throw _error('QueryInformationJobObject', result.error);
      }
      return accounting.ref.activeProcesses;
    });
  }

  /// Polls asynchronously; never blocks a Dart isolate in a native wait.
  /// Timeout is not exit evidence: all handles remain owned and queryable.
  Future<void> waitForTreeExit({
    Duration pollInterval = const Duration(milliseconds: 20),
    Duration? timeout,
  }) async {
    _checkOpen();
    if (pollInterval <= Duration.zero ||
        (timeout != null && timeout < Duration.zero)) {
      throw ArgumentError('Invalid poll interval or timeout');
    }
    final elapsed = Stopwatch()..start();
    while (true) {
      // Another waiter may have disposed only after proving zero itself.
      if (_disposed) return;
      if (hasRootExited && queryActiveProcessCount() == 0) return;
      if (timeout != null && elapsed.elapsed >= timeout) {
        throw TimeoutException(
          'Process tree $pid is not confirmed exited',
          timeout,
        );
      }
      final remaining = timeout == null ? null : timeout - elapsed.elapsed;
      await Future<void>.delayed(
        remaining != null && remaining < pollInterval
            ? remaining
            : pollInterval,
      );
    }
  }

  /// Requests forced termination, then proves root exit AND job quiescence.
  /// A failed native call or timeout is reported, never treated as success.
  Future<void> terminateTree({
    Duration pollInterval = const Duration(milliseconds: 20),
    Duration? timeout = const Duration(seconds: 10),
  }) async {
    _checkOpen();
    final result = TerminateJobObject(_job, 1);
    if (!result.value) throw _error('TerminateJobObject', result.error);
    await waitForTreeExit(pollInterval: pollInterval, timeout: timeout);
  }

  /// Idempotent cleanup. Live trees are terminated and confirmed empty first.
  /// On termination/confirmation failure, retain handles so callers can retry;
  /// do not manufacture exit evidence by merely closing the job.
  Future<void> dispose() {
    if (_disposed) return Future<void>.value();
    return _disposing ??= _dispose().whenComplete(() => _disposing = null);
  }

  Future<void> _dispose() async {
    if (!hasRootExited || queryActiveProcessCount() != 0) {
      await terminateTree();
    }
    await _stdin?.close();
    _stdout?.close();
    _stderr?.close();
    // Close the job last; none of these handles were exposed to children.
    for (final handle in [_thread, _process, _job]) {
      CloseHandle(handle);
    }
    _disposed = true;
  }

  void _checkOpen() {
    if (_disposed) throw StateError('WindowsJobProcess is disposed');
  }
}

/// An anonymous pipe whose ends are inheritable by default; the parent's end
/// is cleared so only the handle list can pass it on.
(Pointer, Pointer) _openPipe(Arena arena) {
  final attributes = arena<SECURITY_ATTRIBUTES>();
  attributes.ref
    ..nLength = sizeOf<SECURITY_ATTRIBUTES>()
    ..lpSecurityDescriptor = nullptr
    ..bInheritHandle = true;
  final ends = arena<Pointer>(2);
  final created = CreatePipe(ends, ends + 1, attributes, 0);
  if (!created.value) throw _error('CreatePipe', created.error);
  return (ends.value, (ends + 1).value);
}

void _clearInherit(HANDLE handle) =>
    _clearInheritHandle(Pointer.fromAddress(handle.address));

void _clearInheritHandle(Pointer handle) {
  final cleared = SetHandleInformation(
    HANDLE(handle),
    HANDLE_FLAG_INHERIT,
    HANDLE_FLAGS(0),
  );
  if (!cleared.value) throw _error('SetHandleInformation', cleared.error);
}

/// Builds a `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` containing exactly [handles].
LPPROC_THREAD_ATTRIBUTE_LIST _handleList(
  Arena arena,
  List<HANDLE?> handles,
) {
  final size = arena<IntPtr>();
  final probe = InitializeProcThreadAttributeList(null, 1, size);
  if (probe.value || probe.error != ERROR_INSUFFICIENT_BUFFER) {
    throw _error('InitializeProcThreadAttributeList(size)', probe.error);
  }
  final memory = arena<Uint8>(size.value);
  final list = LPPROC_THREAD_ATTRIBUTE_LIST(memory.cast());
  final initialized = InitializeProcThreadAttributeList(list, 1, size);
  if (!initialized.value) {
    throw _error('InitializeProcThreadAttributeList', initialized.error);
  }
  try {
    final values = arena<IntPtr>(handles.length);
    for (final (index, handle) in handles.indexed) {
      values[index] = handle?.address ?? 0;
    }
    // The value must be the full macro (number plus the input flag), as
    // PROC_THREAD_ATTRIBUTE_HANDLE_LIST expands to, not the bare number.
    final updated = UpdateProcThreadAttribute(
      list,
      0,
      ProcThreadAttributeHandleList.toInt() | PROC_THREAD_ATTRIBUTE_INPUT,
      values.cast(),
      sizeOf<IntPtr>() * handles.length,
      null,
      null,
    );
    if (!updated.value) {
      throw _error('UpdateProcThreadAttribute', updated.error);
    }
    return list;
  } catch (_) {
    DeleteProcThreadAttributeList(list);
    rethrow;
  }
}

/// A sorted, double-NUL terminated Unicode environment block.
String _environmentBlock(Map<String, String> environment) {
  final names = environment.keys.toList()
    ..sort((a, b) => a.toUpperCase().compareTo(b.toUpperCase()));
  final block = StringBuffer();
  for (final name in names) {
    if (name.isEmpty ||
        name.contains('=') ||
        name.contains('\u0000') ||
        environment[name]!.contains('\u0000')) {
      throw ArgumentError('Invalid environment entry: $name');
    }
    block.write('$name=${environment[name]}\u0000');
  }
  // An empty block must still be two NULs; toNativeUtf16 appends the final
  // one, so one explicit NUL before it is enough for either shape.
  if (names.isEmpty) block.write('\u0000');
  block.write('\u0000');
  return block.toString();
}

WindowsException _error(String api, int code) => WindowsException(
  HRESULT_FROM_WIN32(WIN32_ERROR(code)),
  message: '$api failed (Windows error $code)',
);

// Always quote each argv element using the Windows CRT escaping rules.
String _commandLine(List<String> arguments) => arguments
    .map((argument) {
      final buffer = StringBuffer('"');
      var slashes = 0;
      for (final unit in argument.codeUnits) {
        if (unit == 0x5c) {
          slashes++;
        } else {
          buffer.write(r'\' * (unit == 0x22 ? slashes * 2 + 1 : slashes));
          buffer.writeCharCode(unit);
          slashes = 0;
        }
      }
      buffer
        ..write(r'\' * (slashes * 2))
        ..write('"');
      return buffer.toString();
    })
    .join(' ');

// ---------------------------------------------------------------------------
// Pipe I/O
// ---------------------------------------------------------------------------

/// Reads available bytes without blocking: `PeekNamedPipe` says how much is
/// waiting, `ReadFile` takes only that. The stream ends when every writer end
/// closed (the whole tree is gone), not when the root exits.
final class _PipeReader {
  _PipeReader(HANDLE handle, this.name) : _handle = handle {
    _timer = Timer.periodic(_interval, (_) => _pump());
  }

  static const _interval = Duration(milliseconds: 10);
  static const _chunk = 64 * 1024;

  final String name;
  final HANDLE _handle;
  final _controller = StreamController<List<int>>();
  final Pointer<Uint8> _buffer = calloc<Uint8>(_chunk);
  final Pointer<Uint32> _read = calloc<Uint32>();
  final Pointer<Uint32> _available = calloc<Uint32>();
  late final Timer _timer;
  bool _done = false;

  Stream<List<int>> get stream => _controller.stream;

  void _pump() {
    if (_done) return;
    final peek = PeekNamedPipe(_handle, nullptr, 0, nullptr, _available, nullptr);
    if (!peek.value) {
      _finish(
        peek.error == ERROR_BROKEN_PIPE ? null : 'PeekNamedPipe: ${peek.error}',
      );
      return;
    }
    var available = _available.value;
    while (available > 0 && !_done) {
      final chunk = available > _chunk ? _chunk : available;
      final read = ReadFile(_handle, _buffer, chunk, _read, nullptr);
      if (!read.value) {
        _finish(
          read.error == ERROR_BROKEN_PIPE ? null : 'ReadFile: ${read.error}',
        );
        return;
      }
      final count = _read.value;
      if (count == 0) break;
      _controller.add(Uint8List.fromList(_buffer.asTypedList(count)));
      available -= count;
    }
  }

  /// Force-closes the pipe; outstanding data is dropped, not reported.
  void close() => _finish(null);

  void _finish(String? error) {
    if (_done) return;
    _done = true;
    _timer.cancel();
    CloseHandle(_handle);
    calloc.free(_buffer);
    calloc.free(_read);
    calloc.free(_available);
    if (!_controller.isClosed) {
      if (error != null) _controller.addError(StateError(error));
      unawaited(_controller.close());
    }
  }
}

/// Writes to the child's stdin from an isolate of its own, so a full pipe
/// (the child not reading) never blocks the caller's isolate.
final class _StdinWriter {
  _StdinWriter(HANDLE handle) : _handle = handle {
    _ports = ReceivePort();
    _errorPort = ReceivePort();
    final ready = Completer<void>();
    _ready = ready;
    _ports!.listen((message) {
      if (message is SendPort) {
        _commands = message;
        if (!ready.isCompleted) ready.complete();
      } else if (message == 'closed' || message == null) {
        // The parent alone closes the handle; this message comes only after
        // the writer returned from every native call (or the isolate exited).
        _fail(StateError('stdin writer ended'));
      } else {
        final ack = _acks.isEmpty ? null : _acks.removeAt(0);
        if (message == 'ack') {
          if (ack != null && !ack.isCompleted) ack.complete();
        } else if (message is List && ack != null && !ack.isCompleted) {
          ack.completeError(StateError('stdin write failed: ${message[1]}'));
        }
      }
    });
    _errorPort!.listen((_) => _fail(StateError('stdin isolate failed')));
    _ready.future.ignore();
    Isolate.spawn(
      _stdinWriterMain,
      (_ports!.sendPort, handle.address),
      debugName: 'dispatch stdin',
      onExit: _ports!.sendPort,
      onError: _errorPort!.sendPort,
    ).then((_) {}, onError: (Object error) {
      _fail(error);
    });
  }

  final HANDLE _handle;
  final _acks = <Completer<void>>[];
  final _closed = Completer<void>();
  ReceivePort? _ports;
  ReceivePort? _errorPort;
  late final Completer<void> _ready;
  SendPort? _commands;
  bool _closeRequested = false;
  bool _handleClosed = false;
  bool _failed = false;

  void _fail(Object error) {
    if (_failed) return;
    _failed = true;
    if (!_ready.isCompleted) _ready.completeError(error);
    for (final ack in _acks) {
      if (!ack.isCompleted) ack.completeError(error);
    }
    _acks.clear();
    if (!_handleClosed) {
      CloseHandle(_handle);
      _handleClosed = true;
    }
    if (!_closed.isCompleted) _closed.complete();
  }

  Future<void> write(List<int> bytes) async {
    await _ready.future;
    final commands = _commands;
    if (commands == null || _closeRequested || _failed) {
      throw StateError('stdin is closed');
    }
    final ack = Completer<void>();
    _acks.add(ack);
    commands.send(Uint8List.fromList(bytes));
    await ack.future;
  }

  Future<void> close() async {
    if (_closeRequested) return;
    _closeRequested = true;
    try {
      await _ready.future;
    } on Object {
      _fail(StateError('stdin did not start'));
      _closePorts();
      return;
    }
    _commands?.send(null);
    try {
      await _closed.future.timeout(const Duration(seconds: 5));
    } on Object {
      _fail(StateError('stdin close was not confirmed'));
    }
    _closePorts();
  }

  void _closePorts() {
    _ports?.close();
    _errorPort?.close();
    _ports = null;
    _errorPort = null;
  }
}

void _stdinWriterMain((SendPort, int) arguments) {
  final (reply, handleAddress) = arguments;
  final handle = HANDLE(Pointer.fromAddress(handleAddress));
  final commands = ReceivePort();
  reply.send(commands.sendPort);
  final written = calloc<Uint32>();
  commands.listen((message) {
    if (message == null) {
      calloc.free(written);
      // The handle belongs to the parent writer object, which closes it once.
      reply.send('closed');
      commands.close();
      Isolate.exit();
    }
    final data = message as Uint8List;
    final buffer = calloc<Uint8>(data.isEmpty ? 1 : data.length);
    try {
      if (data.isNotEmpty) buffer.asTypedList(data.length).setAll(0, data);
      var offset = 0;
      while (offset < data.length) {
        final result = WriteFile(
          handle,
          (buffer + offset).cast<Uint8>(),
          data.length - offset,
          written,
          nullptr,
        );
        if (!result.value) {
          reply.send(['error', '${result.error}']);
          return;
        }
        if (written.value == 0) {
          reply.send(['error', 'WriteFile wrote nothing']);
          return;
        }
        offset += written.value;
      }
      reply.send('ack');
    } finally {
      calloc.free(buffer);
    }
  });
}

// win32 6.4 does not expose these structures. Layouts are the Windows SDK
// JOBOBJECT_BASIC_LIMIT_INFORMATION, IO_COUNTERS, EXTENDED_LIMIT_INFORMATION
// and BASIC_ACCOUNTING_INFORMATION; SIZE_T/ULONG_PTR track the native ABI.
const _killOnJobClose = 0x00002000;

final class _BasicLimitInformation extends Struct {
  @Int64()
  external int perProcessUserTimeLimit;
  @Int64()
  external int perJobUserTimeLimit;
  @Uint32()
  external int limitFlags;
  @UintPtr()
  external int minimumWorkingSetSize;
  @UintPtr()
  external int maximumWorkingSetSize;
  @Uint32()
  external int activeProcessLimit;
  @UintPtr()
  external int affinity;
  @Uint32()
  external int priorityClass;
  @Uint32()
  external int schedulingClass;
}

final class _IoCounters extends Struct {
  @Uint64()
  external int readOperationCount;
  @Uint64()
  external int writeOperationCount;
  @Uint64()
  external int otherOperationCount;
  @Uint64()
  external int readTransferCount;
  @Uint64()
  external int writeTransferCount;
  @Uint64()
  external int otherTransferCount;
}

final class _ExtendedLimitInformation extends Struct {
  external _BasicLimitInformation basicLimitInformation;
  external _IoCounters ioInfo;
  @UintPtr()
  external int processMemoryLimit;
  @UintPtr()
  external int jobMemoryLimit;
  @UintPtr()
  external int peakProcessMemoryUsed;
  @UintPtr()
  external int peakJobMemoryUsed;
}

final class _BasicAccountingInformation extends Struct {
  @Int64()
  external int totalUserTime;
  @Int64()
  external int totalKernelTime;
  @Int64()
  external int thisPeriodTotalUserTime;
  @Int64()
  external int thisPeriodTotalKernelTime;
  @Uint32()
  external int totalPageFaultCount;
  @Uint32()
  external int totalProcesses;
  @Uint32()
  external int activeProcesses;
  @Uint32()
  external int totalTerminatedProcesses;
}
