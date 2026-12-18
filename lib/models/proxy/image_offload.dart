import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// How many images a request may carry, and in what steps the oldest are
/// dropped when it carries more (see [offloadCountFor]).
class ImageOffloadBudget {
  const ImageOffloadBudget({
    required this.maxBytes,
    required this.byteQuantum,
    required this.maxImages,
    required this.countQuantum,
  });

  /// The images' bytes, as the request carries them (base64), one request
  /// may hold.
  final int maxBytes;

  /// The bytes removed as one step: a request over its budget loses at
  /// least this many.
  final int byteQuantum;

  /// The images one request may hold.
  final int maxImages;

  /// The images removed as one step.
  final int countQuantum;
}

/// DeepSeek's, for a request carrying its images inline, as the harness sets
/// them (`maxInlineRequestImageBytes` and the offload quanta of
/// `@deepseek-ai/dsh-llm-deepseek`).
const ImageOffloadBudget deepSeekImages = ImageOffloadBudget(
  maxBytes: 20 * 1024 * 1024,
  byteQuantum: 10 * 1024 * 1024,
  maxImages: 600,
  countQuantum: 20,
);

/// One image in a request: where it is in it, and what it is.
class ImageOccurrence {
  const ImageOccurrence({
    required this.message,
    required this.path,
    required this.mediaType,
    required this.data,
  });

  /// Its index in the request's `messages`.
  final int message;

  /// Its way down that message's content: the block's index, and, for an
  /// image a tool returned, its index inside the tool result's own content
  /// (`[3, 0]`). Images of tools are the ones a session grows by.
  final List<int> path;

  /// `image/png`, `image/jpeg`, `image/gif` or `image/webp`.
  final String mediaType;

  /// Its bytes, base64, as the request carries them.
  final String data;

  /// What it adds to the request as it is sent.
  int get byteLength => data.length;

  /// The image itself.
  Uint8List get bytes => base64Decode(data);
}

/// The images [body], a Messages request, carries inline, oldest first: a
/// URL's own bytes are not in the request, so it is not one of them. A tool
/// result's images are as much carried as a message's.
List<ImageOccurrence> imageOccurrences(Map<String, Object?> body) {
  final messages = body['messages'];
  if (messages is! List) return const [];
  final found = <ImageOccurrence>[];
  for (final (index, message) in messages.indexed) {
    if (message is! Map) continue;
    final content = message['content'];
    if (content is! List) continue;

    void walk(List<Object?> blocks, List<int> path) {
      for (final (at, part) in blocks.indexed) {
        if (part is! Map) continue;
        final here = [...path, at];
        if (part['type'] == 'image') {
          final source = part['source'];
          if (source is! Map || source['type'] != 'base64') continue;
          final data = source['data'];
          if (data is! String || data.isEmpty) continue;
          found.add(
            ImageOccurrence(
              message: index,
              path: here,
              mediaType: '${source['media_type'] ?? 'image/png'}',
              data: data,
            ),
          );
        } else if (part['type'] == 'tool_result' && part['content'] is List) {
          walk((part['content'] as List).cast<Object?>(), here);
        }
      }
    }

    walk(content.cast<Object?>(), const []);
  }
  return found;
}

/// How many of [lengths], the images' bytes oldest first, a request must go
/// without to fit [budget]: the excess of count and bytes, each rounded up to
/// its quantum, taken from the oldest until both are met.
int offloadCountFor(List<int> lengths, ImageOffloadBudget budget) {
  final total = lengths.fold(0, (sum, bytes) => sum + bytes);
  final excessCount = max(0, lengths.length - budget.maxImages);
  final excessBytes = max(0, total - budget.maxBytes);
  if (excessCount == 0 && excessBytes == 0) return 0;
  final removeCount = excessCount == 0
      ? 0
      : (excessCount / budget.countQuantum).ceil() * budget.countQuantum;
  final removeBytes = excessBytes == 0
      ? 0
      : (excessBytes / budget.byteQuantum).ceil() * budget.byteQuantum;
  var count = 0;
  var removed = 0;
  for (final bytes in lengths) {
    if (count >= removeCount && removed >= removeBytes) break;
    removed += bytes;
    count++;
  }
  return count;
}

