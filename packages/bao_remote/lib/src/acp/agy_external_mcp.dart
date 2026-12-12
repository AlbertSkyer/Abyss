import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show AgentPaths;
import 'package:path/path.dart' as p;

/// One MCP server the user set up for Claude Code (not one of the app's own
/// SDK servers), as an ACP session is handed it.
class AgyExternalMcpServer {
  AgyExternalMcpServer({
    required this.name,
    required this.scope,
    required this.config,
    this.disabled = false,
  });

  final String name;

  /// `user` (`~/.claude.json`), `project` (`.mcp.json`), `local` (this
  /// folder's own in `~/.claude.json`), `plugin` (enabled plugin `.mcp.json`),
  /// or `flag` (the launch's settings).
  final String scope;
  final Map<String, Object?> config;

  /// Turned off: `/mcp` in this folder, the app's switches (a
  /// `mcp__<server>` deny rule), or its own `disabled` flag.
  final bool disabled;

  /// `stdio`, `http` or `sse`, as Claude Code reads it.
  String get type => switch (config['type']) {
    'streamable-http' || 'http' => 'http',
    final String type when type.isNotEmpty => type,
    _ => config['url'] is String ? 'http' : 'stdio',
  };

  /// What ACP's `session/new` takes for it (`McpServer`), its `${VAR}`s
  /// filled in from [environment]; null for what ACP cannot carry (an SDK
  /// server, no command or URL, a type it does not know).
  ///
  /// If [oauthTokens] has an `access_token` for `name|expandedUrl` and no
  /// explicit `Authorization` header is set, attaches `Bearer <token>`.
  Map<String, Object?>? toAcp(
    Map<String, String> environment, {
    Map<String, String> oauthTokens = const {},
  }) {
    String expand(Object? value) =>
        AgyExternalMcp.expandEnv('$value', environment);
    List<Map<String, Object?>> pairs(Object? map) => [
      if (map is Map)
        for (final MapEntry(:key, :value) in map.entries)
          if (value != null) {'name': '$key', 'value': expand(value)},
    ];
    switch (type) {
      case 'http' || 'sse':
        final url = config['url'];
        if (url is! String || url.trim().isEmpty) return null;
        final expandedUrl = expand(url);
        final headers = pairs(config['headers']);
        final hasAuth = headers.any(
          (h) => '${h['name']}'.toLowerCase() == 'authorization',
        );
        if (!hasAuth) {
          final token = oauthTokens['$name|$expandedUrl'];
          if (token != null && token.isNotEmpty) {
            headers.add({'name': 'Authorization', 'value': 'Bearer $token'});
          }
        }
        return {
          'type': type,
          'name': name,
          'url': expandedUrl,
          'headers': headers,
        };
      case 'stdio':
        final command = config['command'];
        if (command is! String || command.trim().isEmpty) return null;
        return {
          'name': name,
          'command': expand(command),
          'args': [
            if (config['args'] case final List<Object?> args)
              for (final arg in args)
                if (arg != null) expand(arg),
          ],
          'env': pairs(config['env']),
        };
    }
    return null;
  }

  /// Its row of `mcp_status`, no variable's value (a token) shown.
  Map<String, Object?> toStatus(String status) => {
    'name': name,
    'status': status,
    'scope': scope,
    'tools': const <Object?>[],
    'config': {
      'type': type,
      if (config['url'] case final String url) 'url': url,
    },
  };
}

