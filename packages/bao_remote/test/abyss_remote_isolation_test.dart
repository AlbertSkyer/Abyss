import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/client.dart';
import 'package:bao_remote/files.dart'
    show IdeFileAccessDeniedException, IdeFileNotFoundException;
import 'package:bao_remote/local.dart'
    show ClaudeEnvironment, ClaudeUnavailable, CliLocator, terminalEnvironment, TerminalOs;
import 'package:bao_remote/server.dart';
import 'package:bao_remote/src/client/ssh_askpass.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _MemPair {
  _MemPair({
    required this.dataDir,
    required this.server,
    required this.client,
    required this.toServer,
    required this.toClient,
  });

  final Directory dataDir;
  final RemoteServer server;
  final RemoteClient client;
  final StreamController<String> toServer;
  final StreamController<String> toClient;

  static _MemPair create({
    String serverEdition = 'Abyss',
    String clientEdition = 'Abyss',
    String? claudeConfigDir,
    Directory? dataDir,
  }) {
    final dir =
        dataDir ?? Directory.systemTemp.createTempSync('abyss-remote-test-');
    final toServer = StreamController<String>();
    final toClient = StreamController<String>();
    final server = RemoteServer(
      RpcPeer(toServer.stream, toClient.add),
      dataDir: dir.path,
      version: 'test-1',
      edition: serverEdition,
      claudeConfigDir: claudeConfigDir,
    );
    final client = RemoteClient(
      RpcPeer(toClient.stream, toServer.add),
      expectedEdition: clientEdition,
    );
    return _MemPair(
      dataDir: dir,
      server: server,
      client: client,
      toServer: toServer,
      toClient: toClient,
    );
  }

  Future<void> close({bool deleteData = true}) async {
    await server.shutdown();
    await toServer.close();
    await toClient.close();
    if (deleteData && dataDir.existsSync()) {
      dataDir.deleteSync(recursive: true);
    }
  }
}

void _createDirLink(String linkPath, String targetPath) {
  if (Platform.isWindows) {
    final result = Process.runSync('cmd', [
      '/c',
      'mklink',
      '/J',
      linkPath,
      targetPath,
    ]);
    if (result.exitCode != 0) {
      throw ProcessException(
        'mklink',
        ['/J', linkPath, targetPath],
        '${result.stdout}\n${result.stderr}',
        result.exitCode,
      );
    }
  } else {
    Link(linkPath).createSync(targetPath);
  }
}

String _findDartExecutable() {
  final exe = Platform.resolvedExecutable;
  final name = Platform.isWindows ? 'dart.exe' : 'dart';
  if (p.basename(exe).toLowerCase() == name) return exe;
  // Walk up from flutter_tester.exe (under bin/cache/artifacts/...) to bin/cache/dart-sdk/bin/dart.exe
  for (var dir = p.dirname(exe), i = 0; i < 8; dir = p.dirname(dir), i++) {
    final candidate = p.join(dir, 'dart-sdk', 'bin', name);
    if (File(candidate).existsSync()) return candidate;
    final fromRoot = p.join(dir, 'bin', 'cache', 'dart-sdk', 'bin', name);
    if (File(fromRoot).existsSync()) return fromRoot;
  }
  if (Platform.environment['FLUTTER_ROOT'] case final root?) {
    final candidate = p.join(root, 'bin', 'cache', 'dart-sdk', 'bin', name);
    if (File(candidate).existsSync()) return candidate;
  }
  return name;
}

