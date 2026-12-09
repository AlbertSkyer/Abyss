import 'dart:async';
import 'dart:ffi';
import 'dart:io';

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
final class WindowsJobProcess {
  WindowsJobProcess._(
    this.pid,
    this.creationTime100ns,
    this._job,
    this._process,
    this._thread,
  );

  /// Root identity: PID plus raw FILETIME ticks since 1601-01-01 UTC.
  final int pid;
  final int creationTime100ns;
  final HANDLE _job;
  final HANDLE _process;
  final HANDLE _thread;
  bool _disposed = false;
  Future<void>? _disposing;

  /// Creates suspended, assigns and verifies membership, then resumes.
  ///
  /// All handles are non-inheritable and CreateProcessW inherits no handles.
  /// Failure never falls back to an unmanaged launch. The default environment
  /// and current directory are inherited; a production worker adapter must
  /// separately enforce its approved configuration/environment/tool policy.
  static WindowsJobProcess start({
    required String executable,
    List<String> arguments = const [],
    String? workingDirectory,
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
    return using((arena) {
      final createdJob = CreateJobObject(null, null);
      if (createdJob.value.isNull) {
        throw _error('CreateJobObjectW', createdJob.error);
      }
      final job = createdJob.value;
      final info = arena<PROCESS_INFORMATION>();
      var launched = false;
      var transferred = false;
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
        final startup = arena<STARTUPINFO>();
        startup.ref.cb = sizeOf<STARTUPINFO>();
        final created = CreateProcess(
          PCWSTR(executable.toNativeUtf16(allocator: arena)),
          PWSTR(
            _commandLine([executable, ...arguments])
                .toNativeUtf16(allocator: arena),
          ),
          null,
          null,
          false,
          CREATE_SUSPENDED | CREATE_NO_WINDOW,
          null,
          workingDirectory == null
              ? null
              : PCWSTR(workingDirectory.toNativeUtf16(allocator: arena)),
          startup,
          info,
        );
        if (!created.value) throw _error('CreateProcessW', created.error);
        launched = true;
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
        );
        transferred = true;
        return result;
      } finally {
        if (!transferred) {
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