/// The user's own MCP servers, found where Claude Code (and BaoCode's
/// `McpManager`) finds them, for an ACP session to be given: `agy acp` reads
/// none of Claude Code's files itself.
abstract final class AgyExternalMcp {
  /// The servers set up for [project]: the user's (`~/.claude.json`), the
  /// project's shared ones (`.mcp.json`, less those refused with
  /// `disabledMcpjsonServers`), this folder's own in `~/.claude.json`, and
  /// [flagSettings]' `mcpServers`, a later one of a name over an earlier.
  ///
  /// Those turned off are kept, [AgyExternalMcpServer.disabled]: in this
  /// folder's `disabledMcpServers`, denied whole by a `mcp__<server>` rule
  /// of [flagSettings] (the app's switches), or `disabled: true` itself.
  static List<AgyExternalMcpServer> discover({
    required AgentPaths paths,
    required String project,
    Map<String, Object?> flagSettings = const {},
  }) {
    final claudeJson = _readJson(paths.claudeJson);
    final state = _projectState(claudeJson['projects'], project);
    final settings = [
      _readJson(paths.userSettings),
      _readJson(p.join(project, '.claude', 'settings.json')),
      _readJson(p.join(project, '.claude', 'settings.local.json')),
      flagSettings,
    ];
    final rejected = {
      ..._names(state['disabledMcpjsonServers']),
      for (final layer in settings) ..._names(layer['disabledMcpjsonServers']),
    };
    final off = _names(state['disabledMcpServers']);
    final denied = deniedServers(flagSettings);

    final found = <String, (String, Map<String, Object?>)>{};
    void add(String scope, Object? servers) {
      if (servers is! Map) return;
      for (final MapEntry(:key, :value) in servers.entries) {
        if (key is! String || key.isEmpty || value is! Map) continue;
        found.remove(key);
        found[key] = (scope, value.cast<String, Object?>());
      }
    }

    add('user', claudeJson['mcpServers']);
    final shared = _readJson(p.join(project, '.mcp.json'))['mcpServers'];
    if (shared is Map) {
      add('project', {
        for (final MapEntry(:key, :value) in shared.entries)
          if (!rejected.contains(key)) key: value,
      });
    }
    add('local', state['mcpServers']);
    add('flag', flagSettings['mcpServers']);
    for (final MapEntry(key: name, value: config)
        in _discoverPluginServers(paths, settings).entries) {
      add('plugin', {name: config});
    }

    return [
      for (final MapEntry(key: name, value: (scope, config)) in found.entries)
        if (config['type'] != 'sdk')
          AgyExternalMcpServer(
            name: name,
            scope: scope,
            config: config,
            disabled:
                off.contains(name) ||
                denied.contains(normalize(name)) ||
                config['disabled'] == true,
          ),
    ];
  }

  /// The servers [flagSettings]' `permissions.deny` turns off whole
  /// (`mcp__<server>`, as the app's switches write it), by normalized name.
  static Set<String> deniedServers(Map<String, Object?> flagSettings) {
    final permissions = flagSettings['permissions'];
    if (permissions is! Map) return const {};
    return {
      for (final rule in _names(permissions['deny']))
        // A tool's rule (`mcp__<server>__<tool>`) matches no server's name.
        if (rule.startsWith('mcp__') && rule.length > 5) rule.substring(5),
    };
  }

  /// [name] as it is part of a tool's name (Claude Code's).
  static String normalize(String name) =>
      name.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');

  /// [text] with `${VAR}` and `${VAR:-default}` filled in from [env], as
  /// Claude Code does.
  static String expandEnv(String text, Map<String, String> env) =>
      text.replaceAllMapped(
        RegExp(r'\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}'),
        (m) {
          final value = env[m[1]!] ?? Platform.environment[m[1]!];
          return value != null && value.isNotEmpty ? value : (m[2] ?? '');
        },
      );