/// The SHA-256 of [bytes], hex: what names a picture kept as a file, and
/// what a request stands in with when it leaves one out.
String imageDigest(Uint8List bytes) => sha256.convert(bytes).toString();

/// [body] with the first [count] of [occurrences] replaced by the text
/// [placeholder] gives for each, and nothing else changed: inside a tool
/// result's content too, where a tool's images sit.
Map<String, Object?> withOffloadedImages(
  Map<String, Object?> body,
  List<ImageOccurrence> occurrences,
  int count,
  String Function(int index, ImageOccurrence occurrence) placeholder,
) {
  if (count <= 0) return body;
  final messages = body['messages'];
  if (messages is! List) return body;
  final byMessage = <int, List<(List<int>, Object?)>>{};
  for (var index = 0; index < count && index < occurrences.length; index++) {
    final occurrence = occurrences[index];
    (byMessage[occurrence.message] ??= []).add((
      occurrence.path,
      {'type': 'text', 'text': placeholder(index, occurrence)},
    ));
  }
  return _replaceIn(body, byMessage);
}

/// [body] with the images [revised] names — each occurrence and the picture
/// to send it as — carrying the new picture where the old one was.
Map<String, Object?> withImagesReplaced(
  Map<String, Object?> body,
  List<(ImageOccurrence, Uint8List, String)> revised,
) {
  if (revised.isEmpty) return body;
  final byMessage = <int, List<(List<int>, Object?)>>{};
  for (final (occurrence, bytes, mediaType) in revised) {
    (byMessage[occurrence.message] ??= []).add((
      occurrence.path,
      {
        'type': 'image',
        'source': {
          'type': 'base64',
          'media_type': mediaType,
          'data': base64Encode(bytes),
        },
      },
    ));
  }
  return _replaceIn(body, byMessage);
}

Map<String, Object?> _replaceIn(
  Map<String, Object?> body,
  Map<int, List<(List<int>, Object?)>> replaced,
) {
  final messages = body['messages'];
  if (messages is! List) return body;
  final next = [...messages];
  for (final MapEntry(key: index, value: blocks) in replaced.entries) {
    final message = messages[index];
    if (message is! Map) continue;
    final content = message['content'];
    if (content is! List) continue;
    next[index] = {
      ...message.cast<String, Object?>(),
      'content': _replaceAlong(content.cast<Object?>(), blocks),
    };
  }
  return {...body, 'messages': next};
}

/// [blocks] with the images [replaced] names, their paths from here down,
/// each swapped for its block.
List<Object?> _replaceAlong(
  List<Object?> blocks,
  List<(List<int>, Object?)> replaced,
) {
  final next = [...blocks];
  final here = <int, Object?>{};
  final deeper = <int, List<(List<int>, Object?)>>{};
  for (final (path, block) in replaced) {
    if (path.isEmpty) continue;
    if (path.length == 1) {
      here[path.first] = block;
    } else {
      deeper.putIfAbsent(path.first, () => []).add((path.sublist(1), block));
    }
  }
  for (final MapEntry(key: at, value: block) in here.entries) {
    if (at < 0 || at >= next.length) continue;
    next[at] = block;
  }
  for (final MapEntry(key: at, value: children) in deeper.entries) {
    if (at < 0 || at >= next.length) continue;
    final block = next[at];
    if (block is! Map) continue;
    final content = block['content'];
    if (content is! List) continue;
    next[at] = {
      ...block.cast<String, Object?>(),
      'content': _replaceAlong(content.cast<Object?>(), children),
    };
  }
  return next;
}

/// What a request says in place of an image it left out: which one it was,
/// and where the model finds it again when [path] is given, or that it is
/// gone.
String offloadedImageText({
  required String digest,
  required String mediaType,
  required int bytes,
  String? path,
  int? width,
  int? height,
}) {
  final identity =
      'sha256:${digest.substring(0, min(8, digest.length))} '
      '($mediaType, ${imageSizeText(bytes)})';
  if (path == null) {
    return "[Image omitted to fit DeepSeek's request image limit; $identity. "
        'No local copy is available; ask the user to attach it again if '
        'needed.]';
  }
  final size = width == null || height == null ? '' : ' (${width}x$height px)';
  return "[Image omitted to fit DeepSeek's request image limit; $identity. "
      'Read-only copy: "$path"$size. Read it again with your file tools if '
      'you need to see it.]';
}

