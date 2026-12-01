import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_guarded_acp_transport.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Defensive fixtures only: synthetic bytes, no real `agy`, no login, no
/// model prompt, no network, and no credential. They pin the guarded
/// configuration's closed allow-lists rather than exercise an exploit.
const _identity = AbyssAgyProposalIdentity(
  pluginName: 'abyss-audit-probe',
  serverKey: 'abyss_probe',
);
const _serverName = 'abyss-audit-probe_abyss_probe';
const _secret = '0123456789abcdef0123456789abcdef';
final _endpoint = AbyssAgyMcpEndpoint(
  Uri.parse('http://127.0.0.1:43123/$_secret'),
);

class _NoOwnership implements acp.AgyPrimarySessionOwnership {
  @override
  Future<bool> claim(acp.AgyPrimarySessionClaim claim) async => false;

  @override
  Future<bool> owns(acp.AgyPrimarySessionClaim claim) async => false;
}

class _NeverStartedRuntime implements acp.AgyRuntime {
  final started = <String>[];

  @override
  Future<String?> version() async => AbyssAgyOfficialBuild.version;

  @override
  Future<String> latestVersion() async => AbyssAgyOfficialBuild.version;

  @override
  Future<void> install({void Function(double progress)? onProgress}) async {}

  @override
  Future<acp.AcpTransport> start(String cwd) async {
    started.add(cwd);
    throw StateError('A guarded fixture must not start a runtime');
  }

  @override
  Future<List<acp.AgyModel>> models({bool refresh = false}) async => const [];

  @override
  List<acp.AgyModel>? get cachedModels => null;

  @override
  String? get signedInAccount => null;

  @override
  acp.AgyQuota? get cachedQuota => null;

  @override
  Future<acp.AgyQuota> quota({bool refresh = false}) async =>
      acp.AgyQuota(groups: const [], fetchedAt: DateTime.utc(2024));

  @override
  Future<void> signIn({Future<void>? cancel}) async {}

  @override
  Future<void> signOut() async {}

  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  void warm() {}

  @override
  Future<void> stopAll() async {}
}

