import 'dart:async';
import 'dart:io';

import 'package:bao_remote/client.dart';
import 'package:bao_remote/server.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/remote/local_tools.dart';
import 'package:baocode/remote/remote_customization_disk.dart';
import 'package:baocode/remote/remote_host_settings.dart';
import 'package:baocode/remote/ssh_host.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('RemoteCustomizationDisk edition isolation', () {
    test('uses client.hello.claudeConfigDir first without spawning remote printenv', () async {
      final dataDir = Directory.systemTemp.createTempSync('abyss-disk-data-');
      addTearDown(() {
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      });

      final toServer = StreamController<String>();
      final toClient = StreamController<String>();
      final sent = <String>[];
      final server = RemoteServer(
        RpcPeer(toServer.stream, toClient.add),
        dataDir: dataDir.path,
        version: 'test',
        edition: AppEdition.name,
        claudeConfigDir: p.join(dataDir.path, 'isolated-claude'),
      );
      final client = RemoteClient(
        RpcPeer(toClient.stream, (line) {
          sent.add(line);
          toServer.add(line);
        }),
        expectedEdition: AppEdition.name,
      );
      await client.initialize();
      addTearDown(() async {
        await server.shutdown();
        await toServer.close();
        await toClient.close();
      });

      final host = SshHost(
        'dev',
        connect: (target, {onProgress}) async =>
            SshConnection.over(target, client),
      );
      addTearDown(host.dispose);

      final before = sent.length;
      final disk = RemoteCustomizationDisk(host);
      expect(await disk.configDir(), p.join(dataDir.path, 'isolated-claude'));
      // Resolved directly from RemoteHello — no extra process/run RPC!
      expect(sent.length, before);
    });

    test('in Abyss fails closed if hello.claudeConfigDir is empty (never falls back to printenv or ~/.claude)', () async {
      final toServer = StreamController<String>();
      final toClient = StreamController<String>();
      final serverPeer = RpcPeer(toServer.stream, toClient.add);
      var processRunCalled = false;
      serverPeer.handlers[RemoteProtocol.processRun] = (_, _) {
        processRunCalled = true;
        return {'exitCode': 0, 'stdout': '/leaked/.claude\n', 'stderr': ''};
      };
      final client = RemoteClient(
        RpcPeer(toClient.stream, toServer.add),
        expectedEdition: AppEdition.name,
      )
        ..hello = RemoteHello(
          protocol: RemoteProtocol.version,
          version: 'test',
          platform: const RemotePlatform('linux', 'x64'),
          pid: 1,
          home: '/home/u',
          dataDir: '/home/u/.abyss-server/data',
          edition: AppEdition.name,
          claudeConfigDir: '',
        );
      addTearDown(() async {
        serverPeer.close();
        await toServer.close();
        await toClient.close();
      });

      final host = SshHost(
        'dev',
        connect: (target, {onProgress}) async =>
            SshConnection.over(target, client),
      );
      addTearDown(host.dispose);

      final disk = RemoteCustomizationDisk(host);
      if (AppEdition.isAbyss) {
        await expectLater(
          disk.configDir(),
          throwsA(
            isA<RemoteException>().having((e) => e.type, 'type', 'edition'),
          ),
        );
        expect(processRunCalled, isFalse);
      } else {
        expect(await disk.configDir(), '/leaked/.claude');
        expect(processRunCalled, isTrue);
      }
    });
  });

  group('LocalTools edition text', () {
    test('disabled local access instructions name the active edition', () {
      final previous = RemoteHostSettings.instance;
      final settings = RemoteHostSettings.instance = RemoteHostSettings();
      addTearDown(() => RemoteHostSettings.instance = previous);
      settings.setLocalAccess('dev', false);

      final text = LocalTools.instructions('ssh://dev/repo');
      expect(text, isNotNull);
      expect(text, contains("${AppEdition.name}'s Settings → SSH Servers."));
    });
  });
}
