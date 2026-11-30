import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:baocode/kernel/antigravity/abyss_agy_ownership.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  const session = '00000000-0000-4000-8000-000000000001';
  const agy = '00000000-0000-4000-8000-000000000002';
  AgyPrimarySessionClaim claim({
    String local = session,
    String id = agy,
    String? branch,
  }) => AgyPrimarySessionClaim(
    localSessionId: local,
    agySessionId: id,
    host: 'host',
    project: 'project',
    runtime: '1.5.20',
    policyVersion: '1',
    branch: branch,
  );

  test(
    'ownership is separate, durable, and refuses a re-used native id',
    () async {
      final dir = await Directory.systemTemp.createTemp('abyss-owns-');
      addTearDown(() => dir.delete(recursive: true));
      final file = p.join(dir.path, 'claims.json');
      final a = AbyssAgyOwnership(file);
      final b = AbyssAgyOwnership(file);
      expect(await a.owns(claim()), isFalse);
      final replies = await Future.wait([a.claim(claim()), b.claim(claim())]);
      expect(replies, unorderedEquals([true, false]));
      expect(await AbyssAgyOwnership(file).owns(claim()), isTrue);
      expect(await b.owns(claim(branch: 'forged')), isFalse);
      expect(
        await b.claim(claim(local: '00000000-0000-4000-8000-000000000003')),
        isFalse,
      );
      expect(await b.claim(claim(id: '../unrelated')), isFalse);
    },
  );

  test(
    'corrupt registry refuses rather than recreating the authority',
    () async {
      final dir = await Directory.systemTemp.createTemp('abyss-owns-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File(p.join(dir.path, 'claims.json'));
      await file.writeAsString('{');
      final registry = AbyssAgyOwnership(file.path);
      await expectLater(registry.claim(claim()), throwsFormatException);
      expect(await file.readAsString(), '{');
    },
  );
}
