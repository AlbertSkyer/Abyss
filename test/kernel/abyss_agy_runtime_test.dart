import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' show AcpExit, AcpTransport, AgyBuild;
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_guarded_acp_transport.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _identity = AbyssAgyProposalIdentity(
  pluginName: 'abyss-proposal-probe',
  serverKey: 'abyss_probe',
);
const _serverName = 'abyss-proposal-probe_abyss_probe';
const _secret = '0123456789abcdef0123456789abcdef';
final _endpoint = AbyssAgyMcpEndpoint(
  Uri.parse('http://127.0.0.1:43123/$_secret'),
);

class _RecordingLauncher implements AbyssAgyProcessLauncher {
  final specs = <AbyssAgyLaunchSpec>[];
  final transports = <_FakeTransport>[];

  @override
  Future<AcpTransport> start(AbyssAgyLaunchSpec spec) async {
    specs.add(spec);
    final transport = _FakeTransport();
    transports.add(transport);
    return transport;
  }
}

class _DelayedLauncher implements AbyssAgyProcessLauncher {
  final entered = Completer<void>();
  final ready = Completer<AcpTransport>();

  @override
  Future<AcpTransport> start(AbyssAgyLaunchSpec spec) {
    entered.complete();
    return ready.future;
  }
}

class _FakeTransport implements AcpTransport {
  final _messages = StreamController<Map<String, Object?>>.broadcast();
  final _exit = Completer<AcpExit>();

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<AcpExit> get exited => _exit.future;

  @override
  void write(Map<String, Object?> message) {}

  @override
  void close() {
    if (_exit.isCompleted) return;
    _exit.complete(const AcpExit(0));
    unawaited(_messages.close());
  }
}

