import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/antigravity/abyss_team_mcp.dart';
import 'package:baocode/kernel/claude_code/abyss_team_dispatch.dart';
import 'package:baocode/kernel/claude_code/agent_task_ledger.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'scoped MCP only exposes team tools and cancellation prevents launch',
    () async {
      final dir = await Directory.systemTemp.createTemp('abyss-team-mcp-');
      addTearDown(() => dir.delete(recursive: true));
      final ledger = await AgentTaskLedger.open(
        path: p.join(dir.path, 'ledger'),
      );
      final approval = Completer<ApprovalAnswer>();
      var prompts = 0;
      final bridge = AbyssTeamMcp(
        AbyssTeamDispatch(
          session: 'host-session',
          project: dir.path,
          ledger: ledger,
          models: () => ['model'],
          limit: () => 1,
          changed: () {},
          approve: (_, _, _) {
            prompts++;
            return approval.future;
          },
          execute: (_, _) async => fail('Unapproved team work must not start'),
        ),
      );
      addTearDown(bridge.close);
      ClaudeSdkTools.register(
        ClaudeSdkTool(
          name: 'outside_team',
          description: '',
          inputSchema: const {},
          run: (_, _) async =>
              fail('Scoped calls must not fall back to global tools'),
        ),
      );
      addTearDown(() => ClaudeSdkTools.unregister('outside_team'));
      final tools = await bridge.handle({'id': 1, 'method': 'tools/list'});
      final names = ((tools['result']! as Map)['tools'] as List).map(
        (item) => (item as Map)['name'],
      );
      expect(
        names,
        unorderedEquals(['request_dispatch', 'task_status', 'list_members']),
      );
      final request = {
        'id': 2,
        'method': 'tools/call',
        'params': {
          'name': 'request_dispatch',
          'arguments': {'description': 'Echo', 'prompt': 'Echo PING'},
        },
      };
      expect((await bridge.handle(request)).containsKey('error'), true);
      bridge.beginTurn('first');
      final unlisted = await bridge.handle({
        'id': 3,
        'method': 'tools/call',
        'params': {'name': 'outside_team'},
      });
      expect((unlisted['result']! as Map)['isError'], true);
      final pending = bridge.handle(request);
      expect(prompts, 1);
      final duplicate = await bridge.handle(request);
      expect((duplicate['result']! as Map)['isError'], true);
      expect(prompts, 1);
      await bridge.handle({
        'method': 'notifications/cancelled',
        'params': {'requestId': 2},
      });
      expect((await pending)['result'], containsPair('isError', true));
      approval.complete(const ApprovalAnswer(ApprovalDecision.allowOnce));
      expect(ledger.membersFor('host-session'), isEmpty);
    },
  );

  test('task_status reports the live steps a worker recorded', () async {
    final dir = await Directory.systemTemp.createTemp('abyss-team-mcp-steps-');
    addTearDown(() => dir.delete(recursive: true));
    final ledger = await AgentTaskLedger.open(path: p.join(dir.path, 'ledger'));
    final bridge = AbyssTeamMcp(
      AbyssTeamDispatch(
        session: 'host-session',
        project: dir.path,
        ledger: ledger,
        models: () => ['model'],
        limit: () => 1,
        changed: () {},
        approve: (_, _, _) async => fail('Unused in this test'),
        execute: (_, _) async => fail('Unused in this test'),
      ),
    );
    addTearDown(bridge.close);
    const key = 'abyss-dispatch:steps-digest';
    ledger.recordStart(
      sessionId: 'host-session',
      toolUseId: key,
      memberId: 'member',
      taskId: key,
      description: 'Inspect',
    );
    ledger.recordStep('host-session', key, 'Read lib/foo.dart');
    ledger.recordStep('host-session', key, 'Bash git status');

    bridge.beginTurn('turn');
    final reply = await bridge.handle({
      'id': 1,
      'method': 'tools/call',
      'params': {
        'name': 'task_status',
        'arguments': {'task_id': key},
      },
    });
    final content = ((reply['result']! as Map)['content'] as List).single as Map;
    final payload = jsonDecode(content['text']! as String) as Map;
    expect(payload['task_id'], key);
    expect(payload['status'], 'running');
    expect(payload['steps'], ['Read lib/foo.dart', 'Bash git status']);
  });
}
