import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/agy_runtime.dart' show AgyRuntime;
import 'package:baocode/kernel/antigravity/abyss_agy_preview_runtime.dart';
import 'package:baocode/kernel/antigravity/abyss_agy_runtime.dart';
import 'package:baocode/platform/child_process_registry.dart';
import 'package:baocode/platform/data_dir.dart' show DataDirectory;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeTransport implements acp.AcpTransport {
  _FakeTransport({this.replyToAuthentication = true, this.everExit = true});

  final bool replyToAuthentication;
  final bool everExit;
  final _messages = StreamController<Map<String, Object?>>.broadcast();
  final _exit = Completer<acp.AcpExit>();
  final writes = <Map<String, Object?>>[];
  final authenticateSeen = Completer<void>();
  bool closeCalled = false;

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<acp.AcpExit> get exited => _exit.future;

  @override
  void write(Map<String, Object?> message) {
    writes.add(message);
    final method = message['method'];
    final id = message['id'];
    if (id == null) return;
    if (method == 'authenticate') {
      if (!authenticateSeen.isCompleted) authenticateSeen.complete();
      if (!replyToAuthentication) return;
    }
    final result = switch (method) {
      'initialize' => const {'protocolVersion': 1},
      'authenticate' || 'logout' => const <String, Object?>{},
      'session/list' => const {'sessions': <Object?>[]},
      _ => null,
    };
    if (result == null) return;
    scheduleMicrotask(() {
      if (!_messages.isClosed) {
        _messages.add({'jsonrpc': '2.0', 'id': id, 'result': result});
      }
    });
  }

  @override
  void close() {
    closeCalled = true;
    if (!everExit || _exit.isCompleted) return;
    _exit.complete(const acp.AcpExit(0));
    unawaited(_messages.close());
  }
}

class _RecordingLauncher implements AbyssAgyPreviewProcessLauncher {
  _RecordingLauncher({_FakeTransport Function()? factory})
    : _factory = factory ?? (() => _FakeTransport());

  final _FakeTransport Function() _factory;
  final specs = <AbyssAgyPreviewLaunchSpec>[];
  final transports = <_FakeTransport>[];

  @override
  Future<acp.AcpTransport> start(AbyssAgyPreviewLaunchSpec spec) async {
    specs.add(spec);
    final transport = _factory();
    transports.add(transport);
    return transport;
  }
}

class _DelayedLauncher implements AbyssAgyPreviewProcessLauncher {
  final entered = Completer<void>();
  final ready = Completer<acp.AcpTransport>();
  final specs = <AbyssAgyPreviewLaunchSpec>[];

  @override
  Future<acp.AcpTransport> start(AbyssAgyPreviewLaunchSpec spec) {
    specs.add(spec);
    entered.complete();
    return ready.future;
  }
}

