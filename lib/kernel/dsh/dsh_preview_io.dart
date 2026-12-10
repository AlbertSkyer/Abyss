import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../agent_kernel.dart';
import 'dsh_kernel.dart';
import 'dsh_locator.dart';
import 'dsh_process_transport.dart';
import 'dsh_session_store.dart';

/// The dsh kernel, offered only when a caller sets both
/// `BAOCODE_DSH_PATH` (the dsh CLI or its `lib/bin.js`) and
/// `BAOCODE_DSH_HOME` (its profile/session home).
final KernelDescriptor? dshPreview = _descriptor();

KernelDescriptor? _descriptor() {
  final home = (Platform.environment['BAOCODE_DSH_HOME'] ?? '').trim();
  final path = (Platform.environment['BAOCODE_DSH_PATH'] ?? '').trim();
  if (home.isEmpty || path.isEmpty) return null;
  final store = openDshSessionStore(p.join(home, 'sessions'));
  late final KernelDescriptor descriptor;
  descriptor = KernelDescriptor(
    id: 'dsh',
    label: 'DeepSeek Harness',
    icon: Icons.psychology_alt_rounded,
    description: 'DeepSeek’s coding agent (preview)',
    create: (context) => DshKernel(descriptor, context, () async {
      final cli = await DshLocator.locate(namedPath: path);
      final cwd = context.cwd;
      if (cwd == null || cwd.isEmpty) {
        throw StateError('DeepSeek Harness needs a project directory');
      }
      return startDshProcess(cli.launch(cwd: cwd, dshHome: home));
    }, store: store),
    catalog: DshSessionCatalog(store),
  );
  return descriptor;
}