  static Map<String, Object?> _discoverPluginServers(
    AgentPaths paths,
    List<Map<String, Object?>> settings,
  ) {
    final enabled = <String, bool>{};
    for (final layer in settings) {
      final raw = layer['enabledPlugins'];
      if (raw is! Map) continue;
      for (final MapEntry(:key, :value) in raw.entries) {
        if (key is String && value is bool) enabled[key] = value;
      }
    }
    if (!enabled.values.any((v) => v)) return const {};
    final installed = _readJson(
      p.join(paths.pluginsDir, 'installed_plugins.json'),
    )['plugins'];
    if (installed is! Map) return const {};

    final out = <String, Object?>{};
    for (final MapEntry(:key, :value) in installed.entries) {
      if (key is! String || enabled[key] != true) continue;
      final install = switch (value) {
        final List<Object?> list when list.isNotEmpty && list.first is Map =>
          (list.first as Map).cast<String, Object?>(),
        final Map map => map.cast<String, Object?>(),
        _ => const <String, Object?>{},
      };
      final root = install['installPath'];
      if (root is! String || !Directory(root).existsSync()) continue;
      var manifest = _readJson(p.join(root, '.claude-plugin', 'plugin.json'));
      if (manifest.isEmpty) manifest = _readJson(p.join(root, 'plugin.json'));
      final pluginName = manifest['name'] is String
          ? manifest['name'] as String
          : key.split('@').first;

      final given = manifest['mcpServers'];
      Map<String, Object?> rawServers = const {};
      if (given is Map) {
        rawServers = given.cast<String, Object?>();
      } else {
        final path = given is String
            ? p.join(root, given)
            : p.join(root, '.mcp.json');
        final json = _readJson(path);
        rawServers = json['mcpServers'] is Map
            ? (json['mcpServers'] as Map).cast<String, Object?>()
            : json;
      }
      for (final MapEntry(key: srvName, value: srvConfig) in rawServers.entries) {
        if (srvConfig is Map) {
          out['plugin:$pluginName:$srvName'] = _expandPluginRoot(
            srvConfig.cast<String, Object?>(),
            root,
          );
        }
      }
    }
    return out;
  }

  static Object? _expandPluginRoot(Object? value, String root) => switch (value) {
    final String text => text.replaceAll(r'${CLAUDE_PLUGIN_ROOT}', root),
    final Map map => <String, Object?>{
      for (final MapEntry(:key, :value) in map.entries)
        '$key': _expandPluginRoot(value, root),
    },
    final List list => [for (final item in list) _expandPluginRoot(item, root)],
    _ => value,
  };

  /// Reads stored `bao_agent` OAuth access tokens (`name|url` -> `access_token`)
  /// from `.abyss-mcp-oauth.json` / `.baocode-mcp-oauth.json` in [paths.configDir].
  static Map<String, String> loadOAuthTokens(AgentPaths paths) {
    final tokens = <String, String>{};
    for (final fileName in const [
      '.abyss-mcp-oauth.json',
      '.baocode-mcp-oauth.json',
    ]) {
      final raw = _readJson(p.join(paths.configDir, fileName));
      for (final MapEntry(:key, :value) in raw.entries) {
        if (value is Map && value['access_token'] is String) {
          final token = value['access_token'] as String;
          if (token.isNotEmpty) tokens.putIfAbsent(key, () => token);
        }
      }
    }
    return tokens;
  }

  /// [project]'s entry of `~/.claude.json`'s `projects`: by its path as
  /// given, else as Claude Code writes it on Windows (`/`, any case).
  static Map<String, Object?> _projectState(Object? projects, String project) {
    if (projects is! Map) return const {};
    if (projects[project] case final Map state) {
      return state.cast<String, Object?>();
    }
    final wanted = _projectKey(project);
    for (final MapEntry(:key, :value) in projects.entries) {
      if (key is String && value is Map && _projectKey(key) == wanted) {
        return value.cast<String, Object?>();
      }
    }
    return const {};
  }

  static String _projectKey(String path) {
    var normal = p.normalize(path).replaceAll(r'\', '/');
    while (normal.length > 1 && normal.endsWith('/')) {
      normal = normal.substring(0, normal.length - 1);
    }
    return Platform.isWindows ? normal.toLowerCase() : normal;
  }

  static Set<String> _names(Object? value) => {
    if (value is List)
      for (final name in value)
        if (name is String && name.isNotEmpty) name,
  };

  static Map<String, Object?> _readJson(String path) {
    try {
      final file = File(path);
      if (!file.existsSync()) return const {};
      final text = file.readAsStringSync().trim();
      if (text.isEmpty) return const {};
      final decoded = jsonDecode(text);
      if (decoded is Map) return decoded.cast<String, Object?>();
    } on Object {
      // Unreadable or malformed: as if it set nothing.
    }
    return const {};
  }
}
