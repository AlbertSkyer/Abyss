import 'dart:convert';
import 'dart:io';

/// One image a conversation's requests leave out: how many bytes it took in
/// the request (base64, as sent), its digest, and its size where it was read.
class OffloadedImage {
  const OffloadedImage({
    required this.length,
    required this.digest,
    this.width,
    this.height,
  });

  /// Its bytes as the request carried them, base64: what tells it from
  /// another picture at the same place.
  final int length;
  final String digest;
  final int? width;
  final int? height;

  /// Its own bytes, round: what it weighs, said to the model.
  int get bytes => length * 3 ~/ 4;

  Map<String, Object?> toJson() => {
    'l': length,
    'h': digest,
    'w': ?width,
    'ht': ?height,
  };

  static OffloadedImage? fromJson(Object? json) {
    if (json is! Map) return null;
    final length = json['l'];
    final digest = json['h'];
    if (length is! int || digest is! String) return null;
    final width = json['w'];
    final height = json['ht'];
    return OffloadedImage(
      length: length,
      digest: digest,
      width: width is int ? width : null,
      height: height is int ? height : null,
    );
  }
}

/// The oldest images a conversation's requests leave out, in the order they
/// came: the whole of what [ImageOffloadStore] keeps for it.
class OffloadedImages {
  const OffloadedImages(this.images);

  final List<OffloadedImage> images;

  int get count => images.length;
}

/// What each conversation's requests have had their oldest images replaced
/// by text for, kept across restarts in [file] (see `image-offload.json`):
/// the count grows as a conversation's pictures outgrow the upstream, and is
/// not let back down when they fit again.
class ImageOffloadStore {
  ImageOffloadStore(this.file);

  /// The file it is kept in, read and written on first use.
  final String Function() file;

  /// The most images remembered for one conversation: far more than any
  /// one is likely to leave out, and what stops a long one from growing
  /// its file without end.
  static const maxRemembered = 2000;

  /// Sessions remembered at most; the emptiest are forgotten first, as
  /// they are the ones whose list is shortest.
  static const maxSessions = 500;

  Map<String, List<OffloadedImage>>? _sessions;

  /// The images [session]'s requests leave out, oldest first; null where it
  /// has left none out yet.
  OffloadedImages? remembered(String session) {
    final images = _load()[_key(session)];
    return images == null || images.isEmpty ? null : OffloadedImages(images);
  }

  /// Keeps [images] as what [session]'s requests leave out from now on.
  void remember(String session, OffloadedImages images) {
    final sessions = _load();
    final kept = images.images.length > maxRemembered
        ? images.images.sublist(0, maxRemembered)
        : images.images;
    sessions[_key(session)] = kept;
    if (sessions.length > maxSessions) {
      final emptiest =
          sessions.entries.where((entry) => entry.key != _key(session)).toList()
            ..sort((a, b) => a.value.length.compareTo(b.value.length));
      for (final entry in emptiest.take(sessions.length - maxSessions)) {
        sessions.remove(entry.key);
      }
    }
    _write();
  }

  static String _key(String session) =>
      session.length <= 200 ? session : session.substring(0, 200);

  Map<String, List<OffloadedImage>> _load() {
    if (_sessions case final loaded?) return loaded;
    final sessions = <String, List<OffloadedImage>>{};
    try {
      final text = File(file()).readAsStringSync();
      if (jsonDecode(text) case {'v': 1, 'sessions': final Map json}) {
        for (final MapEntry(:key, :value) in json.entries) {
          if (value is! Map || value['i'] is! List) continue;
          final images = [
            for (final image in value['i'] as List)
              ?OffloadedImage.fromJson(image),
          ];
          if (images.isNotEmpty) sessions['$key'] = images;
        }
      }
    } on Object {
      // None remembered: as a file not there, or one to write over.
    }
    return _sessions = sessions;
  }

  void _write() {
    final sessions = _sessions;
    if (sessions == null) return;
    try {
      final target = File(file());
      target.parent.createSync(recursive: true);
      final text = jsonEncode({
        'v': 1,
        'sessions': {
          for (final MapEntry(:key, :value) in sessions.entries)
            key: {
              'i': [for (final image in value) image.toJson()],
            },
        },
      });
      final aside = File('${target.path}.$pid.tmp');
      try {
        aside.writeAsStringSync(text, flush: true);
        aside.renameSync(target.path);
      } on FileSystemException {
        // Open elsewhere (Windows): written in place instead.
        target.writeAsStringSync(text, flush: true);
      } finally {
        if (aside.existsSync()) aside.deleteSync();
      }
    } on FileSystemException {
      // Kept in memory alone, while the app runs.
    }
  }
}
