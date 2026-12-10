import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'dsh_locator_types.dart';

/// Finds dsh in the user's environment and checks that it can run ACP.
Future<DshCli> locateDsh({
  String? namedPath,
  Map<String, String>? environment,
}) async {
  final env = environment ?? Platform.environment;
  final named = (namedPath ?? env['DSH_PATH'] ?? '').trim();
  if (named.isNotEmpty) return _cliFrom(named, env, named: true);

  final errors = <String>[];
  var found = false;
  for (final candidate in _candidates(env)) {
    if (!File(candidate).existsSync()) continue;
    found = true;
    try {
      return await _cliFrom(candidate, env);
    } on DshIncompatible catch (error) {
      errors.add('$candidate: $error');
    } on DshNotFound catch (error) {
      errors.add('$candidate: $error');
    }
  }
  if (!found) {
    throw const DshNotFound(
      'dsh is not installed',
      detail:
          'Install it (`npm i -g @deepseek-ai/dsh@0.2.2-rc.5`) or set DSH_PATH '
          'to its lib/bin.js.',
    );
  }
  throw DshIncompatible(
    'No supported dsh was found',
    detail: errors.join('\n'),
  );
}

Future<DshCli> _cliFrom(
  String path,
  Map<String, String> env, {
  bool named = false,
}) async {
  final file = File(path);
  if (!file.existsSync()) {
    throw DshNotFound(
      'dsh is not at $path',
      detail: 'Set DSH_PATH to the dsh CLI or its lib/bin.js.',
    );
  }
  final lower = path.toLowerCase();
  String executable;
  List<String> arguments;
  String? node;

  if (lower.endsWith('.js')) {
    node = _findNode(env, p.dirname(path));
    if (node == null) {
      throw const DshIncompatible(
        'dsh needs Node 24.9 or newer',
        detail: 'Node was not found on PATH.',
      );
    }
    executable = node;
    arguments = [path];
  } else if (lower.endsWith('.cmd') ||
      lower.endsWith('.bat') ||
      lower.endsWith('.ps1')) {
    final bin = _shimBin(path);
    if (bin == null) {
      throw DshIncompatible(
        'Could not resolve the dsh package behind $path',
        detail: 'Set DSH_PATH to node_modules/@deepseek-ai/dsh/lib/bin.js.',
      );
    }
    node = _findNode(env, p.dirname(path));
    if (node == null) {
      throw const DshIncompatible(
        'dsh needs Node 24.9 or newer',
        detail: 'Node was not found on PATH.',
      );
    }
    executable = node;
    arguments = [bin];
  } else if (lower.endsWith('.exe')) {
    executable = path;
    arguments = const [];
  } else {
    final bin = _shimBin(path);
    if (bin != null) {
      node = _findNode(env, p.dirname(path));
      if (node == null) {
        throw const DshIncompatible(
          'dsh needs Node 24.9 or newer',
          detail: 'Node was not found on PATH.',
        );
      }
      executable = node;
      arguments = [bin];
    } else {
      executable = path;
      arguments = const [];
    }
  }

  final version = await _versionOf(executable, arguments, env);
  if (!_acceptsVersion(version)) {
    throw DshIncompatible(
      'dsh $version is not supported',
      detail: 'This app expects 0.2.2-rc.3 through 0.2.2.',
    );
  }
  if (node != null) {
    final nodeVersion = await _nodeVersion(node, env);
    if (!_acceptsNode(nodeVersion)) {
      throw DshIncompatible(
        'Node $nodeVersion is too old for dsh',
        detail: 'dsh needs Node 24.9 or newer.',
      );
    }
  }
  return DshCli(
    executable: executable,
    arguments: arguments,
    version: version,
    node: node,
  );
}

Future<String> _versionOf(
  String executable,
  List<String> arguments,
  Map<String, String> env,
) async {
  try {
    final result = await Process.run(
      executable,
      [...arguments, '--version'],
      environment: env,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 10));
    final text = '${result.stdout}\n${result.stderr}';
    final match = RegExp(r'\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?').firstMatch(text);
    if (result.exitCode == 0 && match != null) return match.group(0)!;
    throw DshIncompatible(
      'dsh did not report a version',
      detail: text.trim().split('\n').take(6).join('\n'),
    );
  } on ProcessException catch (error) {
    throw DshIncompatible('Could not run dsh', detail: '$error');
  } on TimeoutException {
    throw const DshIncompatible('dsh did not answer --version in time');
  }
}

Future<String> _nodeVersion(String node, Map<String, String> env) async {
  try {
    final result = await Process.run(
      node,
      ['--version'],
      environment: env,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 10));
    final text = '${result.stdout}\n${result.stderr}';
    final match = RegExp(r'v?\d+\.\d+\.\d+').firstMatch(text);
    if (result.exitCode == 0 && match != null) return match.group(0)!;
    throw DshIncompatible(
      'Could not read the Node version',
      detail: text.trim(),
    );
  } on ProcessException catch (error) {
    throw DshIncompatible('Could not run Node', detail: '$error');
  } on TimeoutException {
    throw const DshIncompatible('Node did not answer --version in time');
  }
}