void main() {
  late Directory temp;
  late Directory project;
  late Directory home;
  late Directory systemRoot;
  late File powershell;
  late File source;
  late acp.AgyBuild build;
  late Map<String, String> parentEnvironment;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('abyss-agy-audit-');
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
    build = acp.AgyBuild(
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
      'HTTPS_PROXY': 'http://sentinel.invalid',
    };
  });

  tearDown(() async {
    ClaudeEnvironment.use(null);
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  AbyssAgyGuard makeGuard({AbyssAgyMcpEndpoint? mcpEndpoint}) => AbyssAgyGuard(
    root: p.join(temp.path, 'guard-root'),
    projectRoot: project.path,
    proposalIdentity: _identity,
    mcpEndpoint: mcpEndpoint,
    parentEnvironment: parentEnvironment,
    homeDirectory: home.path,
    powershellPath: powershell.path,
    pinnedBuild: build,
    allowUnofficialBuild: true,
    isAbyss: true,
    isWindows: true,
  );

  Matcher throwsGuard(AbyssAgyGuardCode code) => throwsA(
    isA<AbyssAgyGuardException>().having((error) => error.code, 'code', code),
  );

  group('unknown and default customization loading is a closed allow-list', () {
    test(
      'accepts only the observed generated registry and the known swarm toggle',
      () async {
        final guard = makeGuard(mcpEndpoint: _endpoint);
        await guard.prepare(binarySource: source);
        final config = File(p.join(guard.configDirectory, 'config.json'));
        // Both boolean forms of the pinned build's own default plugin are
        // observed; neither adds a tool or server the guard has not tracked.
        for (final swarm in [true, false]) {
          await config.writeAsString(
            jsonEncode({
              'plugins': {
                _identity.pluginName: {'enabled': true},
                'swarm': {'enabled': swarm},
              },
            }),
          );
          expect(
            await guard.prepare(),
            isA<AbyssAgyPrepared>(),
            reason: 'swarm.enabled=$swarm is the observed default entry',
          );
        }
      },
    );

    test(
      'rejects unknown plugins, widened entries and extra registry keys',
      () async {
        final guard = makeGuard(mcpEndpoint: _endpoint);
        await guard.prepare(binarySource: source);
        final config = File(p.join(guard.configDirectory, 'config.json'));
        final widened = <Map<String, Object?>>[
          {
            'plugins': {
              _identity.pluginName: {'enabled': true},
              'unexpected': {'enabled': true},
            },
          },
          {
            'plugins': {
              _identity.pluginName: {'enabled': true},
              'swarm': {'enabled': true, 'extra': 1},
            },
          },
          {
            'plugins': {
              _identity.pluginName: {'enabled': true, 'extra': 1},
            },
          },
          {
            'plugins': {
              _identity.pluginName: {'enabled': false},
            },
          },
          {
            'plugins': {
              _identity.pluginName: {'enabled': true},
            },
            'other': true,
          },
          {
            'plugins': {
              'swarm': {'enabled': true},
            },
          },
        ];
        for (final value in widened) {
          await config.writeAsString(jsonEncode(value));
          await expectLater(
            guard.prepare(),
            throwsGuard(AbyssAgyGuardCode.stateModified),
            reason: '$value',
          );
        }
      },
    );

    test(
      'rejects customization directories and files outside the observed set',
      () async {
        final guard = makeGuard(mcpEndpoint: _endpoint);
        await guard.prepare(binarySource: source);
        for (final name in const [
          'agents',
          'skills',
          'extensions',
          'customizations',
          'hooks.d',
        ]) {
          final dir = Directory(p.join(guard.configDirectory, name))
            ..createSync(recursive: true);
          await expectLater(
            guard.prepare(),
            throwsGuard(AbyssAgyGuardCode.stateModified),
            reason: name,
          );
          dir.deleteSync(recursive: true);
        }
        final file = File(p.join(guard.configDirectory, 'settings.json'))
          ..writeAsStringSync('{}');
        await expectLater(
          guard.prepare(),
          throwsGuard(AbyssAgyGuardCode.stateModified),
        );
        file.deleteSync();
      },
    );

    test('rejects alternate local customization roots before launch', () async {
      final guard = makeGuard(mcpEndpoint: _endpoint);
      await guard.prepare(binarySource: source);
      for (final path in [
        p.join(guard.home, '.agents'),
        p.join(guard.geminiDirectory, 'skills'),
        p.join(guard.geminiDirectory, 'antigravity-cli', 'settings.json'),
        p.join(guard.configDirectory, 'projects', 'foreign'),
      ]) {
        final file = await File(path).create(recursive: true);
        await expectLater(
          guard.prepare(),
          throwsGuard(AbyssAgyGuardCode.stateModified),
        );
        await file.delete();
      }
    });

    test('rejects non-empty global MCP and migration state', () async {
      final guard = makeGuard(mcpEndpoint: _endpoint);
      await guard.prepare(binarySource: source);
      final migrated = File(p.join(guard.configDirectory, '.migrated'));
      await migrated.writeAsString('state');
      await expectLater(
        guard.prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
      await migrated.writeAsString('');
      final globalMcp = File(p.join(guard.configDirectory, 'mcp_config.json'));
      await globalMcp.writeAsString('{"mcpServers":{"unknown":{}}}');
      await expectLater(
        guard.prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });
  });

  group('native actions are not expressible as the allowed MCP call', () {
    Map<String, Object?> toolCall(String name, [Map<String, Object?>? args]) =>
        {
          'toolCall': {'name': name, 'args': ?args},
        };

    test(
      'allows exactly the three proposal tools of the predeclared server',
      () {
        expect(AbyssAgyProposalIdentity.allowedToolNames, {
          'request_dispatch',
          'task_status',
          'list_members',
        });
        for (final tool in AbyssAgyProposalIdentity.allowedToolNames) {
          final result = AbyssAgyHookPolicy.evaluate(
            jsonEncode(
              toolCall(AbyssAgyProposalIdentity.toolName, {
                'ServerName': _serverName,
                'ToolName': tool,
                'Arguments': const <String, Object?>{},
              }),
            ),
            allowedServerName: _serverName,
          );
          expect(result.allowed, isTrue, reason: tool);
        }
      },
    );

    test('denies every native dispatch, message and team tool by name', () {
      for (final name in const [
        'invoke_subagent',
        'start_subagent',
        'resume_subagent',
        'send_message',
        'swarm',
        'post_message',
        'read_board',
        'swarm_wait',
        'define_subagent',
        'manage_subagents',
        'Task',
        'Agent',
        'Bash',
      ]) {
        final result = AbyssAgyHookPolicy.evaluate(
          jsonEncode(toolCall(name, const <String, Object?>{})),
          allowedServerName: _serverName,
        );
        expect(result.allowed, isFalse, reason: name);
      }
    });

    test('denies a native tool smuggled through the canonical MCP shape', () {
      for (final tool in const [
        'invoke_subagent',
        'start_subagent',
        'send_message',
        'swarm',
        'define_subagent',
      ]) {
        final result = AbyssAgyHookPolicy.evaluate(
          jsonEncode(
            toolCall(AbyssAgyProposalIdentity.toolName, {
              'ServerName': _serverName,
              'ToolName': tool,
              'Arguments': const <String, Object?>{},
            }),
          ),
          allowedServerName: _serverName,
        );
        expect(result.allowed, isFalse, reason: tool);
      }
    });

    test(
      'the generated hook keeps case-sensitive, fail-closed comparisons',
      () {
        final script = AbyssAgyHookPolicy.scriptFor(_serverName);
        expect(script, contains('-cne'));
        expect(script, contains('-ccontains'));
        expect(script, isNot(contains('-like')));
        expect(script, isNot(contains('mcp__')));
        expect(script, contains(AbyssAgyHookPolicy.denyReason));
        expect(script, contains('catch'));
        for (final unsafe in [
          '',
          'a\nb',
          'a\rb',
          "a'b",
          List.filled(129, 'a').join(),
        ]) {
          expect(
            () => AbyssAgyHookPolicy.scriptFor(unsafe),
            throwsGuard(AbyssAgyGuardCode.invalidIdentity),
            reason: unsafe.replaceAll('\n', r'\n').replaceAll('\r', r'\r'),
          );
        }
      },
    );
  });

  group('the guarded launch spec cannot silently widen the process', () {
    test(
      'carries only the pinned isolation arguments and environment',
      () async {
        final guard = makeGuard(mcpEndpoint: _endpoint);
        final prepared = await guard.prepare(binarySource: source);
        final spec = prepared.spec;

        expect(spec.arguments, [
          'acp',
          '--stdio',
          '--disable-telemetry',
          '--gemini-dir',
          p.join(temp.path, 'guard-root', 'home', '.gemini'),
          '--process-per-session',
          '--include-default-customizations=false',
        ]);
        // Keep the host hook on the default primary instead of switching agent
        // inheritance modes. Default customizations are explicitly disabled.
        for (final forbidden in const [
          '--agent',
          '--tools',
          '--allowedTools',
          '--allowed-tools',
          '--dangerously-skip-permissions',
          '--permission-mode',
          '--add-dir',
        ]) {
          expect(spec.arguments, isNot(contains(forbidden)), reason: forbidden);
        }
        expect(spec.includeParentEnvironment, isFalse);
        expect(spec.workingDirectory, isNot(project.path));
        expect(p.isWithin(project.path, spec.workingDirectory), isFalse);
        expect(
          Directory(spec.workingDirectory).listSync(followLinks: false),
          isEmpty,
        );
        expect(spec.environment.containsKey('OPENAI_API_KEY'), isFalse);
        expect(spec.environment.containsKey('HTTPS_PROXY'), isFalse);
        expect(
          spec.environment.values.join('\n'),
          isNot(contains(project.path)),
        );
        expect(spec.environment.values.join('\n'), isNot(contains(_secret)));
        expect(
          spec.environment['USERPROFILE'],
          p.join(temp.path, 'guard-root', 'home'),
        );
        expect(spec.toJson().toString(), isNot(contains(_secret)));
      },
    );
  });

  group('the protected session fails closed at the policy boundary', () {
    acp.AgyPrimarySessionPolicy policy({
      bool requireBranch = true,
      bool dynamicMcpServers = false,
      String? workspace,
    }) => acp.AgyPrimarySessionPolicy(
      host: 'abyss-audit',
      project: project.path,
      runtime: '1.5.20',
      policyVersion: 'audit-1',
      workspaceDir: workspace ?? p.join(temp.path, 'workspace'),
      requireBranch: requireBranch,
      dynamicMcpServers: dynamicMcpServers,
    );

    test(
      'missing or non-boolean JSON keeps branch required and MCP static',
      () {
        Map<String, Object?> base([Map<String, Object?>? extra]) => {
          'host': 'abyss-audit',
          'project': project.path,
          'runtime': '1.5.20',
          'policyVersion': 'audit-1',
          'workspaceDir': p.join(temp.path, 'workspace'),
          ...?extra,
        };

        final missing = acp.AgyPrimarySessionPolicy.fromJson(base());
        expect(missing.requireBranch, isTrue);
        expect(missing.dynamicMcpServers, isFalse);

        final strings = acp.AgyPrimarySessionPolicy.fromJson(
          base({'requireBranch': 'true', 'dynamicMcpServers': 'true'}),
        );
        expect(strings.requireBranch, isTrue);
        expect(strings.dynamicMcpServers, isFalse);

        final explicit = acp.AgyPrimarySessionPolicy.fromJson(
          base({'requireBranch': false, 'dynamicMcpServers': true}),
        );
        expect(explicit.requireBranch, isFalse);
        expect(explicit.dynamicMcpServers, isTrue);
      },
    );

    test('a native child id and cross-bound provenance are refused', () {
      for (final id in const [
        '11111111-1111-1111-1111-111111111111:child',
        '11111111-1111-1111-1111-111111111111/child',
        '11111111-1111-1111-1111-111111111111_child',
        'conversation_id: 11111111-1111-1111-1111-111111111111',
      ]) {
        expect(acp.AgyPrimarySessionProvenance.isChildSessionId(id), isTrue);
        final provenance = acp.AgyPrimarySessionProvenance(
          agySessionId: id,
          host: policy().host,
          project: policy().project,
          runtime: policy().runtime,
          policyVersion: policy().policyVersion,
        );
        expect(
          provenance.bindingRejection(policy())?.kind,
          acp.AgyPrimarySessionRejectionKind.child,
          reason: id,
        );
      }

      final other = acp.AgyPrimarySessionProvenance(
        agySessionId: '22222222-2222-2222-2222-222222222222',
        host: 'another-host',
        project: project.path,
        runtime: '1.5.20',
        policyVersion: 'audit-1',
      );
      expect(
        other.bindingRejection(policy())?.kind,
        acp.AgyPrimarySessionRejectionKind.crossBound,
      );
    });

    test(
      'a protected session refuses a native slash command before start',
      () async {
        final sessionHome = Directory(p.join(temp.path, 'session-home'))
          ..createSync(recursive: true);
        ClaudeEnvironment.use({
          'HOME': sessionHome.path,
          'CLAUDE_CONFIG_DIR': p.join(sessionHome.path, '.claude'),
        });
        final workspace = Directory(p.join(temp.path, 'workspace'))
          ..createSync(recursive: true);
        final runtime = _NeverStartedRuntime();
        final core = await acp.AgyTransportCore.start(
          acp.AgyLaunchOptions(
            cwd: project.path,
            primarySessionPolicy: policy(workspace: workspace.path),
          ),
          runtime: runtime,
          ownership: _NoOwnership(),
        );
        addTearDown(core.close);

        final result = core.messages.firstWhere((message) {
          return message['type'] == 'result';
        });
        core.write({
          'type': 'user',
          'uuid': 'audit-native-command',
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '/swarm synthetic-audit'},
            ],
          },
        });
        final answer = await result;
        expect(answer['is_error'], isTrue);
        expect('${answer['result']}', contains('native command'));
        expect(runtime.started, isEmpty);
      },
    );
  });

  group(
    'the guarded entry refuses every policy that widens safety',
    () {
      test('weak launch and policy values are rejected synchronously', () {
        final guard = makeGuard();
        final runtime = AbyssPreparedAgyRuntime(guard);
        final ownership = _NoOwnership();
        acp.AgyPrimarySessionPolicy policy({
          bool requireBranch = true,
          bool dynamicMcpServers = false,
          String? workspace,
        }) => acp.AgyPrimarySessionPolicy(
          host: 'abyss-audit',
          project: project.path,
          runtime: '1.5.20',
          policyVersion: 'audit-1',
          workspaceDir: workspace ?? guard.workspacePath,
          requireBranch: requireBranch,
          dynamicMcpServers: dynamicMcpServers,
        );
        ClaudeLaunch launch({
          String? cwd,
          bool agy = true,
          bool persist = true,
          bool userServers = false,
          bool approvesAll = false,
          List<String> sdkServers = const [],
          List<String> directories = const [],
        }) => ClaudeLaunch(
          cwd: cwd ?? project.path,
          agy: agy,
          persist: persist,
          userServers: userServers,
          approvesAll: approvesAll,
          sdkServers: sdkServers,
          directories: directories,
        );

        for (final bad in [
          launch(persist: false),
          launch(userServers: true),
          launch(approvesAll: true),
          launch(sdkServers: const ['abyss-team']),
          launch(directories: const ['outside']),
          launch(agy: false),
          launch(cwd: p.join(temp.path, 'other-project')),
        ]) {
          expect(
            () => startAbyssGuardedAcp(
              bad,
              runtime: runtime,
              policy: policy(),
              ownership: ownership,
            ),
            throwsA(isA<acp.AgyUnavailable>()),
            reason:
                '${bad.persist} ${bad.userServers} ${bad.approvesAll} '
                '${bad.sdkServers} ${bad.directories} ${bad.agy} ${bad.cwd}',
          );
        }
        for (final weak in [
          policy(requireBranch: false),
          policy(dynamicMcpServers: true),
          policy(workspace: p.join(temp.path, 'other-workspace')),
        ]) {
          expect(
            () => startAbyssGuardedAcp(
              launch(),
              runtime: runtime,
              policy: weak,
              ownership: ownership,
            ),
            throwsA(isA<acp.AgyUnavailable>()),
            reason:
                '${weak.requireBranch} ${weak.dynamicMcpServers} '
                '${weak.workspaceDir}',
          );
        }
      });
    },
    skip: !AppEdition.isAbyss
        ? 'The guarded entry is Abyss-only; run with -DAPP_EDITION=Abyss'
        : false,
  );
}
