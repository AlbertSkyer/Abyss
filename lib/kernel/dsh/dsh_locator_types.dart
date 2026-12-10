import 'dsh_transport.dart';

/// A dsh CLI found on this machine, and how to run it.
class DshCli {
  const DshCli({
    required this.executable,
    required this.arguments,
    required this.version,
    this.node,
  });

  /// The program to start: `node` for the npm package, or a packaged dsh.
  final String executable;

  /// Arguments before the profile flags, e.g. the `lib/bin.js` path.
  final List<String> arguments;

  /// What `--version` reported, e.g. `0.2.2-rc.5`.
  final String version;

  /// The Node executable run, when the CLI is the npm package.
  final String? node;

  /// An ACP launch for one session.
  DshLaunch launch({
    required String cwd,
    required String dshHome,
    List<String> extra = const [],
    Map<String, String> environment = const {},
  }) => DshLaunch(
    cwd: cwd,
    executable: executable,
    arguments: [...arguments, '--profile', 'acp', ...extra],
    environment: {'DSH_HOME': dshHome, ...environment},
  );
}

/// No dsh CLI was found.
class DshNotFound implements Exception {
  const DshNotFound(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message\n$detail';
}

/// A dsh CLI was found but cannot run the profile this app expects.
class DshIncompatible implements Exception {
  const DshIncompatible(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message\n$detail';
}