void main() {
  group('RemoteEdition & RemoteHello', () {
    test('compile-time and runtime edition helpers match expected identities', () {
      if (RemoteEdition.isAbyss) {
        expect(RemoteEdition.name, 'Abyss');
        expect(RemoteEdition.serverRoot, '.abyss-server');
        expect(RemoteEdition.serverBinary, 'abyss-server');
        expect(RemoteEdition.serverWindowsBinary, 'abyss-server.exe');
        expect(RemoteEdition.serverDataVariable, 'ABYSS_SERVER_DATA');
        expect(RemoteEdition.claudeDataPathVariable, 'ABYSS_CLAUDE_DATA_PATH');
        expect(RemoteEdition.claudePathVariable, 'ABYSS_CLAUDE_PATH');
        expect(RemoteEdition.sshAliasPrefix, 'abyss');
        expect(RemoteEdition.tempPrefix, 'abyss');
        expect(RemoteEdition.askpassDirVariable, 'ABYSS_ASKPASS_DIR');
        expect(RemoteEdition.cliHookVariable, 'ABYSS_IPC_HOOK_CLI');
        expect(RemoteEdition.cliExecutableVariable, 'ABYSS_CLI');
        expect(RemoteEdition.terminalProgram, 'abyss');
      } else {
        expect(RemoteEdition.name, 'BaoCode');
        expect(RemoteEdition.serverRoot, '.baocode-server');
        expect(RemoteEdition.serverBinary, 'baocode-server');
        expect(RemoteEdition.serverWindowsBinary, 'baocode-server.exe');
        expect(RemoteEdition.serverDataVariable, 'BAOCODE_SERVER_DATA');
        expect(
          RemoteEdition.claudeDataPathVariable,
          'BAOCODE_CLAUDE_DATA_PATH',
        );
        expect(RemoteEdition.claudePathVariable, 'BAOCODE_CLAUDE_PATH');
        expect(RemoteEdition.sshAliasPrefix, 'baocode');
        expect(RemoteEdition.tempPrefix, 'baocode');
        expect(RemoteEdition.askpassDirVariable, 'BAOCODE_ASKPASS_DIR');
        expect(RemoteEdition.cliHookVariable, 'BAOCODE_IPC_HOOK_CLI');
        expect(RemoteEdition.cliExecutableVariable, 'BAOCODE_CLI');
        expect(RemoteEdition.terminalProgram, 'baocode');
      }

      // Runtime Abyss helpers always resolve Abyss identities regardless of
      // compile-time edition.
      expect(RemoteEdition.serverRootFor('Abyss'), '.abyss-server');
      expect(RemoteEdition.serverBinaryFor('Abyss'), 'abyss-server');
      expect(RemoteEdition.serverWindowsBinaryFor('Abyss'), 'abyss-server.exe');
      expect(
        RemoteEdition.claudeDataPathVariableFor('Abyss'),
        'ABYSS_CLAUDE_DATA_PATH',
      );
      expect(RemoteEdition.claudePathVariableFor('Abyss'), 'ABYSS_CLAUDE_PATH');
      expect(RemoteEdition.sshAliasPrefixFor('Abyss'), 'abyss');
      expect(RemoteEdition.tempPrefixFor('Abyss'), 'abyss');
      expect(RemoteEdition.askpassDirVariableFor('Abyss'), 'ABYSS_ASKPASS_DIR');
      expect(RemoteEdition.cliHookVariableFor('Abyss'), 'ABYSS_IPC_HOOK_CLI');
      expect(RemoteEdition.cliExecutableVariableFor('Abyss'), 'ABYSS_CLI');
      expect(RemoteEdition.terminalProgramFor('Abyss'), 'abyss');
    });

    test('RemoteHello serializes edition and claudeConfigDir with defaults', () {
      const hello = RemoteHello(
        protocol: RemoteProtocol.version,
        version: '1.0',
        platform: RemotePlatform('linux', 'x64'),
        pid: 42,
        home: '/home/u',
        dataDir: '/home/u/.abyss-server/data',
        edition: 'Abyss',
        claudeConfigDir: '/home/u/.abyss-server/data/claude',
      );
      final roundTrip = RemoteHello.fromJson(hello.toJson());
      expect(roundTrip.edition, 'Abyss');
      expect(roundTrip.claudeConfigDir, '/home/u/.abyss-server/data/claude');

      final legacy = RemoteHello.fromJson({
        'protocol': RemoteProtocol.version,
        'version': '1.0',
        'platform': {'os': 'linux', 'arch': 'x64'},
        'pid': 1,
        'home': '/home/u',
        'dataDir': '/home/u/.baocode-server/data',
      });
      expect(legacy.edition, 'BaoCode');
      expect(legacy.claudeConfigDir, '');
    });
  });

  group('RemoteClient.initialize fail-closed edition checks', () {
    test('rejects BaoCode server when Abyss client connects', () async {
      final pair = _MemPair.create(
        serverEdition: 'BaoCode',
        clientEdition: 'Abyss',
      );
      addTearDown(pair.close);

      await expectLater(
        pair.client.initialize(),
        throwsA(
          isA<RemoteException>().having((e) => e.type, 'type', 'edition'),
        ),
      );
    });

    test('rejects Abyss server when BaoCode client connects', () async {
      final pair = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'BaoCode',
      );
      addTearDown(pair.close);

      await expectLater(
        pair.client.initialize(),
        throwsA(
          isA<RemoteException>().having((e) => e.type, 'type', 'edition'),
        ),
      );
    });

    test('rejects Abyss server that reports empty claudeConfigDir', () async {
      final toServer = StreamController<String>();
      final toClient = StreamController<String>();
      final serverPeer = RpcPeer(toServer.stream, toClient.add);
      serverPeer.handlers[RemoteProtocol.initialize] = (_, _) => {
        'protocol': RemoteProtocol.version,
        'version': 'test',
        'platform': {'os': 'linux', 'arch': 'x64'},
        'pid': 1,
        'home': '/home/u',
        'dataDir': '/home/u/.abyss-server/data',
        'edition': 'Abyss',
        'claudeConfigDir': '',
      };
      final client = RemoteClient(
        RpcPeer(toClient.stream, toServer.add),
        expectedEdition: 'Abyss',
      );
      addTearDown(() async {
        serverPeer.close();
        await toServer.close();
        await toClient.close();
      });

      await expectLater(
        client.initialize(),
        throwsA(
          isA<RemoteException>().having((e) => e.type, 'type', 'edition'),
        ),
      );
    });

    test('succeeds when both sides are Abyss with isolated claudeConfigDir', () async {
      final pair = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'Abyss',
      );
      addTearDown(pair.close);

      final hello = await pair.client.initialize();
      expect(hello.edition, 'Abyss');
      expect(hello.claudeConfigDir, p.join(pair.dataDir.path, 'claude'));
    });
  });

  group('Abyss server isolation', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('abyss-isolation-');
    });

    tearDown(() {
      ClaudeEnvironment.use(null);
      CliLocator.use(null);
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test('ignores BAOCODE_CLAUDE_DATA_PATH, CLAUDE_CONFIG_DIR and ~/.claude; honors ABYSS_CLAUDE_DATA_PATH', () async {
      final foreignBaoCode = p.join(temp.path, 'foreign-baocode');
      final inheritedClaude = p.join(temp.path, 'inherited-claude');
      final fakeHome = p.join(temp.path, 'home');
      ClaudeEnvironment.use({
        'HOME': fakeHome,
        'USERPROFILE': fakeHome,
        'BAOCODE_CLAUDE_DATA_PATH': foreignBaoCode,
        'CLAUDE_CONFIG_DIR': inheritedClaude,
      });

      final pair = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'Abyss',
      );
      addTearDown(pair.close);
      final hello = await pair.client.initialize();
      expect(hello.claudeConfigDir, p.join(pair.dataDir.path, 'claude'));
      expect(hello.claudeConfigDir, isNot(foreignBaoCode));
      expect(hello.claudeConfigDir, isNot(inheritedClaude));

      // Now set ABYSS_CLAUDE_DATA_PATH -> Abyss honors its own override.
      final abyssOverride = p.join(temp.path, 'abyss-override');
      ClaudeEnvironment.use({
        'HOME': fakeHome,
        'USERPROFILE': fakeHome,
        'BAOCODE_CLAUDE_DATA_PATH': foreignBaoCode,
        'CLAUDE_CONFIG_DIR': inheritedClaude,
        'ABYSS_CLAUDE_DATA_PATH': abyssOverride,
      });
      final pair2 = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'Abyss',
      );
      addTearDown(pair2.close);
      final hello2 = await pair2.client.initialize();
      expect(hello2.claudeConfigDir, abyssOverride);
    });

    test('rejects builtin, agy cores and all agy/* RPCs in Abyss', () async {
      final pair = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'Abyss',
      );
      addTearDown(pair.close);
      await pair.client.initialize();

      await expectLater(
        pair.client.startClaude(
          cwd: temp.path,
          arguments: const [],
          core: 'builtin',
        ),
        throwsA(isA<ClaudeUnavailable>()),
      );
      await expectLater(
        pair.client.startClaude(
          cwd: temp.path,
          arguments: const [],
          core: 'agy',
        ),
        throwsA(isA<ClaudeUnavailable>()),
      );
      await expectLater(
        pair.client.agyVersion(),
        throwsA(isA<ClaudeUnavailable>()),
      );
      await expectLater(
        pair.client.agyModels(),
        throwsA(isA<ClaudeUnavailable>()),
      );
      await expectLater(
        pair.client.agySignOut(),
        throwsA(isA<ClaudeUnavailable>()),
      );
      await expectLater(
        pair.client.agyDeleteSession('s1'),
        throwsA(isA<ClaudeUnavailable>()),
      );
      await expectLater(
        pair.client.agySwarmSnapshot('sw1'),
        throwsA(isA<ClaudeUnavailable>()),
      );
      await expectLater(
        pair.client.agySwarmTranscript('c1'),
        throwsA(isA<ClaudeUnavailable>()),
      );
    });

    test('claude/start CLI launch strips BAOCODE_CLAUDE_DATA_PATH and pins CLAUDE_CONFIG_DIR + ABYSS_CLAUDE_DATA_PATH even when launch args try to override them', () async {
      final fakeCli = Platform.isWindows
          ? File(p.join(temp.path, 'fake-claude.cmd'))
          : File(p.join(temp.path, 'fake-claude.sh'));
      if (Platform.isWindows) {
        fakeCli.writeAsStringSync(
          '@echo off\r\n'
          'echo CLAUDE_CONFIG_DIR=%CLAUDE_CONFIG_DIR%\r\n'
          'echo ABYSS_CLAUDE_DATA_PATH=%ABYSS_CLAUDE_DATA_PATH%\r\n'
          'echo BAOCODE_CLAUDE_DATA_PATH=%BAOCODE_CLAUDE_DATA_PATH%\r\n'
          'echo EXTRA=%EXTRA%\r\n',
        );
      } else {
        fakeCli.writeAsStringSync(
          '#!/bin/sh\n'
          'printf "CLAUDE_CONFIG_DIR=%s\\n" "\${CLAUDE_CONFIG_DIR-}"\n'
          'printf "ABYSS_CLAUDE_DATA_PATH=%s\\n" "\${ABYSS_CLAUDE_DATA_PATH-}"\n'
          'printf "BAOCODE_CLAUDE_DATA_PATH=%s\\n" "\${BAOCODE_CLAUDE_DATA_PATH-}"\n'
          'printf "EXTRA=%s\\n" "\${EXTRA-}"\n',
        );
        Process.runSync('chmod', ['+x', fakeCli.path]);
      }

      CliLocator.use({
        ...Platform.environment,
        'ABYSS_CLAUDE_PATH': fakeCli.path,
        'BAOCODE_CLAUDE_DATA_PATH': p.join(temp.path, 'foreign-baocode'),
        'CLAUDE_CONFIG_DIR': p.join(temp.path, 'foreign-claude'),
      });

      final pair = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'Abyss',
      );
      addTearDown(pair.close);
      final hello = await pair.client.initialize();
      final expectedConfig = hello.claudeConfigDir;

      // Launch args attempt to override CLAUDE_CONFIG_DIR and re-inject
      // BAOCODE_CLAUDE_DATA_PATH. Abyss must strip foreign and pin its own.
      final process = await pair.client.startClaude(
        cwd: temp.path,
        arguments: const [],
        environment: {
          'CLAUDE_CONFIG_DIR': p.join(temp.path, 'hijack-dir'),
          'ABYSS_CLAUDE_DATA_PATH': p.join(temp.path, 'hijack-abyss'),
          'BAOCODE_CLAUDE_DATA_PATH': p.join(temp.path, 'hijack-baocode'),
          'EXTRA': 'kept',
        },
      );
      final output = await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .toList();
      expect(await process.exitCode, 0);

      final values = {
        for (final line in output)
          if (line.contains('='))
            line.substring(0, line.indexOf('=')): line.substring(
              line.indexOf('=') + 1,
            ),
      };
      expect(values['CLAUDE_CONFIG_DIR'], expectedConfig);
      expect(values['ABYSS_CLAUDE_DATA_PATH'], expectedConfig);
      expect(values['BAOCODE_CLAUDE_DATA_PATH'], isEmpty);
      expect(values['EXTRA'], 'kept');
    });

    test('claude/read validates containment inside <configDir>/projects and rejects escapes, non-jsonl, directories, and symlinks/junctions', () async {
      final pair = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'Abyss',
      );
      addTearDown(pair.close);
      final hello = await pair.client.initialize();
      final configDir = hello.claudeConfigDir;
      final projectsDir = Directory(p.join(configDir, 'projects', 'proj-a'))
        ..createSync(recursive: true);

      // Legitimate session file.
      final validFile = File(p.join(projectsDir.path, 'ok.jsonl'))
        ..writeAsStringSync(
          '${jsonEncode({
            'type': 'user',
            'uuid': 'u1',
            'parentUuid': null,
            'cwd': temp.path,
            'message': {'role': 'user', 'content': 'hello'},
          })}\n',
        );
      final readFull = await pair.client.claudeHistory(validFile.path);
      expect(readFull, hasLength(1));
      final readPaged = await pair.client.claudeHistoryPage(
        validFile.path,
        turns: 5,
      );
      expect(readPaged.entries, hasLength(1));

      // Missing file -> IdeFileNotFoundException.
      await expectLater(
        pair.client.claudeHistory(p.join(projectsDir.path, 'missing.jsonl')),
        throwsA(isA<IdeFileNotFoundException>()),
      );
      await expectLater(
        pair.client.claudeHistoryPage(
          p.join(projectsDir.path, 'missing.jsonl'),
          turns: 5,
        ),
        throwsA(isA<IdeFileNotFoundException>()),
      );

      // Path traversal outside projects/ -> IdeFileAccessDeniedException.
      final outsideFile = File(p.join(configDir, 'outside.jsonl'))
        ..writeAsStringSync('{}\n');
      await expectLater(
        pair.client.claudeHistory(outsideFile.path),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );
      await expectLater(
        pair.client.claudeHistoryPage(outsideFile.path, turns: 5),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );
      await expectLater(
        pair.client.claudeHistory(
          p.join(projectsDir.path, '..', '..', 'outside.jsonl'),
        ),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );

      // Non-.jsonl file inside projects/ -> IdeFileAccessDeniedException.
      final nonJsonl = File(p.join(projectsDir.path, 'notes.txt'))
        ..writeAsStringSync('secret');
      await expectLater(
        pair.client.claudeHistory(nonJsonl.path),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );
      await expectLater(
        pair.client.claudeHistoryPage(nonJsonl.path, turns: 5),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );

      // Directory ending in .jsonl -> IdeFileAccessDeniedException.
      final fakeDir = Directory(p.join(projectsDir.path, 'dir.jsonl'))
        ..createSync();
      await expectLater(
        pair.client.claudeHistory(fakeDir.path),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );

      // Symlink/junction directory pointing outside projects/ -> rejected.
      final escapedDir = Directory(p.join(temp.path, 'escaped-outside'))
        ..createSync(recursive: true);
      File(p.join(escapedDir.path, 'secret.jsonl')).writeAsStringSync('{}\n');
      final junctionPath = p.join(configDir, 'projects', 'evil-link');
      _createDirLink(junctionPath, escapedDir.path);
      addTearDown(() {
        if (Link(junctionPath).existsSync()) Link(junctionPath).deleteSync();
      });

      final viaLink = p.join(junctionPath, 'secret.jsonl');
      await expectLater(
        pair.client.claudeHistory(viaLink),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );
      await expectLater(
        pair.client.claudeHistoryPage(viaLink, turns: 5),
        throwsA(isA<IdeFileAccessDeniedException>()),
      );
    });

    test('claude/goal, claude/fork, and claude/delete enforce projectPath binding and symlink containment', () async {
      final pair = _MemPair.create(
        serverEdition: 'Abyss',
        clientEdition: 'Abyss',
      );
      addTearDown(pair.close);
      final hello = await pair.client.initialize();
      final configDir = hello.claudeConfigDir;

      final projA = Directory(p.join(temp.path, 'proj-a'))..createSync();
      final projB = Directory(p.join(temp.path, 'proj-b'))..createSync();
      // Two projects that dash to the same folder name (`a/b` vs `a-b`).
      final dashSlash = Directory(p.join(temp.path, 'same', 'sub'))
        ..createSync(recursive: true);
      final dashHyphen = Directory(p.join(temp.path, 'same-sub'))..createSync();

      File writeSession(String folderName, String id, String cwd) {
        final file = File(p.join(configDir, 'projects', folderName, '$id.jsonl'))
          ..parent.createSync(recursive: true);
        file.writeAsStringSync(
          [
            jsonEncode({
              'type': 'user',
              'uuid': 'u1',
              'parentUuid': null,
              'cwd': cwd,
              'message': {'role': 'user', 'content': 'Work on $id'},
            }),
            jsonEncode({
              'type': 'assistant',
              'uuid': 'a1',
              'parentUuid': 'u1',
              'message': {'role': 'assistant', 'content': 'Done'},
            }),
            jsonEncode({
              'type': 'attachment',
              'attachment': {'type': 'goal_status', 'goal': 'ship $id'},
            }),
          ].join('\n'),
        );
        return file;
      }

      final fileA = writeSession('folder-a', 'sessA', projA.path);
      final fileB = writeSession('folder-b', 'sessB', projB.path);
      final fileDash = writeSession('same-sub', 'sessDash', dashSlash.path);

      // Auxiliary directories for sessA to prove wrong-project delete doesn't
      // touch them.
      final historyA = Directory(p.join(configDir, 'file-history', 'sessA'))
        ..createSync(recursive: true);
      File(p.join(historyA.path, 'snap')).writeAsStringSync('keep');

      // Symlink/junction outside projects containing a fake session for projA.
      final outsideDir = Directory(p.join(temp.path, 'outside-sessions'))
        ..createSync();
      final outsideSession = File(p.join(outsideDir.path, 'escapedSess.jsonl'))
        ..writeAsStringSync(
          jsonEncode({
            'type': 'user',
            'uuid': 'u1',
            'cwd': projA.path,
            'message': {'role': 'user', 'content': 'outside'},
          }),
        );
      final junctionPath = p.join(configDir, 'projects', 'escaped-proj');
      _createDirLink(junctionPath, outsideDir.path);
      addTearDown(() {
        if (Link(junctionPath).existsSync()) Link(junctionPath).deleteSync();
      });

      // Goal: right project succeeds, wrong project returns empty, junction returns empty.
      expect(
        await pair.client.claudeGoal('sessA', projectPath: projA.path),
        hasLength(1),
      );
      expect(
        await pair.client.claudeGoal('sessA', projectPath: projB.path),
        isEmpty,
      );
      expect(
        await pair.client.claudeGoal('escapedSess', projectPath: projA.path),
        isEmpty,
      );

      // Fork: wrong project fails, right project succeeds.
      await expectLater(
        pair.client.claudeFork('sessA', 'forkBad', projectPath: projB.path),
        throwsA(isA<RemoteException>()),
      );
      final forkedPath = await pair.client.claudeFork(
        'sessA',
        'forkGood',
        projectPath: projA.path,
      );
      expect(File(forkedPath).existsSync(), isTrue);

      // Delete with wrong projectPath: sessA and its file-history remain untouched!
      await pair.client.claudeDelete('sessA', projectPath: projB.path);
      expect(fileA.existsSync(), isTrue);
      expect(historyA.existsSync(), isTrue);

      // Delete with dashed-alike wrong projectPath: sessDash untouched!
      await pair.client.claudeDelete('sessDash', projectPath: dashHyphen.path);
      expect(fileDash.existsSync(), isTrue);

      // Delete through symlink/junction: outsideSession remains untouched!
      await pair.client.claudeDelete('escapedSess', projectPath: projA.path);
      expect(outsideSession.existsSync(), isTrue);

      // Delete with matching projectPath: deletes sessA, leaves sessB intact.
      await pair.client.claudeDelete('sessA', projectPath: projA.path);
      expect(fileA.existsSync(), isFalse);
      expect(historyA.existsSync(), isFalse);
      expect(fileB.existsSync(), isTrue);
    });
  });

  group('Runtime parameterization for ServerSession, SshLauncher, SshAskpass, ServerCli, sshServersConfig', () {
    test('parameterized Abyss paths, variables and regexes', () async {
      final session = ServerSession.fromArguments(
        const ['--session', '0123456789abcdef'],
        '/home/alice',
        serverRoot: '.abyss-server',
        serverBinary: 'abyss-server',
      )!;
      expect(session.runDirectory, '/home/alice/.abyss-server/run');
      expect(
        session.socketPaths.last,
        contains('abyss-server-'),
      );

      final launcher = SshLauncher(
        ssh: 'ssh',
        binaries: _DummyBinaries('2.0-abc'),
        edition: 'Abyss',
      );
      expect(launcher.serverRoot, '.abyss-server');
      expect(launcher.serverPath, '.abyss-server/2.0-abc/abyss-server');
      expect(
        launcher.windowsServerPath,
        r'.abyss-server\2.0-abc\abyss-server.exe',
      );
      expect(launcher.windowsRunFolder, r'.abyss-server\run');
      expect(
        launcher.bootstrapCommand('0123456789abcdef', 'deadbeef'),
        contains('.abyss-server/2.0-abc/abyss-server'),
      );
      expect(
        SshLauncher.goneCause('abyss-server: session gone (cause=sigterm)'),
        'sigterm',
      );
      expect(
        SshLauncher.goneCause('baocode-server: session gone (cause=overflow)'),
        'overflow',
      );

      final askpass = SshAskpass(
        dirVariable: 'ABYSS_ASKPASS_DIR',
        tempPrefix: 'abyss-askpass-',
      );
      final run = await askpass.start(
        SshTarget.parse('dev'),
        (_) async => null,
      );
      addTearDown(run.close);
      expect(run.environment.containsKey('ABYSS_ASKPASS_DIR'), isTrue);
      expect(run.environment['ABYSS_ASKPASS_DIR'], contains('abyss-askpass-'));
      expect(run.environment.containsKey('BAOCODE_ASKPASS_DIR'), isFalse);

      expect(
        ServerCli.posixScriptFor('Abyss'),
        allOf(
          contains('ABYSS_CLI'),
          contains('ABYSS_IPC_HOOK_CLI'),
          contains('Abyss'),
          isNot(contains('BAOCODE_')),
        ),
      );
      expect(
        ServerCli.windowsScriptFor('Abyss'),
        allOf(
          contains('ABYSS_CLI'),
          contains('ABYSS_IPC_HOOK_CLI'),
          contains('Abyss'),
          isNot(contains('BAOCODE_')),
        ),
      );

      final cfg = sshServersConfig(
        const {'box': SshServer(hostName: '10.0.0.1')},
        ssh: 'ssh',
        configFile: '/cfg',
        edition: 'Abyss',
      );
      expect(cfg, contains('# Written by Abyss'));
      expect(cfg, contains('Host ${sshServerAlias('box', prefix: 'abyss')}'));

      final termEnv = terminalEnvironment(
        const {},
        os: TerminalOs.linux,
        program: RemoteEdition.terminalProgramFor('Abyss'),
      );
      expect(termEnv['TERM_PROGRAM'], 'abyss');
    });

    test('bin/baocode_server.dart compiled/run with -DAPP_EDITION=Abyss rejects agent and agy subcommands and honors ABYSS_SERVER_DATA', () async {
      final serverScript = p.normalize(
        p.absolute('bin', 'baocode_server.dart'),
      );
      final scriptFile = File(serverScript).existsSync()
          ? serverScript
          : p.normalize(
              p.absolute('packages', 'bao_remote', 'bin', 'baocode_server.dart'),
            );
      final dart = _findDartExecutable();
      for (final subcommand in const ['agent', 'agy']) {
        final result = await Process.run(dart, [
          '-DAPP_EDITION=Abyss',
          scriptFile,
          subcommand,
        ]);
        expect(
          result.exitCode,
          isNonZero,
          reason: 'Abyss must reject $subcommand',
        );
        expect('${result.stderr}', contains('abyss-server:'));
      }

      // Verify ABYSS_SERVER_DATA controls default dataDir and never creates .baocode-server.
      final sandbox = Directory.systemTemp.createTempSync('abyss-bin-test-');
      addTearDown(() {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      });
      final fakeHome = Directory(p.join(sandbox.path, 'home'))..createSync();
      final customData = p.join(sandbox.path, 'custom-abyss-data');
      final proc = await Process.start(
        dart,
        ['-DAPP_EDITION=Abyss', scriptFile],
        environment: {
          ...Platform.environment,
          'HOME': fakeHome.path,
          'USERPROFILE': fakeHome.path,
          'ABYSS_SERVER_DATA': customData,
          'BAOCODE_DATA_DIR': p.join(sandbox.path, 'foreign-baocode-gui'),
          'BAOCODE_CLAUDE_DATA_PATH': p.join(sandbox.path, 'foreign-claude'),
          'CLAUDE_CONFIG_DIR': p.join(sandbox.path, 'inherited-claude'),
        },
      );
      final peer = RpcPeer(
        proc.stdout.transform(utf8.decoder).transform(const LineSplitter()),
        proc.stdin.writeln,
      );
      final client = RemoteClient(peer, expectedEdition: 'Abyss');
      try {
        final hello = await client.initialize();
        expect(hello.edition, 'Abyss');
        expect(hello.dataDir, customData);
        expect(hello.claudeConfigDir, p.join(customData, 'claude'));
        expect(
          Directory(p.join(fakeHome.path, '.baocode-server')).existsSync(),
          isFalse,
        );
      } finally {
        await client.shutdown();
        await proc.exitCode.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            proc.kill();
            return -1;
          },
        );
      }
    });
  });
}

class _DummyBinaries implements RemoteServerBinaries {
  _DummyBinaries(this.version);

  @override
  final String version;

  @override
  Future<List<int>?> read(String platform) async => null;
}
