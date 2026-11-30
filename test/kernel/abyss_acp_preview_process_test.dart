import 'dart:io';

import 'package:bao_remote/acp.dart' as acp;
import 'package:baocode/kernel/antigravity/abyss_agy_preview_runtime.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final binary = Platform.environment['ABYSS_PREVIEW_TEST_AGY'];
  test('the official standalone runtime starts and stops in a fresh preview profile', () async {
    final temp = await Directory.systemTemp.createTemp(
      'abyss-preview-process-',
    );
    addTearDown(() => temp.delete(recursive: true));
    final runtime = AbyssAgyPreviewRuntime(
      AbyssAgyPreviewProfile(root: p.join(temp.path, 'profile')),
    );
    addTearDown(runtime.stopAll);
    await runtime.profile.prepare(binarySource: File(binary!));
    expect(await runtime.version(), isNotNull);
    await expectLater(runtime.models(), throwsA(isA<acp.AgyUnavailable>()));
    expect(runtime.catalog, isEmpty);
    for (var iteration = 0; iteration < 2; iteration++) {
      final transport = await runtime.start(runtime.workspace);
      final connection = acp.AcpConnection(
        transport,
        onRequest: (_, _) async =>
            throw const acp.AcpError(-32601, 'Not available'),
        onNotification: (_, _) {},
      );
      try {
        final hello = await connection
            .request('initialize', abyssAgyPreviewHello)
            .timeout(const Duration(seconds: 20));
        expect(hello['protocolVersion'], 1);
      } finally {
        connection.close();
        await runtime.stopAll();
      }
    }
  }, skip: !AppEdition.isAbyss || !Platform.isWindows || binary == null);
}
