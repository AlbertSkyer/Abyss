import 'dart:io';

import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_environment.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/plugins/plugin_claude_transport.dart';
import 'package:baocode/kernel/plugins/plugin_tools_io.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _NoopPluginKernel with KernelEventSource implements AgentKernel {
  @override
  KernelDescriptor get descriptor => KernelDescriptor(
    id: 'test-plugin',
    label: 'Test Plugin',
    icon: Icons.hub_outlined,
    description: 'Test',
    create: (_) => this,
  );

  @override
  KernelHealth get health => KernelHealth.ready;

  @override
  String? get sessionId => null;

  @override
  Future<void> get stopped => Future<void>.value();

  @override
  void prepare() {}

  @override
  void send(KernelTurn turn) {}

  @override
  void answer(String requestId, InteractionAnswer answer) {}

  @override
  void cancel() {}

  @override
  void restart() {}

  @override
  void release({bool force = false}) {}

  @override
  void dispose() {
    closeEvents();
  }
}

void main() {
  group('${AppEdition.name} plugin storage isolation', () {
    late Directory root;
    late Directory projectDir;
    late Directory fakeHome;
    late Directory fakeBaoClaude;
    late Directory fakeAbyssData;
    late DataDirectory previousDataDir;

    setUp(() {
      root = Directory.systemTemp.createTempSync('abyss-plugin-isolation-');
      projectDir = Directory(p.join(root.path, 'proj'))..createSync();
      fakeHome = Directory(p.join(root.path, 'home'))..createSync();
      fakeBaoClaude = Directory(p.join(root.path, 'bao-claude'))..createSync();
      fakeAbyssData = Directory(p.join(root.path, 'abyss-data'))..createSync();
      previousDataDir = DataDirectory.current;
      DataDirectory.current = DataDirectory(fakeAbyssData.path);
      ClaudeEnvironment.use({
        'HOME': fakeHome.path,
        'USERPROFILE': fakeHome.path,
        'CLAUDE_CONFIG_DIR': fakeBaoClaude.path,
        'BAOCODE_CLAUDE_DATA_PATH': fakeBaoClaude.path,
      });
    });

    tearDown(() {
      ClaudeEnvironment.use(null);
      DataDirectory.current = previousDataDir;
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    test(
      'PluginClaudeTransport persists sessions into the edition Claude root',
      () async {
        final transport = await PluginClaudeTransport.start(
          ClaudeLaunch(cwd: projectDir.path, persist: true),
          pluginId: 'test-plugin',
          label: 'Test Plugin',
          createKernel: (_) => _NoopPluginKernel(),
        );
        addTearDown(transport.close);

        // Trigger a persisted note entry so SessionStore flushes its JSONL file.
        transport.write({
          'type': 'control_request',
          'request_id': 'req-rename',
          'request': {'subtype': 'rename_session', 'title': 'Isolation Check'},
        });
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final expectedRoot = AppEdition.isAbyss
            ? p.join(fakeAbyssData.path, 'claude')
            : fakeBaoClaude.path;
        final expectedProjects = Directory(p.join(expectedRoot, 'projects'));
        expect(expectedProjects.existsSync(), isTrue);

        final jsonlFiles = expectedProjects
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.jsonl'))
            .toList();
        expect(jsonlFiles, hasLength(1));

        if (AppEdition.isAbyss) {
          expect(
            Directory(p.join(fakeBaoClaude.path, 'projects')).existsSync(),
            isFalse,
          );
          expect(
            Directory(p.join(fakeHome.path, '.claude')).existsSync(),
            isFalse,
          );
        }
      },
    );

    test(
      'installPluginSkill writes into the edition managed skills dir',
      () async {
        await installPluginSkill();

        final expectedSkill = File(
          p.join(
            DataDirectory.current.bundledSkillsDir,
            '.claude',
            'skills',
            'baocode-plugins',
            'SKILL.md',
          ),
        );
        expect(expectedSkill.existsSync(), isTrue);

        if (AppEdition.isAbyss) {
          expect(
            File(
              p.join(
                fakeBaoClaude.path,
                'skills',
                'baocode-plugins',
                'SKILL.md',
              ),
            ).existsSync(),
            isFalse,
          );
          expect(
            Directory(p.join(fakeHome.path, '.claude')).existsSync(),
            isFalse,
          );
        }
      },
    );
  });
}
