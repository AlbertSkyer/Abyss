import 'package:baocode/chat/side_panel/task_steps.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('renders each live tool step as a compact line', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: TaskSteps(
            steps: ['Read lib/foo.dart', 'Bash git status', 'Grep "x"'],
          ),
        ),
      ),
    );
    expect(find.text('· Read lib/foo.dart'), findsOneWidget);
    expect(find.text('· Bash git status'), findsOneWidget);
    expect(find.text('· Grep "x"'), findsOneWidget);
  });

  testWidgets('renders nothing for an empty list', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: TaskSteps(steps: []))),
    );
    expect(find.byType(TaskSteps), findsOneWidget);
    expect(find.textContaining('·'), findsNothing);
  });
}