/// [bytes] as a person reads them (`1.2 MB`).
String imageSizeText(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).round()} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// The width and height [bytes], a picture, says it has: read from its
/// header (PNG, JPEG, GIF, WebP), no decoding; null where it does not say.
({int width, int height})? imageSize(Uint8List bytes) {
  if (bytes.length < 16) return null;
  if (_startsWith(bytes, const [0x89, 0x50, 0x4e, 0x47])) {
    return _pngSize(bytes);
  }
  if (_startsWith(bytes, const [0xff, 0xd8])) return _jpegSize(bytes);
  if (_startsWith(bytes, const [0x47, 0x49, 0x46, 0x38])) {
    return _gifSize(bytes);
  }
  if (_startsWith(bytes, const [0x52, 0x49, 0x46, 0x46]) &&
      _text(bytes, 8, 4) == 'WEBP') {
    return _webpSize(bytes);
  }
  return null;
}

bool _startsWith(Uint8List bytes, List<int> prefix) {
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix[i]) return false;
  }
  return true;
}

String _text(Uint8List bytes, int start, int length) =>
    String.fromCharCodes(bytes, start, start + length);

int _be16(Uint8List bytes, int at) => (bytes[at] << 8) | bytes[at + 1];

int _le16(Uint8List bytes, int at) => bytes[at] | (bytes[at + 1] << 8);

int _be32(Uint8List bytes, int at) =>
    (bytes[at] << 24) |
    (bytes[at + 1] << 16) |
    (bytes[at + 2] << 8) |
    bytes[at + 3];

int _le24(Uint8List bytes, int at) =>
    bytes[at] | (bytes[at + 1] << 8) | (bytes[at + 2] << 16);

({int width, int height})? _pngSize(Uint8List bytes) {
  if (bytes.length < 24 || _text(bytes, 12, 4) != 'IHDR') return null;
  return (width: _be32(bytes, 16), height: _be32(bytes, 20));
}

({int width, int height})? _gifSize(Uint8List bytes) =>
    (width: _le16(bytes, 6), height: _le16(bytes, 8));

({int width, int height})? _jpegSize(Uint8List bytes) {
  var at = 2;
  while (at + 8 < bytes.length) {
    if (bytes[at] != 0xff) {
      at++;
      continue;
    }
    final marker = bytes[at + 1];
    // Standalone markers: no length follows.
    if (marker == 0xd8 ||
        marker == 0xd9 ||
        (marker >= 0xd0 && marker <= 0xd7) ||
        marker == 0x01) {
      at += 2;
      continue;
    }
    final length = _be16(bytes, at + 2);
    if (length < 2) return null;
    // A frame's header, which says how big the frame is.
    final frame =
        marker >= 0xc0 &&
        marker <= 0xcf &&
        marker != 0xc4 &&
        marker != 0xc8 &&
        marker != 0xcc;
    if (frame) {
      return (width: _be16(bytes, at + 7), height: _be16(bytes, at + 5));
    }
    at += 2 + length;
  }
  return null;
}

({int width, int height})? _webpSize(Uint8List bytes) {
  if (bytes.length < 30) return null;
  final chunk = _text(bytes, 12, 4);
  if (chunk == 'VP8X') {
    return (width: _le24(bytes, 24) + 1, height: _le24(bytes, 27) + 1);
  }
  if (chunk == 'VP8 ') {
    if (bytes[23] != 0x9d || bytes[24] != 0x01 || bytes[25] != 0x2a) {
      return null;
    }
    return (
      width: _le16(bytes, 26) & 0x3fff,
      height: _le16(bytes, 28) & 0x3fff,
    );
  }
  if (chunk == 'VP8L') {
    if (bytes[20] != 0x2f) return null;
    final bits =
        bytes[21] | (bytes[22] << 8) | (bytes[23] << 16) | (bytes[24] << 24);
    return (width: (bits & 0x3fff) + 1, height: ((bits >> 14) & 0x3fff) + 1);
  }
  return null;
}
