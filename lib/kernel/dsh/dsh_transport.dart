/// dsh's side of the adapter (the Adaptee): ACP JSON-RPC 2.0 messages,
/// one JSON object per line, over a child process's stdin and stdout.
abstract interface class DshTransport {
  /// Responses (`id` + `result`), notifications (`method` + `params`) and
  /// server requests (`id` + `method` + `params`, e.g. permissions).
  Stream<Map<String, Object?>> get messages;

  /// Writes a request, a notification, or the response to a server request.
  void write(Map<String, Object?> message);

  void close();

  /// Completes once the process is gone, closed or not.
  Future<void> get exited;

  /// What the process printed on stderr, for a failed start.
  String get diagnostics;
}

/// How to start dsh for one session: a Node entry point
/// (`node .../lib/bin.js --profile acp`) or a packaged executable.
class DshLaunch {
  const DshLaunch({
    required this.cwd,
    required this.executable,
    this.arguments = const [],
    this.environment = const {},
  });

  final String cwd;
  final String executable;
  final List<String> arguments;

  /// Added to the user's environment, e.g. `DSH_HOME` and provider keys.
  final Map<String, String> environment;
}

/// The message a transport ends with: the process is gone.
abstract final class DshExit {
  static const type = 'transport_exit';

  static Map<String, Object?> message(int code, String stderr) => {
    'type': type,
    'code': code,
    'stderr': stderr,
  };
}