void main() {
  late Directory temp;
  late Directory project;
  late Directory home;
  late Directory systemRoot;
  late File powershell;
  late File source;
  late AgyBuild build;
  late Map<String, String> parentEnvironment;
  late String rootPath;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('abyss-agy-guard-');
    rootPath = p.join(temp.path, 'guard-root');
    project = Directory(p.join(temp.path, 'project'))
      ..createSync(recursive: true);
    home = Directory(p.join(temp.path, 'home'))..createSync(recursive: true);
    systemRoot = Directory(p.join(temp.path, 'windows'))
      ..createSync(recursive: true);
    powershell = File(
      p.join(
        systemRoot.path,
        'System32',
        'WindowsPowerShell',
        'v1.0',
        'powershell.exe',
      ),
    )..createSync(recursive: true);
    powershell.writeAsBytesSync(const [1, 2, 3]);
    final bytes = utf8.encode('synthetic agy 1.5.20 windows x64 build');
    source = File(p.join(temp.path, 'agy-1.5.20.exe'))..writeAsBytesSync(bytes);
    build = AgyBuild(
      version: '1.5.20',
      target: 'windows_amd64',
      url: AbyssAgyOfficialBuild.url,
      sha512: sha512.convert(bytes).toString(),
    );
    parentEnvironment = {
      'SYSTEMROOT': systemRoot.path,
      'WINDIR': systemRoot.path,
      'SYSTEMDRIVE': p.rootPrefix(systemRoot.path),
      'COMSPEC': p.join(systemRoot.path, 'System32', 'cmd.exe'),
      'PATHEXT': '.COM;.EXE;.BAT;.CMD',
      'PROCESSOR_ARCHITECTURE': 'AMD64',
      'PATH': p.join(home.path, 'real-bin', 'secret-tool.exe'),
      'USERPROFILE': home.path,
      'APPDATA': p.join(home.path, 'AppData', 'Roaming'),
      'LOCALAPPDATA': p.join(home.path, 'AppData', 'Local'),
      'OPENAI_API_KEY': 'sk-sentinel-not-a-real-key',
      'GOOGLE_APPLICATION_CREDENTIALS': p.join(
        home.path,
        '.config',
        'gcp.json',
      ),
      'HTTPS_PROXY': 'http://sentinel.invalid',
    };
  });

  tearDown(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  AbyssAgyGuard makeGuard({
    String? root,
    String? projectRoot,
    String? homeDirectory,
    String? powershellPath,
    AgyBuild? pinnedBuild,
    bool allowUnofficialBuild = true,
    bool isAbyss = true,
    bool isWindows = true,
    AbyssAgyProposalIdentity identity = _identity,
    AbyssAgyMcpEndpoint? mcpEndpoint,
  }) => AbyssAgyGuard(
    root: root ?? rootPath,
    projectRoot: projectRoot ?? project.path,
    proposalIdentity: identity,
    mcpEndpoint: mcpEndpoint,
    parentEnvironment: parentEnvironment,
    homeDirectory: homeDirectory ?? home.path,
    powershellPath: powershellPath ?? powershell.path,
    pinnedBuild: pinnedBuild ?? build,
    allowUnofficialBuild: allowUnofficialBuild,
    isAbyss: isAbyss,
    isWindows: isWindows,
  );

  Matcher throwsGuard(AbyssAgyGuardCode code) => throwsA(
    isA<AbyssAgyGuardException>().having((error) => error.code, 'code', code),
  );

  test('shutdown waits for a process created during runtime launch', () async {
    final guard = makeGuard(mcpEndpoint: _endpoint);
    await guard.prepare(binarySource: source);
    final launcher = _DelayedLauncher();
    final runtime = AbyssPreparedAgyRuntime(guard, launcher: launcher);
    final opening = expectLater(
      runtime.start(runtime.workspace),
      throwsA(anything),
    );
    await launcher.entered.future;
    var stopped = false;
    final stopping = runtime.stopAll().then((_) => stopped = true);
    await Future<void>.delayed(Duration.zero);
    expect(stopped, isFalse);
    final process = _FakeTransport();
    launcher.ready.complete(process);
    await opening;
    await stopping;
    expect(process._exit.isCompleted, isTrue);
  });

  group('official 1.5.20 Windows manifest fixture', () {
    test('pins exactly the official version, URL and SHA-512', () {
      expect(AbyssAgyOfficialBuild.version, '1.5.20');
      expect(AbyssAgyOfficialBuild.target, 'windows_amd64');
      expect(
        AbyssAgyOfficialBuild.url,
        'https://storage.googleapis.com/antigravity-public/antigravity-cli/'
        '1.5.20-6722198040346624/windows-x64/cli_windows_x64.exe',
      );
      expect(
        AbyssAgyOfficialBuild.sha512,
        '6211afaf34960ef8b25650297d160362e1cc3fdab13747f84da1c33f32869a44'
        '165666f3fdbf813dc11796fcb9bbe7f7c0eac43d1ccee535bce86b95d0ad3fc5',
      );
      expect(AbyssAgyOfficialBuild.sha512, hasLength(128));
      AbyssAgyOfficialBuild.verifyManifest(AbyssAgyOfficialBuild.manifest);
      expect(AbyssAgyOfficialBuild.build.version, '1.5.20');
      expect(AbyssAgyOfficialBuild.build.target, 'windows_amd64');
      expect(AbyssAgyOfficialBuild.build.sha512, AbyssAgyOfficialBuild.sha512);
    });

    test('rejects a manifest for another version, URL, target or digest', () {
      for (final manifest in [
        {...AbyssAgyOfficialBuild.manifest, 'version': '1.5.21'},
        {...AbyssAgyOfficialBuild.manifest, 'target': 'windows_arm64'},
        {
          ...AbyssAgyOfficialBuild.manifest,
          'url':
              'https://storage.googleapis.com/antigravity-public/'
              'antigravity-cli/other.exe',
        },
        {
          ...AbyssAgyOfficialBuild.manifest,
          'sha512': List.filled(128, '0').join(),
        },
      ]) {
        expect(
          () => AbyssAgyOfficialBuild.verifyManifest(manifest),
          throwsGuard(AbyssAgyGuardCode.manifestMismatch),
        );
      }
    });
  });

  group('closed product gate', () {
    test('refuses outside Abyss and outside Windows', () async {
      await expectLater(
        makeGuard(isAbyss: false).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.unsupportedEdition),
      );
      await expectLater(
        makeGuard(isWindows: false).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.unsupportedPlatform),
      );
      expect(Directory(rootPath).existsSync(), isFalse);
    });

    test('production defaults to the official pinned build', () {
      final guard = AbyssAgyGuard(
        root: rootPath,
        projectRoot: project.path,
        proposalIdentity: _identity,
      );
      expect(guard.pinnedBuild, AbyssAgyOfficialBuild.build);
      expect(
        AbyssAgyGuard.defaultRoot(p.join(temp.path, 'data')),
        p.join(temp.path, 'data', 'antigravity', 'abyss-guard'),
      );
    });

    test('does not fall back to a system binary or updater', () async {
      final systemAgy = File(p.join(home.path, 'real-bin', 'antigravity.exe'))
        ..createSync(recursive: true);
      systemAgy.writeAsBytesSync(utf8.encode('untrusted system agy'));
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.binaryMissing),
      );
      expect(Directory(rootPath).existsSync(), isFalse);
    });
  });

  group('host-owned isolated root', () {
    test('rejects a root inside the real project or a real profile', () async {
      await expectLater(
        makeGuard(root: p.join(project.path, 'guard'))
            .prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.invalidRoot),
      );
      await expectLater(
        makeGuard(root: p.join(home.path, '.gemini', 'guard'))
            .prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.invalidRoot),
      );
      await expectLater(
        makeGuard(root: home.path).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.invalidRoot),
      );
    });

    test('rejects a non-empty root without guard.json', () async {
      final foreign = Directory(rootPath)..createSync(recursive: true);
      File(p.join(foreign.path, 'notes.txt')).writeAsStringSync('not ours');
      await expectLater(
        makeGuard().prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.rootNotOwned),
      );
    });

    test('rejects a missing host PowerShell before writing state', () async {
      await expectLater(
        makeGuard(
          powershellPath: p.join(temp.path, 'missing', 'powershell.exe'),
        ).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.hostToolMissing),
      );
      expect(Directory(rootPath).existsSync(), isFalse);
    });
  });

  group('first guarded preparation', () {
    test(
      'stages a verified binary, isolated home and clean specification',
      () async {
        final prepared = await makeGuard().prepare(binarySource: source);
        final spec = prepared.spec;

        expect(
          spec.executable,
          p.join(rootPath, 'bin', '1.5.20', 'antigravity.exe'),
        );
        expect(File(spec.executable).existsSync(), isTrue);
        expect(
          sha512.convert(File(spec.executable).readAsBytesSync()).toString(),
          build.sha512,
        );
        expect(spec.workingDirectory, p.join(rootPath, 'workspace'));
        expect(spec.workingDirectory, isNot(project.path));
        expect(p.isWithin(project.path, spec.workingDirectory), isFalse);
        expect(
          Directory(spec.workingDirectory).listSync(followLinks: false),
          isEmpty,
        );
        expect(source.existsSync(), isTrue);

        expect(spec.includeParentEnvironment, isFalse);
        expect(spec.arguments, [
          'acp',
          '--stdio',
          '--disable-telemetry',
          '--gemini-dir',
          p.join(rootPath, 'home', '.gemini'),
          '--process-per-session',
          '--include-default-customizations=false',
        ]);
        expect(spec.arguments.join('\n'), isNot(contains(project.path)));
        expect(spec.arguments.join('\n'), isNot(contains('--version')));
        expect(spec.arguments.join('\n'), isNot(contains('update')));
        expect(spec.arguments.join('\n'), isNot(contains('--agent')));
        expect(spec.environment['USERPROFILE'], p.join(rootPath, 'home'));
        expect(spec.environment['HOME'], p.join(rootPath, 'home'));
        expect(
          spec.environment['APPDATA'],
          p.join(rootPath, 'home', 'AppData', 'Roaming'),
        );
        expect(
          spec.environment['LOCALAPPDATA'],
          p.join(rootPath, 'home', 'AppData', 'Local'),
        );
        expect(
          spec.environment['XDG_CONFIG_HOME'],
          p.join(rootPath, 'home', '.config'),
        );
        expect(spec.environment['TEMP'], p.join(rootPath, 'tmp'));
        expect(spec.environment['TMP'], p.join(rootPath, 'tmp'));
        expect(spec.environment['AGY_CLI_DISABLE_AUTO_UPDATE'], 'true');
        expect(spec.environment['PATH'], isNot(contains('real-bin')));
        expect(spec.environment.containsKey('OPENAI_API_KEY'), isFalse);
        expect(
          spec.environment.containsKey('GOOGLE_APPLICATION_CREDENTIALS'),
          isFalse,
        );
        expect(spec.environment.containsKey('HTTPS_PROXY'), isFalse);
        expect(
          spec.environment.values.join('\n'),
          isNot(contains(project.path)),
        );
        expect(
          spec.environment.values.join('\n'),
          isNot(contains('sk-sentinel-not-a-real-key')),
        );

        final config =
            jsonDecode(File(spec.hooksConfigPath).readAsStringSync()) as Map;
        expect(config.keys, ['abyss-guard']);
        final preToolUse = (config['abyss-guard'] as Map)['PreToolUse'] as List;
        expect(preToolUse, hasLength(1));
        final entry = preToolUse.single as Map;
        expect(entry['matcher'], '.*');
        final hooks = entry['hooks'] as List;
        expect(hooks, hasLength(1));
        final hook = hooks.single as Map;
        expect(hook['type'], 'command');
        expect(hook['timeout'], lessThanOrEqualTo(10));
        expect('${hook['command']}', contains(powershell.path));
        expect('${hook['command']}', contains(spec.hookScriptPath));
        expect(hook.containsKey('permissionOverrides'), isFalse);

        final script = File(spec.hookScriptPath).readAsStringSync();
        expect(script, contains("'$_serverName'"));
        expect(script, contains("'call_mcp_tool'"));
        expect(script, contains("'request_dispatch'"));
        expect(script, contains("'task_status'"));
        expect(script, contains("'list_members'"));
        expect(script, contains("'ServerName'"));
        expect(script, contains("'ToolName'"));
        expect(script, contains("'Arguments'"));
        expect(script, contains(AbyssAgyHookPolicy.denyReason));
        expect(script, contains('-cne'));
        expect(script, contains('-ccontains'));
        expect(script, isNot(contains('-like')));
        expect(script, isNot(contains('mcp__')));

        final manifest = jsonDecode(
          File(p.join(rootPath, 'guard.json')).readAsStringSync(),
        ) as Map;
        expect(manifest['format'], 1);
        expect(manifest['edition'], 'Abyss');
        expect(manifest['version'], '1.5.20');
        expect(manifest['sha512'], build.sha512);
        final proposal = manifest['proposal'] as Map;
        expect(proposal['serverName'], _serverName);
        expect(proposal['toolName'], 'call_mcp_tool');
        expect(proposal['allowedToolNames'], [
          'list_members',
          'request_dispatch',
          'task_status',
        ]);
        expect(manifest.containsKey('mcp'), isFalse);
        expect(Directory(p.join(rootPath, 'plugin')).existsSync(), isFalse);
      },
    );

    test('is idempotent and accepts no binary source once owned', () async {
      await makeGuard().prepare(binarySource: source);
      final again = await makeGuard().prepare();
      expect(
        again.spec.executable,
        p.join(rootPath, 'bin', '1.5.20', 'antigravity.exe'),
      );
      await expectLater(
        makeGuard().prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects a source that does not match the pinned manifest', () async {
      final modified = File(p.join(temp.path, 'modified.exe'))
        ..writeAsBytesSync(utf8.encode('different bytes'));
      await expectLater(
        makeGuard().prepare(binarySource: modified),
        throwsGuard(AbyssAgyGuardCode.manifestMismatch),
      );
      expect(Directory(rootPath).existsSync(), isFalse);
    });
  });

  group('state verification', () {
    test('rejects a modified hook config', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      File(prepared.spec.hooksConfigPath).writeAsStringSync('{}');
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects a modified hook script', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      File(prepared.spec.hookScriptPath).writeAsStringSync('exit 0');
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects an extra hook event in the host-owned config', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      final configFile = File(prepared.spec.hooksConfigPath);
      final config = jsonDecode(configFile.readAsStringSync()) as Map;
      (config['abyss-guard'] as Map)['PostToolUse'] = const [];
      configFile.writeAsStringSync(jsonEncode(config));
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects an extra file in the host-owned config', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      File(p.join(p.dirname(prepared.spec.hooksConfigPath), 'extra.json'))
          .writeAsStringSync('{}');
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects a deleted guard file or binary', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      File(prepared.spec.hookScriptPath).deleteSync();
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateMissing),
      );
    });

    test('rejects a deleted binary', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      File(prepared.spec.executable).deleteSync();
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateMissing),
      );
    });

    test('rejects a modified binary', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      File(prepared.spec.executable).writeAsBytesSync(utf8.encode('tampered'));
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.binaryModified),
      );
    });

    test('rejects a deleted guard.json as an unowned root', () async {
      await makeGuard().prepare(binarySource: source);
      File(p.join(rootPath, 'guard.json')).deleteSync();
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.rootNotOwned),
      );
    });

    test('rejects a modified guard.json', () async {
      await makeGuard().prepare(binarySource: source);
      File(p.join(rootPath, 'guard.json')).writeAsStringSync('{}');
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects an extra root entry or a dirty workspace', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      File(p.join(prepared.spec.workspaceDirectory, 'leftover.txt'))
          .writeAsStringSync('stale');
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.workspaceNotClean),
      );
    });
  });

  group('canonical 1.5.20 MCP hook policy', () {
    Map<String, Object?> canonical(
      String server,
      String tool, {
      Object? arguments_ = const {'task': 'matrix'},
      Map<String, Object?>? extraArgs,
      String callName = 'call_mcp_tool',
    }) => {
      'toolCall': {
        'name': callName,
        'args': {
          'ServerName': server,
          'ToolName': tool,
          'Arguments': arguments_,
          ...?extraArgs,
        },
      },
    };

    test(
      'allows exactly call_mcp_tool with the audited args and three tools',
      () {
        for (final tool in AbyssAgyProposalIdentity.allowedToolNames) {
          for (final payload in [
            canonical(_serverName, tool),
            canonical(_serverName, tool, arguments_: const {}),
            {...canonical(_serverName, tool), 'extraTopLevel': true},
          ]) {
            final result = AbyssAgyHookPolicy.evaluate(
              jsonEncode(payload),
              allowedServerName: _serverName,
            );
            expect(result.allowed, isTrue, reason: '$payload');
            expect(result.toJson(), {'decision': 'allow'});
          }
        }
      },
    );

    test('denies every other tool, server, shape and malformed payload', () {
      final denied = <String>[
        jsonEncode(canonical('evil_proposal_abyss_probe', 'request_dispatch')),
        jsonEncode(canonical('${_serverName}_suffix', 'request_dispatch')),
        jsonEncode(canonical(_serverName, 'request_dispatch ')),
        jsonEncode(canonical(_serverName, 'Request_dispatch')),
        jsonEncode(canonical(_serverName, 'delete_session')),
        jsonEncode(canonical(_serverName, 'invoke_subagent')),
        jsonEncode(canonical(_serverName, 'task_status', callName: 'Task')),
        jsonEncode(
          canonical(_serverName, 'task_status', callName: 'mcp__x__y'),
        ),
        jsonEncode(
          canonical(_serverName, 'task_status', callName: 'call_mcp_tool '),
        ),
        jsonEncode(canonical(_serverName, 'task_status', arguments_: 'x')),
        jsonEncode(canonical(_serverName, 'task_status', arguments_: [1])),
        jsonEncode(canonical(_serverName, 'task_status', arguments_: null)),
        jsonEncode(
          canonical(
            _serverName,
            'task_status',
            extraArgs: const {'Extra': true},
          ),
        ),
        jsonEncode({
          'toolCall': {
            'name': 'call_mcp_tool',
            'args': {'ServerName': _serverName, 'ToolName': 'task_status'},
          },
        }),
        jsonEncode({
          'toolCall': {
            'name': 'call_mcp_tool',
            'args': {
              'ServerName': 42,
              'ToolName': 'task_status',
              'Arguments': {},
            },
          },
        }),
        jsonEncode({
          'toolCall': {
            'name': 'call_mcp_tool',
            'args': {
              'ServerName': _serverName,
              'ToolName': 42,
              'Arguments': {},
            },
          },
        }),
        jsonEncode({
          'toolCall': {'name': 'call_mcp_tool', 'args': 'string'},
        }),
        jsonEncode({
          'toolCall': {'name': 'call_mcp_tool'},
        }),
        jsonEncode({'toolCall': []}),
        jsonEncode({}),
        'not json',
        '',
      ];
      for (final raw in denied) {
        final result = AbyssAgyHookPolicy.evaluate(
          raw,
          allowedServerName: _serverName,
        );
        expect(result.allowed, isFalse, reason: raw);
        expect(result.toJson(), {
          'decision': 'deny',
          'reason': AbyssAgyHookPolicy.denyReason,
        });
      }
    });

    test('denies an oversized hook payload', () {
      final raw = List.filled(AbyssAgyHookPolicy.maxInputBytes + 1, 'x').join();
      final result = AbyssAgyHookPolicy.evaluate(
        raw,
        allowedServerName: _serverName,
      );
      expect(result.allowed, isFalse);
    });

    test(
      'generated script mirrors the canonical structure and fails closed',
      () {
        final script = AbyssAgyHookPolicy.scriptFor(_serverName);
        expect(script, contains("'$_serverName'"));
        expect(script, contains("'call_mcp_tool'"));
        expect(script, contains('-cne'));
        expect(script, contains('-ccontains'));
        expect(script, contains("'ServerName'"));
        expect(script, contains("'ToolName'"));
        expect(script, contains("'Arguments'"));
        expect(script, isNot(contains('-like')));
        expect(script, isNot(contains('mcp__')));
        expect(script, contains(AbyssAgyHookPolicy.denyReason));
        expect(script, contains('catch'));
        expect(
          () => AbyssAgyHookPolicy.scriptFor("abyss'x"),
          throwsGuard(AbyssAgyGuardCode.invalidIdentity),
        );
        const bad = AbyssAgyProposalIdentity(pluginName: "x'", serverKey: 'y');
        expect(
          () => bad.validate(),
          throwsGuard(AbyssAgyGuardCode.invalidIdentity),
        );
      },
    );
  });

  group('authenticated MCP endpoint', () {
    test('accepts only authenticated loopback http URLs', () {
      expect(_endpoint.uri.toString(), 'http://127.0.0.1:43123/$_secret');
      expect(
        AbyssAgyMcpEndpoint(Uri.parse('http://localhost:1/$_secret')).uri.host,
        'localhost',
      );
      expect(
        AbyssAgyMcpEndpoint(Uri.parse('http://[::1]:8080/$_secret')).uri.host,
        '::1',
      );
      for (final raw in [
        'https://127.0.0.1:43123/$_secret',
        'http://10.0.0.1:43123/$_secret',
        'http://0.0.0.0:43123/$_secret',
        'http://evil.example:43123/$_secret',
        'http://127.0.0.1/$_secret',
        'http://user:pass@127.0.0.1:43123/$_secret',
        'http://127.0.0.1:43123/$_secret?x=1',
        'http://127.0.0.1:43123/$_secret#frag',
        'http://127.0.0.1:43123/short',
        'http://127.0.0.1:43123/a/b',
        'http://127.0.0.1:43123/',
      ]) {
        expect(
          () => AbyssAgyMcpEndpoint(Uri.parse(raw)),
          throwsGuard(AbyssAgyGuardCode.invalidEndpoint),
          reason: raw,
        );
      }
    });
  });

  group('predeclared MCP plugin', () {
    test('writes the tracked config and exact install steps', () async {
      final prepared = await makeGuard(mcpEndpoint: _endpoint)
          .prepare(binarySource: source);
      final spec = prepared.spec;
      expect(spec.mcpPluginDirectory, p.join(rootPath, 'plugin'));
      expect(spec.mcpConfigPath, p.join(rootPath, 'plugin', 'mcp_config.json'));

      final plugin = jsonDecode(
        File(p.join(rootPath, 'plugin', 'plugin.json')).readAsStringSync(),
      ) as Map;
      expect(plugin, {'name': 'abyss-proposal-probe', 'version': '1.0.0'});

      final mcp =
          jsonDecode(File(spec.mcpConfigPath!).readAsStringSync()) as Map;
      expect(mcp, {
        'mcpServers': {
          'abyss_probe': {'url': _endpoint.uri.toString()},
        },
      });
      final server = ((mcp['mcpServers'] as Map)['abyss_probe'] as Map);
      expect(server.keys, ['url']);
      expect(server.containsKey('headers'), isFalse);

      final manifest = jsonDecode(
        File(p.join(rootPath, 'guard.json')).readAsStringSync(),
      ) as Map;
      final mcpTracked = manifest['mcp'] as Map;
      expect(mcpTracked['plugin'], 'plugin');
      expect(mcpTracked['endpoint'], {
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 43123,
        'urlSha256': sha256
            .convert(utf8.encode(_endpoint.uri.toString()))
            .toString(),
      });
      expect(jsonEncode(manifest), isNot(contains(_secret)));
      expect(jsonEncode(spec.toJson()), isNot(contains(_secret)));

      final steps = prepared.mcpInstallSteps!;
      expect(steps.executable, spec.executable);
      expect(steps.pluginDirectory, p.join(rootPath, 'plugin'));
      expect(steps.workingDirectory, p.join(rootPath, 'workspace'));
      expect(steps.environment, spec.environment);
      expect(steps.serverName, _serverName);
      expect(steps.validateArguments, [
        'plugin',
        'validate',
        '--strict',
        p.join(rootPath, 'plugin'),
      ]);
      expect(steps.installArguments, [
        'plugin',
        'install',
        p.join(rootPath, 'plugin'),
      ]);
      expect(steps.listArguments, ['plugin', 'list', '--json']);
      expect(steps.uninstallArguments, [
        'plugin',
        'uninstall',
        'abyss-proposal-probe',
      ]);
      expect(steps.toJson().toString(), isNot(contains(_secret)));

      final again = await makeGuard(mcpEndpoint: _endpoint).prepare();
      expect(again.mcpInstallSteps, isNotNull);
    });

    test('fails closed on a changed, missing or unexpected plugin', () async {
      await makeGuard(mcpEndpoint: _endpoint).prepare(binarySource: source);
      await expectLater(
        makeGuard().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );

      File(p.join(rootPath, 'plugin', 'mcp_config.json'))
          .writeAsStringSync('{}');
      await expectLater(
        makeGuard(mcpEndpoint: _endpoint).prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test(
      'permits only the observed runtime configuration on restart',
      () async {
        final guard = makeGuard(mcpEndpoint: _endpoint);
        await guard.prepare(binarySource: source);
        final config = File(p.join(guard.configDirectory, 'config.json'));
        final mcp = File(p.join(guard.configDirectory, 'mcp_config.json'));
        await mcp.writeAsString('');
        await config.writeAsString(
          jsonEncode({
            'plugins': {
              _identity.pluginName: {'enabled': true},
              'swarm': {'enabled': true},
            },
          }),
        );
        expect(await guard.prepare(), isA<AbyssAgyPrepared>());
        await mcp.writeAsString('{"mcpServers":{"unexpected":{}}}');
        await expectLater(
          guard.prepare(),
          throwsGuard(AbyssAgyGuardCode.stateModified),
        );
        await mcp.writeAsString('');
        await config.writeAsString(
          jsonEncode({
            'plugins': {
              _identity.pluginName: {'enabled': true},
              'unexpected': {'enabled': true},
            },
          }),
        );
        await expectLater(
          guard.prepare(),
          throwsGuard(AbyssAgyGuardCode.stateModified),
        );
      },
    );

    test('verifies the installed plugin copy, not only its source', () async {
      final guard = makeGuard(mcpEndpoint: _endpoint);
      await guard.prepare(binarySource: source);
      final install = await Directory(
        p.join(guard.configDirectory, 'plugins', _identity.pluginName),
      ).create(recursive: true);
      await File(guard.pluginJsonPath)
          .copy(p.join(install.path, 'plugin.json'));
      final installedMcp = await File(guard.mcpConfigPath)
          .copy(p.join(install.path, 'mcp_config.json'));
      expect(await guard.prepare(), isA<AbyssAgyPrepared>());
      await installedMcp.writeAsString('{}');
      await expectLater(
        guard.prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects a different endpoint for an owned root', () async {
      await makeGuard(mcpEndpoint: _endpoint).prepare(binarySource: source);
      final other = AbyssAgyMcpEndpoint(
        Uri.parse('http://127.0.0.1:43124/$_secret'),
      );
      await expectLater(
        makeGuard(mcpEndpoint: other).prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects a missing plugin directory', () async {
      await makeGuard(mcpEndpoint: _endpoint).prepare(binarySource: source);
      Directory(p.join(rootPath, 'plugin')).deleteSync(recursive: true);
      await expectLater(
        makeGuard(mcpEndpoint: _endpoint).prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });
  });

  group('explicit launch', () {
    test('starts once through an injected fake launcher only', () async {
      final prepared = await makeGuard().prepare(binarySource: source);
      final launcher = _RecordingLauncher();
      final transport = await prepared.start(launcher: launcher);
      expect(transport, same(launcher.transports.single));
      final spec = launcher.specs.single;
      expect(spec.workingDirectory, p.join(rootPath, 'workspace'));
      expect(spec.workingDirectory, isNot(project.path));
      expect(spec.includeParentEnvironment, isFalse);
      expect(spec.environment.containsKey('OPENAI_API_KEY'), isFalse);
      expect(
        () => prepared.start(launcher: launcher),
        throwsA(isA<StateError>()),
      );
      expect(launcher.specs, hasLength(1));
    });
  });
}