void main() {
  late Directory temp;
  late Directory project;
  late Directory userHome;
  late Directory systemRoot;
  late File source;
  late acp.AgyBuild build;
  late Map<String, String> parentEnvironment;
  late String rootPath;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('abyss-agy-preview-');
    rootPath = p.join(temp.path, 'preview-root');
    project = Directory(p.join(temp.path, 'project'))
      ..createSync(recursive: true);
    userHome = Directory(p.join(temp.path, 'user-home'))
      ..createSync(recursive: true);
    systemRoot = Directory(p.join(temp.path, 'windows'))
      ..createSync(recursive: true);
    final bytes = utf8.encode('synthetic official agy 1.5.20 windows x64');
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
      'PATH': p.join(userHome.path, 'real-bin', 'secret-tool.exe'),
      'USERPROFILE': userHome.path,
      'APPDATA': p.join(userHome.path, 'AppData', 'Roaming'),
      'LOCALAPPDATA': p.join(userHome.path, 'AppData', 'Local'),
      'OPENAI_API_KEY': 'sk-sentinel-not-a-real-key',
      'GOOGLE_APPLICATION_CREDENTIALS': p.join(
        userHome.path,
        '.config',
        'gcp.json',
      ),
      'HTTPS_PROXY': 'http://sentinel.invalid',
    };
  });

  tearDown(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  AbyssAgyPreviewProfile makeProfile({
    String? root,
    String? projectRoot,
    String? homeDirectory,
    acp.AgyBuild? pinnedBuild,
    bool allowUnofficialBuild = true,
    bool isAbyss = true,
    bool isWindows = true,
    bool hasProject = true,
  }) => AbyssAgyPreviewProfile(
    root: root ?? rootPath,
    projectRoot: hasProject ? (projectRoot ?? project.path) : null,
    parentEnvironment: parentEnvironment,
    userHomeDirectory: homeDirectory ?? userHome.path,
    pinnedBuild: pinnedBuild ?? build,
    allowUnofficialBuild: allowUnofficialBuild,
    isAbyss: isAbyss,
    isWindows: isWindows,
  );

  Matcher throwsGuard(AbyssAgyGuardCode code) => throwsA(
    isA<AbyssAgyGuardException>().having((error) => error.code, 'code', code),
  );

  Matcher throwsUnavailable({bool signIn = false}) => throwsA(
    isA<acp.AgyUnavailable>().having((error) => error.signIn, 'signIn', signIn),
  );

  group('closed preview gate', () {
    test('refuses outside Abyss and outside Windows', () async {
      await expectLater(
        makeProfile(isAbyss: false).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.unsupportedEdition),
      );
      await expectLater(
        makeProfile(isWindows: false).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.unsupportedPlatform),
      );
      expect(Directory(rootPath).existsSync(), isFalse);
    });

    test('production defaults to the official pinned build', () {
      final profile = AbyssAgyPreviewProfile(
        root: rootPath,
        projectRoot: project.path,
        parentEnvironment: parentEnvironment,
        userHomeDirectory: userHome.path,
      );
      expect(profile.pinnedBuild, AbyssAgyOfficialBuild.build);
      expect(
        AbyssAgyPreviewProfile.defaultRoot(p.join(temp.path, 'data')),
        p.join(temp.path, 'data', 'antigravity', 'abyss-preview'),
      );
    });

    test('rejects an unofficial build outside the test escape hatch', () async {
      await expectLater(
        makeProfile(allowUnofficialBuild: false).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.manifestMismatch),
      );
    });

    test('does not fall back to a system binary or an updater', () async {
      File(p.join(userHome.path, 'real-bin', 'antigravity.exe'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(utf8.encode('untrusted system agy'));
      await expectLater(
        makeProfile().prepare(),
        throwsGuard(AbyssAgyGuardCode.binaryMissing),
      );
      expect(Directory(rootPath).existsSync(), isFalse);
    });

    test('does not require a team hook host tool', () async {
      // No PowerShell was created under the synthetic Windows directory.
      final prepared = await makeProfile().prepare(binarySource: source);
      expect(File(prepared.spec.executable).existsSync(), isTrue);
      expect(
        File(
          p.join(
            systemRoot.path,
            'System32',
            'WindowsPowerShell',
            'v1.0',
            'powershell.exe',
          ),
        ).existsSync(),
        isFalse,
      );
    });
  });

  group('isolated preview root', () {
    test('rejects a root inside the real project or a real profile', () async {
      for (final root in [
        p.join(project.path, 'preview'),
        p.join(userHome.path, '.gemini', 'preview'),
        p.join(userHome.path, '.antigravity', 'preview'),
        p.join(userHome.path, '.baocode', 'preview'),
      ]) {
        await expectLater(
          makeProfile(root: root).prepare(binarySource: source),
          throwsGuard(AbyssAgyGuardCode.invalidRoot),
          reason: root,
        );
      }
      await expectLater(
        makeProfile(root: userHome.path).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.invalidRoot),
      );
      await expectLater(
        makeProfile(root: temp.path).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.invalidRoot),
      );
    });

    test('accepts the production root under the user profile', () async {
      // Abyss's own data is <home>/AppData/Roaming/abyss on Windows; its
      // preview root must be allowed there.
      final data = Directory(
        p.join(userHome.path, 'AppData', 'Roaming', 'abyss'),
      )..createSync(recursive: true);
      final root = AbyssAgyPreviewProfile.defaultRoot(data.path);
      expect(root, p.join(data.path, 'antigravity', 'abyss-preview'));
      final profile = makeProfile(root: root, hasProject: false);
      final prepared = await profile.prepare(binarySource: source);
      expect(prepared.spec.workingDirectory, p.join(root, 'workspace'));
      expect(
        await makeProfile(root: root, hasProject: false).prepare(),
        isA<AbyssAgyPreviewPrepared>(),
      );
    });

    test('refuses a root reached through a link or junction', () async {
      final outside = Directory(p.join(temp.path, 'outside'))
        ..createSync(recursive: true);
      final linkPath = p.join(temp.path, 'linked');
      try {
        Link(linkPath).createSync(outside.path);
      } on FileSystemException {
        // Creating a link needs a privilege this host may not grant; the
        // guard's lexical checks still apply, but nothing to test here.
        return;
      }
      await expectLater(
        makeProfile(
          root: p.join(linkPath, 'preview'),
          hasProject: false,
        ).prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.invalidRoot),
      );
    });

    test('rejects a non-empty root without preview.json', () async {
      final foreign = Directory(rootPath)..createSync(recursive: true);
      File(p.join(foreign.path, 'notes.txt')).writeAsStringSync('not ours');
      await expectLater(
        makeProfile().prepare(binarySource: source),
        throwsGuard(AbyssAgyGuardCode.rootNotOwned),
      );
    });

    test('never writes into or changes the real user home', () async {
      final realGemini = Directory(p.join(userHome.path, '.gemini'))
        ..createSync(recursive: true);
      final marker = File(p.join(realGemini.path, 'config.json'))
        ..writeAsStringSync('{"keep":true}');
      final before = realGemini.listSync(followLinks: false).length;

      await makeProfile().prepare(binarySource: source);

      expect(marker.readAsStringSync(), '{"keep":true}');
      expect(realGemini.listSync(followLinks: false).length, before);
    });
  });

  group('first preview preparation', () {
    test(
      'stages a verified binary, isolated home and clean specification',
      () async {
        final prepared = await makeProfile().prepare(binarySource: source);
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
        ]);
        expect(spec.arguments.join('\n'), isNot(contains(project.path)));
        expect(spec.arguments.join('\n'), isNot(contains('plugin')));
        expect(spec.arguments.join('\n'), isNot(contains('mcp')));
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

        final manifest = jsonDecode(
          File(p.join(rootPath, 'preview.json')).readAsStringSync(),
        ) as Map;
        expect(manifest['format'], 1);
        expect(manifest['edition'], 'Abyss');
        expect(manifest['mode'], 'independent-preview');
        expect(manifest['version'], '1.5.20');
        expect(manifest['sha512'], build.sha512);
        expect(manifest.containsKey('hook'), isFalse);
        expect(manifest.containsKey('hooks'), isFalse);
        expect(manifest.containsKey('mcp'), isFalse);
        expect(manifest.containsKey('proposal'), isFalse);

        final rootNames = Directory(rootPath)
            .listSync(followLinks: false)
            .map((entity) => p.basename(entity.path))
            .toSet();
        expect(rootNames, {'preview.json', 'bin', 'home', 'workspace', 'tmp'});
        expect(File(p.join(rootPath, 'hooks.json')).existsSync(), isFalse);
        expect(Directory(p.join(rootPath, 'plugin')).existsSync(), isFalse);
        expect(
          File(p.join(rootPath, 'plugin', 'mcp_config.json')).existsSync(),
          isFalse,
        );
        expect(
          Directory(p.join(rootPath, 'home', '.gemini')).existsSync(),
          isTrue,
        );
        expect(
          Directory(p.join(rootPath, 'bin', '1.5.20'))
              .listSync(followLinks: false)
              .map((entity) => p.basename(entity.path))
              .toSet(),
          {'antigravity.exe'},
        );
      },
    );

    test('is idempotent once the verified binary is installed', () async {
      await makeProfile().prepare(binarySource: source);
      final again = await makeProfile().prepare();
      expect(
        again.spec.executable,
        p.join(rootPath, 'bin', '1.5.20', 'antigravity.exe'),
      );
      await makeProfile().prepare(binarySource: source);
    });

    test('rejects a source that does not match the pinned manifest', () async {
      final modified = File(p.join(temp.path, 'modified.exe'))
        ..writeAsBytesSync(utf8.encode('different bytes'));
      await expectLater(
        makeProfile().prepare(binarySource: modified),
        throwsGuard(AbyssAgyGuardCode.manifestMismatch),
      );
      expect(Directory(rootPath).existsSync(), isFalse);
    });
  });

  group('preview state verification', () {
    test('rejects a modified, deleted or replaced manifest', () async {
      await makeProfile().prepare(binarySource: source);
      File(p.join(rootPath, 'preview.json')).writeAsStringSync('{}');
      await expectLater(
        makeProfile().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );

      File(p.join(rootPath, 'preview.json')).deleteSync();
      await expectLater(
        makeProfile().prepare(),
        throwsGuard(AbyssAgyGuardCode.rootNotOwned),
      );
    });

    test('rejects a modified or deleted binary', () async {
      final prepared = await makeProfile().prepare(binarySource: source);
      File(prepared.spec.executable).writeAsBytesSync(utf8.encode('tampered'));
      await expectLater(
        makeProfile().prepare(),
        throwsGuard(AbyssAgyGuardCode.binaryModified),
      );

      File(prepared.spec.executable).deleteSync();
      await expectLater(
        makeProfile().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateMissing),
      );
    });

    test('rejects any team hook, plugin or extra root entry', () async {
      await makeProfile().prepare(binarySource: source);
      for (final path in [
        p.join(rootPath, 'hooks.json'),
        p.join(rootPath, 'plugin', 'mcp_config.json'),
        p.join(rootPath, 'unexpected.txt'),
      ]) {
        final file = File(path)..parent.createSync(recursive: true);
        file.writeAsStringSync('{}');
        await expectLater(
          makeProfile().prepare(),
          throwsGuard(AbyssAgyGuardCode.stateModified),
          reason: path,
        );
        file.deleteSync();
        if (!p.equals(file.parent.path, rootPath) &&
            file.parent.existsSync() &&
            file.parent.listSync().isEmpty) {
          file.parent.deleteSync();
        }
      }
    });

    test('rejects a missing or replaced isolated home directory', () async {
      await makeProfile().prepare(binarySource: source);
      Directory(p.join(rootPath, 'home', 'AppData', 'Local'))
          .deleteSync(recursive: true);
      await expectLater(
        makeProfile().prepare(),
        throwsGuard(AbyssAgyGuardCode.stateMissing),
      );

      await makeProfile(root: p.join(temp.path, 'second'))
          .prepare(binarySource: source);
      Directory(p.join(temp.path, 'second', 'home', '.gemini'))
          .deleteSync(recursive: true);
      File(p.join(temp.path, 'second', 'home', '.gemini'))
          .writeAsStringSync('not a directory');
      await expectLater(
        makeProfile(root: p.join(temp.path, 'second')).prepare(),
        throwsGuard(AbyssAgyGuardCode.stateModified),
      );
    });

    test('rejects a dirty preview workspace', () async {
      final prepared = await makeProfile().prepare(binarySource: source);
      File(p.join(prepared.spec.workspaceDirectory, 'leftover.txt'))
          .writeAsStringSync('stale');
      await expectLater(
        makeProfile().prepare(),
        throwsGuard(AbyssAgyGuardCode.workspaceNotClean),
      );
    });
  });

  group('explicit preview launch', () {
    test(
      'starts one prepared process through an injected launcher only',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);
        final launcher = _RecordingLauncher();
        final runtime = AbyssAgyPreviewRuntime(profile, launcher: launcher);

        final transport = await runtime.start(profile.workspacePath);

        expect(transport, same(launcher.transports.single));
        final spec = launcher.specs.single;
        expect(spec.workingDirectory, profile.workspacePath);
        expect(spec.workingDirectory, isNot(project.path));
        expect(spec.includeParentEnvironment, isFalse);
        expect(spec.environment.containsKey('OPENAI_API_KEY'), isFalse);
        await runtime.stopAll();
        expect(launcher.transports.single.closeCalled, isTrue);

        final prepared = await profile.prepare();
        final another = _RecordingLauncher();
        final injected = await prepared.start(launcher: another);
        expect(injected, same(another.transports.single));
        expect(
          () => prepared.start(launcher: another),
          throwsA(isA<StateError>()),
        );
      },
    );

    test(
      'uses the real project cwd, rejects missing cwd, and allows concurrent live processes',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);
        final launcher = _RecordingLauncher();
        final runtime = AbyssAgyPreviewRuntime(profile, launcher: launcher);

        await expectLater(
          runtime.start(p.join(project.path, 'does-not-exist')),
          throwsA(isA<acp.AgyUnavailable>()),
        );
        await runtime.start(project.path);
        await runtime.start(project.path);
        expect(launcher.specs, hasLength(2));
        expect(launcher.specs[0].workingDirectory, project.path);
        expect(launcher.specs[1].workingDirectory, project.path);
        await runtime.stopAll();
        expect(launcher.transports[0].closeCalled, isTrue);
        expect(launcher.transports[1].closeCalled, isTrue);
        // stopAll is reusable between leases: the next lease starts again.
        await runtime.start(project.path);
        expect(launcher.specs, hasLength(3));
        await runtime.stopAll();
        expect(launcher.transports.last.closeCalled, isTrue);
      },
    );

    test('does not warm, install or fall back', () async {
      final profile = makeProfile();
      final runtime = AbyssAgyPreviewRuntime(profile);
      expect(await runtime.version(), isNull);
      runtime.warm();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await runtime.deleteSession('0123456789abcdef');

      await profile.prepare(binarySource: source);
      expect(await runtime.version(), '1.5.20');
      expect(await runtime.latestVersion(), '1.5.20');
      expect(Directory(profile.workspacePath).listSync(), isEmpty);
    });

    test(
      'reports a missing install as an app-level notInstalled error',
      () async {
        final profile = makeProfile();
        final runtime = AbyssAgyPreviewRuntime(profile);
        await expectLater(
          runtime.start(profile.workspacePath),
          throwsA(
            isA<acp.AgyUnavailable>().having(
              (error) => error.notInstalled,
              'notInstalled',
              true,
            ),
          ),
        );
        await expectLater(
          runtime.models(),
          throwsA(
            isA<acp.AgyUnavailable>().having(
              (error) => error.notInstalled,
              'notInstalled',
              true,
            ),
          ),
        );
      },
    );

    test('singleton is stable, lazy and points at Abyss data', () {
      final first = AbyssAgyPreviewRuntime.instance;
      expect(AbyssAgyPreviewRuntime.instance, same(first));
      expect(
        first.profile.root,
        AbyssAgyPreviewProfile.defaultRoot(DataDirectory.current.path),
      );
      expect(
        first.profile.workspacePath,
        p.join(
          AbyssAgyPreviewProfile.defaultRoot(DataDirectory.current.path),
          'workspace',
        ),
      );
      expect(first.hasModel('gemini-3.8-pro'), isFalse);
      // Constructing the singleton wrote nothing.
      expect(Directory(first.profile.root).existsSync(), isFalse);
      expect(first, isA<AgyRuntime>());
    });
  });

  group('bounded stop and drain', () {
    test('stopAll waits for a process created during launch', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final launcher = _DelayedLauncher();
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        launcher: launcher,
        stopTimeout: const Duration(milliseconds: 200),
        startSettleTimeout: const Duration(seconds: 2),
      );
      final opening = expectLater(
        runtime.start(profile.workspacePath),
        throwsA(isA<acp.AgyUnavailable>()),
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
      expect(process.closeCalled, isTrue);
    });

    test('stopAll force-kills stubborn process and stays reusable', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final launcher = _RecordingLauncher(
        factory: () => _FakeTransport(everExit: false),
      );
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        launcher: launcher,
        stopTimeout: const Duration(milliseconds: 100),
      );
      await runtime.start(profile.workspacePath);
      await runtime.stopAll();
      expect(launcher.transports.single.closeCalled, isTrue);

      // Runtime is not permanently locked out after a transient stop timeout.
      await runtime.start(profile.workspacePath);
      expect(launcher.transports, hasLength(2));
      await runtime.stopAll();
    });
  });

  group('install and catalog memory', () {
    AbyssAgyPreviewDownloader sourceDownloader({List<double>? progress}) =>
        (build, file, {onProgress}) async {
          await file.parent.create(recursive: true);
          await source.copy(file.path);
          onProgress?.call(1, 1);
          progress?.add(1);
        };

    test(
      'installs the pinned official build through the injected downloader',
      () async {
        final profile = makeProfile();
        final progress = <double>[];
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          downloader: sourceDownloader(progress: progress),
        );
        expect(await runtime.version(), isNull);

        await runtime.install(onProgress: (value) => progress.add(value));

        expect(await runtime.version(), '1.5.20');
        expect(File(profile.executablePath).existsSync(), isTrue);
        expect(
          sha512
              .convert(File(profile.executablePath).readAsBytesSync())
              .toString(),
          build.sha512,
        );
        expect(progress, isNotEmpty);
        expect(runtime.catalog, isEmpty);
      },
    );

    test(
      'does not download again once the verified build is present',
      () async {
        final profile = makeProfile();
        var downloads = 0;
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          downloader: (build, file, {onProgress}) async {
            downloads++;
            await file.parent.create(recursive: true);
            await source.copy(file.path);
          },
        );
        await runtime.install();
        await runtime.install();
        expect(downloads, 1);
      },
    );

    for (final damage in [
      'missing file',
      'missing bin',
      'bad checksum',
      'partial copy',
    ]) {
      test('repairs $damage without losing the existing profile', () async {
        final profile = makeProfile();
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          downloader: sourceDownloader(),
        );
        await runtime.install();
        final exe = File(profile.executablePath);
        final manifest = File(profile.manifestPath).readAsStringSync();
        final saved = File(
          p.join(profile.geminiDirectory, 'saved-session.json'),
        )..writeAsStringSync('original session');
        final receipt = File('${profile.root}.signed-in')
          ..writeAsStringSync('abyss-preview-oauth:1.5.20\n');
        switch (damage) {
          case 'missing file':
            exe.deleteSync();
          case 'missing bin':
            exe.parent.parent.deleteSync(recursive: true);
          case 'bad checksum':
            exe.writeAsStringSync('damaged');
          case 'partial copy':
            exe.deleteSync();
            File('${exe.path}.part').writeAsStringSync('incomplete copy');
        }
        expect(await runtime.version(), isNull);
        await runtime.install();
        await profile.prepare();
        expect(await runtime.version(), build.version);
        expect(File(profile.manifestPath).readAsStringSync(), manifest);
        expect(saved.readAsStringSync(), 'original session');
        expect(receipt.readAsStringSync(), 'abyss-preview-oauth:1.5.20\n');
        expect(File('${exe.path}.part').existsSync(), isFalse);
      });
    }

    test(
      'a repair refuses an altered manifest without writing the binary',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);
        final exe = File(profile.executablePath)..deleteSync();
        final manifest = File(profile.manifestPath)..writeAsStringSync('{}');
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          downloader: sourceDownloader(),
        );
        await expectLater(runtime.install(), throwsUnavailable());
        expect(exe.existsSync(), isFalse);
        expect(manifest.readAsStringSync(), '{}');
      },
    );

    test('repairs the directory left by agy self-update', () async {
      final profile = makeProfile();
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        downloader: sourceDownloader(),
      );
      await runtime.install();
      final binary = File(profile.executablePath);
      final oldName = '${p.basename(binary.path)}.1796117741109940600.old';
      final old = File(p.join(binary.parent.path, oldName));
      binary.renameSync(old.path);
      binary.writeAsStringSync('replacement binary');
      final state = File(p.join(profile.geminiDirectory, 'saved.txt'))
        ..writeAsStringSync('original state');
      expect(await runtime.version(), isNull);
      await runtime.install();
      expect(await runtime.version(), build.version);
      expect(state.readAsStringSync(), 'original state');
      expect(old.existsSync(), isFalse);
      final retired = Directory(profile.root).parent
          .listSync()
          .whereType<Directory>()
          .singleWhere(
            (dir) => p
                .basename(dir.path)
                .startsWith('${p.basename(profile.root)}-updater-backup-'),
          );
      expect(
        File(p.join(retired.path, oldName)).readAsBytesSync(),
        source.readAsBytesSync(),
      );
    });

    test(
      'does not retire an unverified file disguised as an updater backup',
      () async {
        final profile = makeProfile();
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          downloader: sourceDownloader(),
        );
        await runtime.install();
        final exe = File(profile.executablePath);
        final old = File('${exe.path}.123.old')
          ..writeAsStringSync('unknown file');
        await expectLater(runtime.install(), throwsUnavailable());
        expect(old.readAsStringSync(), 'unknown file');
        expect(exe.readAsBytesSync(), source.readAsBytesSync());
      },
    );

    test('a failed download leaves no preview profile', () async {
      final profile = makeProfile();
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        downloader: (build, file, {onProgress}) async {
          await file.parent.create(recursive: true);
          await file.writeAsString('tampered');
          throw const acp.AgyUnavailable('checksum mismatch');
        },
      );
      await expectLater(runtime.install(), throwsUnavailable());
      expect(Directory(profile.root).existsSync(), isFalse);
    });

    test('refuses to install over a foreign non-empty directory', () async {
      final profile = makeProfile();
      Directory(profile.root).createSync(recursive: true);
      File(p.join(profile.root, 'someone-elses.txt'))
          .writeAsStringSync('not ours');
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        downloader: sourceDownloader(),
      );
      await expectLater(runtime.install(), throwsUnavailable());
      expect(
        File(p.join(profile.root, 'someone-elses.txt')).readAsStringSync(),
        'not ours',
      );
    });

    test('hasModel remembers only a verified official catalog', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final launcher = _RecordingLauncher();
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        launcher: launcher,
        runner: (spec, arguments, timeout) async => ProcessResult(
          1,
          0,
          'gemini-3.8-flash-low\tGemini 3.8 Flash (Low)\n'
              'gemini-3.8-pro\tGemini 3.8 Pro\n',
          '',
        ),
      );
      expect(runtime.hasModel('gemini-3.8-flash-low'), isFalse);

      await runtime.models();

      expect(runtime.hasModel('gemini-3.8-flash-low'), isTrue);
      expect(runtime.hasModel('gemini-3.8-pro'), isTrue);
      expect(runtime.hasModel('gemini-unlisted'), isFalse);
      expect(runtime.catalog, {'gemini-3.8-flash-low', 'gemini-3.8-pro'});

      // Signing out can change the account, so the memory is cleared.
      await runtime.signOut();
      expect(runtime.hasModel('gemini-3.8-flash-low'), isFalse);
      expect(runtime.catalog, isEmpty);

      // Signing in can too: a fresh verified listing is required again.
      await runtime.models();
      expect(runtime.hasModel('gemini-3.8-pro'), isTrue);
      await runtime.signIn();
      expect(runtime.catalog, isEmpty);
      expect(runtime.hasModel('gemini-3.8-pro'), isFalse);
    });

    test(
      'a failed catalog leaves the previous verified memory alone',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          runner: (spec, arguments, timeout) async =>
              ProcessResult(1, 0, '', ''),
        );
        await expectLater(runtime.models(), throwsUnavailable());
        expect(runtime.hasModel('gemini-3.8-flash'), isFalse);
      },
    );
  });

  group('official auth and catalog', () {
    test(
      'lists the official catalog in the isolated preview environment',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);
        AbyssAgyPreviewLaunchSpec? seen;
        List<String>? seenArguments;
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          runner: (spec, arguments, timeout) async {
            seen = spec;
            seenArguments = arguments;
            return ProcessResult(
              1,
              0,
              'gemini-3.8-flash-low\tGemini 3.8 Flash (Low)\n'
                  'gemini-3.8-flash-medium\tGemini 3.8 Flash (Medium)\n'
                  'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n'
                  'gemini-3.8-pro\tGemini 3.8 Pro\n',
              '',
            );
          },
        );

        final models = await runtime.models();

        expect(models.map((model) => model.id), [
          'gemini-3.8-flash',
          'gemini-3.8-pro',
        ]);
        expect(models.first.efforts, ['low', 'medium', 'high']);
        expect(seen, isNotNull);
        expect(seen!.executable, profile.executablePath);
        expect(seen!.workingDirectory, profile.workspacePath);
        expect(seenArguments, ['models']);
        expect(seen!.includeParentEnvironment, isFalse);
        expect(seen!.environment.containsKey('OPENAI_API_KEY'), isFalse);
        expect(seen!.environment['USERPROFILE'], p.join(rootPath, 'home'));
        expect(await runtime.version(), '1.5.20');
      },
    );

    test(
      'maps sign-in, timeout and empty catalogs without echoing output',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);

        final signIn = AbyssAgyPreviewRuntime(
          profile,
          runner: (spec, arguments, timeout) async =>
              ProcessResult(1, 0, '', 'Please log in. token=secret-sentinel'),
        );
        await expectLater(
          signIn.models(),
          throwsA(
            isA<acp.AgyUnavailable>()
                .having((error) => error.signIn, 'signIn', true)
                .having(
                  (error) => '$error',
                  'text',
                  isNot(contains('secret-sentinel')),
                ),
          ),
        );

        final empty = AbyssAgyPreviewRuntime(
          profile,
          runner: (spec, arguments, timeout) async =>
              ProcessResult(1, 0, '', ''),
        );
        await expectLater(empty.models(), throwsUnavailable());

        final timedOut = AbyssAgyPreviewRuntime(
          profile,
          runner: (spec, arguments, timeout) async =>
              throw TimeoutException('slow'),
        );
        await expectLater(timedOut.models(), throwsUnavailable());
      },
    );

    test(
      'does not sign in implicitly and sends only official ACP auth',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);
        final launcher = _RecordingLauncher();
        final runtime = AbyssAgyPreviewRuntime(profile, launcher: launcher);
        expect(launcher.specs, isEmpty);

        await runtime.signIn();

        expect(launcher.specs, hasLength(1));
        final transport = launcher.transports.single;
        final methods = [
          for (final message in transport.writes)
            if (message['method'] is String) message['method'],
        ];
        expect(methods, ['initialize', 'authenticate']);
        final initialize = transport.writes.firstWhere(
          (message) => message['method'] == 'initialize',
        );
        final params = initialize['params'] as Map;
        expect(params['clientInfo'], containsPair('name', 'abyss'));
        expect(params['clientInfo'], containsPair('title', 'Abyss'));
        expect(params['clientCapabilities'], containsPair('terminal', false));
        final authenticate = transport.writes.firstWhere(
          (message) => message['method'] == 'authenticate',
        );
        expect(authenticate['params'], {'methodId': 'oauth-personal'});
        expect(transport.closeCalled, isTrue);

        // No catalog or chat process was started as a side effect.
        expect(launcher.specs, hasLength(1));
      },
    );

    test('cancellation ends the isolated sign-in process', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final transport = _FakeTransport(replyToAuthentication: false);
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        launcher: _RecordingLauncher(factory: () => transport),
        stopTimeout: const Duration(milliseconds: 200),
      );
      final cancel = Completer<void>();
      final signing = runtime.signIn(cancel: cancel.future);
      await transport.authenticateSeen.future;
      cancel.complete();
      await expectLater(signing, throwsUnavailable());
      expect(transport.closeCalled, isTrue);
    });

    test('signOut drains the live preview before sending logout', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final launcher = _RecordingLauncher();
      final runtime = AbyssAgyPreviewRuntime(profile, launcher: launcher);
      await runtime.start(profile.workspacePath);
      final chat = launcher.transports[0];

      await runtime.signOut();

      expect(chat.closeCalled, isTrue);
      expect(launcher.specs, hasLength(2));
      final auth = launcher.transports[1];
      final methods = [
        for (final message in auth.writes)
          if (message['method'] is String) message['method'],
      ];
      expect(methods, ['initialize', 'logout']);
      expect(auth.closeCalled, isTrue);
    });

    test(
      'signOut refuses when the live preview cannot be proven exited',
      () async {
        final profile = makeProfile();
        await profile.prepare(binarySource: source);
        final launcher = _RecordingLauncher(
          factory: () => _FakeTransport(everExit: false),
        );
        final runtime = AbyssAgyPreviewRuntime(
          profile,
          launcher: launcher,
          stopTimeout: const Duration(milliseconds: 100),
        );
        await runtime.start(profile.workspacePath);
        await expectLater(runtime.signOut(), throwsUnavailable());
        expect(launcher.specs, hasLength(1));
        expect(launcher.transports.single.closeCalled, isTrue);

        // Runtime recovers cleanly rather than staying permanently locked out.
        await runtime.start(profile.workspacePath);
        expect(launcher.specs, hasLength(2));
        await runtime.stopAll();
      },
    );
  });

  group('runtime alignment', () {
    test('inheritParentPath keeps PATH and the system dirs, home stays isolated',
        () async {
      final inherited = AbyssAgyIsolation.environment(
        parentEnvironment: {
          ...parentEnvironment,
          'Path': r'C:\tools\bin;C:\node',
          'PATH': '',
        },
        home: p.join(rootPath, 'home'),
        appDataDirectory: p.join(rootPath, 'home', 'AppData', 'Roaming'),
        localAppDataDirectory: p.join(rootPath, 'home', 'AppData', 'Local'),
        tempPath: p.join(rootPath, 'tmp'),
        inheritPath: true,
      );
      final path = inherited['PATH']!;
      expect(path, startsWith(r'C:\tools\bin;C:\node'));
      expect(path, contains(p.join(systemRoot.path, 'System32')));
      expect(path, contains('WindowsPowerShell'));
      expect(inherited['USERPROFILE'], p.join(rootPath, 'home'));
      expect(inherited.containsKey('OPENAI_API_KEY'), isFalse);
      expect(inherited.containsKey('HTTPS_PROXY'), isFalse);
    });

    test('merges the network proxy into models launches', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      File('${profile.root}.signed-in')
          .writeAsStringSync('abyss-preview-oauth:1.5.20\n');
      AbyssAgyPreviewLaunchSpec? seen;
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        proxyEnvironment: () async => {'HTTPS_PROXY': 'http://proxy.test:1'},
        runner: (spec, arguments, timeout) async {
          seen = spec;
          return ProcessResult(
            0,
            0,
            'gemini-3.8-pro\tGemini 3.8 Pro\n',
            '',
          );
        },
      );
      await runtime.models();
      expect(seen!.environment['HTTPS_PROXY'], 'http://proxy.test:1');
      expect(seen!.environment['USERPROFILE'], p.join(rootPath, 'home'));
    });

    test('cold start trusts the cached catalog behind a login receipt', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      await acp.AgyAccountCache(temp.path).write(
        const acp.AgyModelsCache(
          models: [acp.AgyModel('gemini-4-neon', 'Gemini 4 Neon')],
          account: 'me@example.test',
        ),
      );
      expect(
        AbyssAgyPreviewRuntime(profile).hasModel('gemini-4-neon'),
        isFalse,
        reason: 'no receipt: the cache alone is not a sign-in',
      );
      File('${profile.root}.signed-in')
          .writeAsStringSync('abyss-preview-oauth:1.5.20\n');
      final runtime = AbyssAgyPreviewRuntime(profile);
      expect(runtime.hasModel('gemini-4-neon'), isTrue);
      expect(runtime.hasModel('other'), isFalse);
    });

    test('warm keeps one spare that start takes; stopAll ends it', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      File('${profile.root}.signed-in')
          .writeAsStringSync('abyss-preview-oauth:1.5.20\n');
      final launcher = _RecordingLauncher(
        factory: () => _FakeTransport(),
      );
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        launcher: launcher,
        proxyEnvironment: () async => {},
      );
      runtime.warm();
      runtime.warm();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(launcher.transports, hasLength(1));
      final taken = await runtime.start(project.path);
      expect(taken, same(launcher.transports.single));
      expect(launcher.transports, hasLength(1));
      await runtime.stopAll();
      expect(launcher.transports.single.closeCalled, isTrue);
      runtime.warm();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(launcher.transports, hasLength(2));
      await runtime.stopAll();
    });

    test('warm does nothing when signed out', () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final launcher = _RecordingLauncher();
      AbyssAgyPreviewRuntime(profile, launcher: launcher).warm();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(launcher.transports, isEmpty);
    });

    test('models returns cache when refresh is false and works while live',
        () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      File('${profile.root}.signed-in')
          .writeAsStringSync('abyss-preview-oauth:1.5.20\n');
      await acp.AgyAccountCache(temp.path).write(
        const acp.AgyModelsCache(
          models: [acp.AgyModel('gemini-4-cached', 'Gemini 4 Cached')],
          account: 'me@example.test',
        ),
      );
      var runnerCalls = 0;
      final launcher = _RecordingLauncher();
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        launcher: launcher,
        proxyEnvironment: () async => {},
        runner: (spec, arguments, timeout) async {
          runnerCalls++;
          return ProcessResult(
            0,
            0,
            'gemini-4-fresh\tGemini 4 Fresh\n',
            '',
          );
        },
      );

      // Live session running does not block models().
      await runtime.start(project.path);
      final cached = await runtime.models();
      expect(cached.map((m) => m.id), ['gemini-4-cached']);
      expect(runnerCalls, 0);

      // refresh: true fetches fresh even while live.
      final fresh = await runtime.models(refresh: true);
      expect(fresh.map((m) => m.id), ['gemini-4-fresh']);
      expect(runnerCalls, 1);
      expect(runtime.hasModel('gemini-4-fresh'), isTrue);

      await runtime.stopAll();
    });

    test('binary SHA-512 cache avoids re-hashing unchanged executable',
        () async {
      AbyssAgyPreviewProfile.clearVerifiedBinaryCache();
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final countAfterInstall = AbyssAgyPreviewProfile.verifiedBinaryHashCount;

      // Repeated prepares on the unchanged executable hit the stat-keyed cache.
      await profile.prepare();
      await profile.prepare();
      expect(
        AbyssAgyPreviewProfile.verifiedBinaryHashCount,
        countAfterInstall,
      );

      // Clearing the in-memory cache forces exactly one hash, then caches again.
      AbyssAgyPreviewProfile.clearVerifiedBinaryCache();
      await profile.prepare();
      expect(AbyssAgyPreviewProfile.verifiedBinaryHashCount, 1);
      await profile.prepare();
      await profile.prepare();
      expect(AbyssAgyPreviewProfile.verifiedBinaryHashCount, 1);

      // Tampering invalidates cache and throws binaryModified.
      File(profile.executablePath).writeAsStringSync('tampered-bytes');
      await expectLater(
        profile.prepare(),
        throwsGuard(AbyssAgyGuardCode.binaryModified),
      );
      expect(AbyssAgyPreviewProfile.verifiedBinaryHashCount, 2);
    });

    test('start reaps orphans via injected ChildProcessRegistry and stopAll flushes',
        () async {
      final profile = makeProfile();
      await profile.prepare(binarySource: source);
      final registryFile = File(p.join(temp.path, 'preview-pids.json'));
      final registry = ChildProcessRegistry(
        file: registryFile,
        recognizes: (cmd) => cmd.contains('antigravity'),
      );
      final launcher = _RecordingLauncher();
      final runtime = AbyssAgyPreviewRuntime(
        profile,
        launcher: launcher,
        registry: registry,
        proxyEnvironment: () async => {},
      );
      await runtime.start(project.path);
      // Reaping was initiated on start.
      await registry.reaped;
      await runtime.stopAll();
      expect(launcher.transports.single.closeCalled, isTrue);
    });
  });
}
