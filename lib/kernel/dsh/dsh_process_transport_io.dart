import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dsh_transport.dart';

/// Starts dsh as a child process and speaks ACP over its stdio.
Future<DshTransport> startDshProcess(DshLaunch launch) =>
    ProcessDshTransport.start(launch);

/// dsh as a child process, over its stdin and stdout.
class ProcessDshTransport implements DshTransport {
  ProcessDshTransport._(this._process) {
    const decoder = Utf8Decoder(allowMalformed: true);
    _process.stdout
        .transform(decoder)
        .transform(const LineSplitter())
        .listen(_line, onError: (Object error) => _stderr('$error'));
    _process.stderr
        .transform(decoder)
        .transform(const LineSplitter())
        .listen(_stderr);
    unawaited(_process.exitCode.then(_exited));
  }

  final Process _process;
  final StreamController<Map<String, Object?>> _out =
      StreamController<Map<String, Object?>>.broadcast(sync: true);
  final Completer<void> _exitedCompleter = Completer<void>();
  final List<String> _stderrLines = [];
  bool _closing = false;
  bool _done = false;

  static Future<ProcessDshTransport> start(DshLaunch launch) async {
    final process = await Process.start(
      launch.executable,
      launch.arguments,
      workingDirectory: launch.cwd,
      environment: {...Platform.environment, ...launch.environment},
      runInShell: false,
    );
    return ProcessDshTransport._(process);
  }

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<void> get exited => _exitedCompleter.future;

  @override
  String get diagnostics => _stderrLines
      .skip(_stderrLines.length > 20 ? _stderrLines.length - 20 : 0)
      .join('\n');

  @override
  void write(Map<String, Object?> message) {
    if (_done) return;
    try {
      _process.stdin.writeln(jsonEncode(message));
    } on StateError {
      // Closed under us: the exit message follows.
    }
  }

  @override
  void close() {
    if (_closing) return;
    _closing = true;
    try {
      _process.stdin.close();
    } on Object catch (error) {
      _stderr('$error');
    }
    unawaited(_stop());
  }

  Future<void> _stop() async {
    try {
      await _process.exitCode.timeout(const Duration(seconds: 3));
      return;
    } on TimeoutException {
      _process.kill(ProcessSignal.sigkill);
    }
    try {
      await _process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      _process.kill();
    }
  }

  void _line(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        _out.add(decoded.cast<String, Object?>());
      }
    } on FormatException {
      // Diagnostics from a plugin, or a partial line: not protocol.
    }
  }

  void _stderr(String line) {
    final trimmed = line.trimRight();
    if (trimmed.isEmpty) return;
    _stderrLines.add(trimmed);
    if (_stderrLines.length > 60) _stderrLines.removeAt(0);
  }

  void _exited(int code) {
    if (_done) return;
    _done = true;
    if (!_out.isClosed) {
      _out.add(DshExit.message(code, diagnostics));
      unawaited(_out.close());
    }
    if (!_exitedCompleter.isCompleted) _exitedCompleter.complete();
  }
}
