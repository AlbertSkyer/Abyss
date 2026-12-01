import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';

/// A compact, read-only list of a team worker's recent tool steps, newest
/// last. Used while a task runs to show what it is doing right now.
class TaskSteps extends StatelessWidget {
  const TaskSteps({super.key, required this.steps});

  final List<String> steps;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final step in steps)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1.5),
            child: Text(
              '· $step',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppColors.textMuted, fontSize: 11),
            ),
          ),
      ],
    );
  }
}