bool _acceptsVersion(String version) {
  final cleaned = version.split('+').first;
  final match = RegExp(r'^(\d+)\.(\d+)\.(\d+)(?:-(.+))?$').firstMatch(cleaned);
  if (match == null) return false;
  if (match.group(1) != '0' || match.group(2) != '2' || match.group(3) != '2') {
    return false;
  }
  final prerelease = match.group(4);
  if (prerelease == null || prerelease.isEmpty) return true;
  final parts = prerelease.split('.');
  if (parts.first != 'rc' || parts.length < 2) return false;
  final number = int.tryParse(parts[1]);
  return number != null && number >= 3;
}

bool _acceptsNode(String version) {
  final match = RegExp(r'v?(\d+)\.(\d+)\.\d+').firstMatch(version);
  if (match == null) return false;
  final major = int.parse(match.group(1)!);
  final minor = int.parse(match.group(2)!);
  return major > 24 || (major == 24 && minor >= 9);
}

String? _findNode(Map<String, String> env, String shimDir) {
  final name = Platform.isWindows ? 'node.exe' : 'node';
  final local = p.join(shimDir, name);
  if (File(local).existsSync()) return local;
  final path = env['PATH'] ?? '';
  final separator = Platform.isWindows ? ';' : ':';
  for (final dir in path.split(separator)) {
    if (dir.isEmpty) continue;
    final node = p.join(dir, name);
    if (File(node).existsSync()) return node;
  }
  if (Platform.isWindows) {
    for (final candidate in [
      if ((env['ProgramFiles'] ?? '').isNotEmpty)
        p.join(env['ProgramFiles']!, 'nodejs', 'node.exe'),
      if ((env['LOCALAPPDATA'] ?? '').isNotEmpty)
        p.join(env['LOCALAPPDATA']!, 'Programs', 'nodejs', 'node.exe'),
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}

String? _shimBin(String shim) {
  final dir = p.dirname(shim);
  final adjacent = [
    p.normalize(p.join(dir, '..', '@deepseek-ai', 'dsh', 'lib', 'bin.js')),
    p.normalize(
      p.join(dir, 'node_modules', '@deepseek-ai', 'dsh', 'lib', 'bin.js'),
    ),
    p.normalize(
      p.join(
        dir,
        '..',
        'lib',
        'node_modules',
        '@deepseek-ai',
        'dsh',
        'lib',
        'bin.js',
      ),
    ),
    p.normalize(
      p.join(
        dir,
        '..',
        '..',
        'node_modules',
        '@deepseek-ai',
        'dsh',
        'lib',
        'bin.js',
      ),
    ),
  ];
  for (final candidate in adjacent) {
    if (File(candidate).existsSync()) return candidate;
  }
  try {
    final text = File(shim).readAsStringSync();
    final match = RegExp(r'([^\s"]*bin\.js)').firstMatch(text);
    if (match != null) {
      final raw = match.group(1)!.replaceAll('%dp0%', '').replaceAll(r'\', '/');
      final candidate = p.normalize(p.join(dir, raw));
      if (File(candidate).existsSync()) return candidate;
    }
  } on FileSystemException {
    // Not a readable shim: the usual locations above are all there is.
  }
  return null;
}

List<String> _candidates(Map<String, String> env) {
  final path = env['PATH'] ?? '';
  final home = env[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? '';
  final separator = Platform.isWindows ? ';' : ':';
  final dirs = path.split(separator).where((dir) => dir.isNotEmpty);
  final candidates = <String>{};
  if (Platform.isWindows) {
    for (final dir in dirs) {
      for (final name in ['dsh.cmd', 'dsh.exe', 'dsh']) {
        candidates.add(p.join(dir, name));
      }
    }
    final appData = env['APPDATA'] ?? p.join(home, 'AppData', 'Roaming');
    final localAppData =
        env['LOCALAPPDATA'] ?? p.join(home, 'AppData', 'Local');
    candidates
      ..add(p.join(appData, 'npm', 'dsh.cmd'))
      ..add(p.join(appData, 'npm', 'dsh.exe'))
      ..add(p.join(localAppData, 'pnpm', 'dsh.cmd'))
      ..add(p.join(localAppData, 'Volta', 'bin', 'dsh.exe'));
  } else {
    for (final dir in dirs) {
      candidates.add(p.join(dir, 'dsh'));
    }
    candidates
      ..add(p.join(home, '.local', 'bin', 'dsh'))
      ..add('/usr/local/bin/dsh')
      ..add('/opt/homebrew/bin/dsh')
      ..add(p.join(home, '.npm-global', 'bin', 'dsh'));
  }
  return candidates.toList();
}
