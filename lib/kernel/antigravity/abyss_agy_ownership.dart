import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart' show writeFileAtomically;

/// Storage separate from the chat transcript and outside the ACP home/cwd.
/// No imported or copied chat record can create an entry in this registry.
final class AbyssAgyOwnership implements AgyPrimarySessionOwnership {
  AbyssAgyOwnership(String path)
    : _file = File(p.canonicalize(p.absolute(path)));

  final File _file;
  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  static final Map<String, Future<void>> _queues = {};

  Future<T> _locked<T>(Future<T> Function() action) async {
    final previous = _queues[_file.path] ?? Future<void>.value();
    final next = previous.then((_) => _withLock(action));
    final tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _queues[_file.path] = tail;
    try {
      return await next;
    } finally {
      if (identical(_queues[_file.path], tail)) _queues.remove(_file.path);
    }
  }

  Future<T> _withLock<T>(Future<T> Function() action) async {
    await _file.parent.create(recursive: true);
    final lock = File('${_file.path}.lock');
    for (final file in [_file, lock]) {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw const FileSystemException('Invalid ACP ownership storage');
      }
    }
    final opened = await lock.open(mode: FileMode.append);
    try {
      await opened.lock(FileLock.exclusive);
      try {
        return await action();
      } finally {
        await opened.unlock();
      }
    } finally {
      await opened.close();
    }
  }

  static bool _valid(AgyPrimarySessionClaim claim) =>
      _uuid.hasMatch(claim.localSessionId) &&
      _uuid.hasMatch(claim.agySessionId) &&
      claim.host.isNotEmpty &&
      claim.project.isNotEmpty &&
      claim.runtime.isNotEmpty &&
      claim.policyVersion.isNotEmpty;

  Future<List<AgyPrimarySessionClaim>> _read() async {
    if (!await _file.exists()) return [];
    if (await _file.length() > 4 * 1024 * 1024) {
      throw const FormatException('ACP ownership registry is too large');
    }
    final json = jsonDecode(await _file.readAsString());
    if (json is! Map || json['version'] != 1 || json['claims'] is! List) {
      throw const FormatException('Invalid ACP ownership registry');
    }
    final rows = <AgyPrimarySessionClaim>[];
    final sessionIds = <String>{};
    final agyIds = <String>{};
    for (final item in json['claims'] as List) {
      if (item is! Map) {
        throw const FormatException('Invalid ACP ownership record');
      }
      final row = AgyPrimarySessionClaim.fromJson(item.cast<String, Object?>());
      if (!_valid(row) ||
          !sessionIds.add(row.localSessionId) ||
          !agyIds.add(row.agySessionId)) {
        throw const FormatException('Conflicting ACP ownership record');
      }
      rows.add(row);
    }
    return rows;
  }

  @override
  Future<bool> claim(AgyPrimarySessionClaim claim) => _locked(() async {
    if (!_valid(claim)) return false;
    final rows = await _read();
    // Only creation registers a claim. A second session/new cannot reuse an
    // existing ID, even when the requested binding is otherwise identical.
    if (rows.any(
      (row) =>
          row.localSessionId == claim.localSessionId ||
          row.agySessionId == claim.agySessionId,
    )) {
      return false;
    }
    await writeFileAtomically(
      _file,
      jsonEncode({
        'version': 1,
        'claims': [...rows.map((row) => row.toJson()), claim.toJson()],
      }),
    );
    final saved = await _read();
    return saved.any(
      (row) => row.sameBinding(claim) && row.branch == claim.branch,
    );
  });

  @override
  Future<bool> owns(AgyPrimarySessionClaim claim) => _locked(() async {
    if (!_valid(claim)) return false;
    return (await _read()).any(
      (row) => row.sameBinding(claim) && row.branch == claim.branch,
    );
  });
}
