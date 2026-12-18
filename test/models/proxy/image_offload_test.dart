import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/proxy/image_offload.dart';
import 'package:baocode/models/proxy/image_offload_store.dart';
import 'package:baocode/models/proxy/image_revision.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'model_proxy_test.dart' show FakeUpstream, post;

/// An image block as Claude Code sends one.
Map<String, Object?> imageBlock(String data, {String type = 'image/png'}) => {
  'type': 'image',
  'source': {'type': 'base64', 'media_type': type, 'data': data},
};

Map<String, Object?> message(List<Object?> content) => {
  'role': 'user',
  'content': content,
};

Map<String, Object?> request(List<Map<String, Object?>> messages) => {
  'model': 'deepseek-v4',
  'max_tokens': 8,
  'messages': messages,
};

/// A picture of [width] by [height], its header enough for [imageSize] to
/// say so.
Uint8List pngBytes(int width, int height) {
  final bytes = Uint8List(33);
  bytes.setAll(0, const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  bytes.setAll(12, ascii.encode('IHDR'));
  ByteData.sublistView(bytes)
    ..setUint32(16, width)
    ..setUint32(20, height);
  return bytes;
}

Uint8List gifBytes(int width, int height) {
  final bytes = Uint8List(16);
  bytes.setAll(0, ascii.encode('GIF89a'));
  ByteData.sublistView(bytes)
    ..setUint16(6, width, Endian.little)
    ..setUint16(8, height, Endian.little);
  return bytes;
}

Uint8List jpegBytes(int width, int height) {
  final bytes = Uint8List(20);
  ByteData.sublistView(bytes)
    ..setUint16(0, 0xffd8)
    ..setUint16(2, 0xffc0)
    ..setUint16(4, 17)
    ..setUint8(6, 8)
    ..setUint16(7, height)
    ..setUint16(9, width);
  return bytes;
}

Uint8List webpBytes(int width, int height) {
  final bytes = Uint8List(30);
  bytes.setAll(0, ascii.encode('RIFF'));
  bytes.setAll(8, ascii.encode('WEBP'));
  bytes.setAll(12, ascii.encode('VP8X'));
  bytes.setAll(20, const [0, 0, 0, 0]);
  void put24(int at, int value) {
    bytes[at] = value & 0xff;
    bytes[at + 1] = (value >> 8) & 0xff;
    bytes[at + 2] = (value >> 16) & 0xff;
  }

  put24(24, width - 1);
  put24(27, height - 1);
  return bytes;
}

void main() {
  group('offloadCountFor', () {
    const budget = ImageOffloadBudget(
      maxBytes: 1000,
      byteQuantum: 500,
      maxImages: 3,
      countQuantum: 2,
    );

    test('nothing over the budget is left out', () {
      expect(offloadCountFor([100, 100, 100], budget), 0);
    });

    test('images over the count go in quanta, oldest first', () {
      expect(offloadCountFor([100, 100, 100, 100], budget), 2);
    });

    test('bytes over the budget go as the oldest take them', () {
      expect(offloadCountFor([600, 600], budget), 1);
    });

    test('count and bytes both, whichever is more', () {
      expect(offloadCountFor([600, 600, 100, 100], budget), 2);
      // 1800 bytes against 1000: 800 over, in 500 steps, which the second
      // picture's 600 passes.
      expect(offloadCountFor([600, 600, 600], budget), 2);
    });

    test('DeepSeek\'s own: 20 MiB inline, in 10 MiB steps', () {
      final eighth = 2 * 1024 * 1024;
      expect(offloadCountFor(List.filled(10, eighth), deepSeekImages), 0);
      expect(offloadCountFor(List.filled(11, eighth), deepSeekImages), 5);
    });
  });

  group('imageOccurrences', () {
    test('are the inline pictures, oldest first, and only those', () {
      final body = request([
        message([
          {'type': 'text', 'text': 'look'},
          imageBlock('AAAA'),
          {
            'type': 'image',
            'source': {'type': 'url', 'url': 'https://example.com/a.png'},
          },
        ]),
        message([
          {'type': 'text', 'text': 'and'},
          imageBlock('BBBBBB'),
        ]),
      ]);
      final found = imageOccurrences(body);
      expect(found, hasLength(2));
      expect(found.first.message, 0);
      expect(found.first.path, [1]);
      expect(found.last.message, 1);
      expect(found.last.path, [1]);
      expect(found.last.byteLength, 6);
    });

    test('a tool result\'s pictures count as the request carries them', () {
      final body = request([
        message([
          {'type': 'text', 'text': 'look'},
        ]),
        message([
          {
            'type': 'tool_result',
            'tool_use_id': 'call-1',
            'content': [
              {'type': 'text', 'text': 'screenshot:'},
              imageBlock('CCCC'),
            ],
          },
        ]),
      ]);
      final found = imageOccurrences(body);
      expect(found, hasLength(1));
      expect(found.single.message, 1);
      expect(found.single.path, [0, 1]);
      expect(found.single.byteLength, 4);
    });

    test('none in a request without messages', () {
      expect(imageOccurrences({'model': 'x'}), isEmpty);
    });
  });

  group('withOffloadedImages', () {
    test('replaces them where they are, and nothing else', () {
      final body = request([
        message([
          {'type': 'text', 'text': '[Image #1]'},
          imageBlock('AAAA'),
          {'type': 'text', 'text': 'after'},
        ]),
        message([imageBlock('BBBB')]),
      ]);
      final occurrences = imageOccurrences(body);
      final offloaded = withOffloadedImages(
        body,
        occurrences,
        1,
        (index, occurrence) => 'left out ${occurrence.data}',
      );
      final first = ((offloaded['messages'] as List).first as Map)['content'];
      expect(first, [
        {'type': 'text', 'text': '[Image #1]'},
        {'type': 'text', 'text': 'left out AAAA'},
        {'type': 'text', 'text': 'after'},
      ]);
      final second = ((offloaded['messages'] as List).last as Map)['content'];
      expect(second, [imageBlock('BBBB')]);
      // The request handed in is left as it was.
      expect(imageOccurrences(body), hasLength(2));
    });

    test('nothing to leave out: the same request', () {
      final body = request([
        message([imageBlock('AAAA')]),
      ]);
      expect(
        withOffloadedImages(body, imageOccurrences(body), 0, (_, _) => ''),
        same(body),
      );
    });

    test('replaces a tool result\'s picture inside it', () {
      final body = request([
        message([
          {
            'type': 'tool_result',
            'tool_use_id': 'call-1',
            'content': [
              {'type': 'text', 'text': 'screenshot:'},
              imageBlock('CCCC'),
            ],
          },
          imageBlock('DDDD'),
        ]),
      ]);
      final offloaded = withOffloadedImages(
        body,
        imageOccurrences(body),
        2,
        (index, occurrence) => 'left out ${occurrence.data}',
      );
      final content =
          ((offloaded['messages'] as List).single as Map)['content'] as List;
      expect(content[0], {
        'type': 'tool_result',
        'tool_use_id': 'call-1',
        'content': [
          {'type': 'text', 'text': 'screenshot:'},
          {'type': 'text', 'text': 'left out CCCC'},
        ],
      });
      expect(content[1], {'type': 'text', 'text': 'left out DDDD'});
    });

    test('a revised picture takes the old one\'s place', () {
      final body = request([
        message([imageBlock('AAAA')]),
      ]);
      final revised = withImagesReplaced(body, [
        (
          imageOccurrences(body).single,
          Uint8List.fromList([1, 2, 3]),
          'image/jpeg',
        ),
      ]);
      final content =
          ((revised['messages'] as List).single as Map)['content'] as List;
      expect(content.single, {
        'type': 'image',
        'source': {
          'type': 'base64',
          'media_type': 'image/jpeg',
          'data': base64Encode([1, 2, 3]),
        },
      });
      // What was handed in is left as it was.
      expect(imageOccurrences(body).single.data, 'AAAA');
    });
  });

  group('reviseImage', () {
    test('leaves a picture under the target alone', () async {
      final small = Uint8List.fromList(List.filled(1024, 0x41));
      expect(await reviseImage(small), isNull);
    });

    test('keeps the dimensions DeepSeek\'s token grid takes whole', () {
      expect(deepSeekRequestImageDimensions(800, 600), (
        width: 800,
        height: 600,
      ));
      // Never enlarged.
      expect(deepSeekRequestImageDimensions(100, 80), (width: 100, height: 80));
    });

    test('solves the aspect ratio at the grid\'s long edge', () {
      final wide = deepSeekRequestImageDimensions(4000, 3000);
      expect(wide.width, lessThan(4000));
      expect(wide.height, lessThan(3000));
      expect((wide.width / wide.height - 4000 / 3000).abs(), lessThan(0.01));
      final tall = deepSeekRequestImageDimensions(1000, 4000);
      expect(tall.height, lessThan(4000));
      expect(tall.width, lessThan(1000));
      expect((tall.width / tall.height - 1000 / 4000).abs(), lessThan(0.01));
    });
  });

  group('offloadedImageText', () {
    test('names the picture, and where it can be read again', () {
      final text = offloadedImageText(
        digest: '0123456789abcdef',
        mediaType: 'image/png',
        bytes: 1258291,
        path: r'C:\data\pastes\images\0123456789abcdef0123.png',
        width: 1024,
        height: 768,
      );
      expect(text, startsWith('[Image omitted to fit DeepSeek\'s request'));
      expect(text, contains('sha256:01234567'));
      expect(text, contains('(image/png, 1.2 MB)'));
      expect(
        text,
        contains(
          'Read-only copy: "C:\\data\\pastes\\images\\'
          '0123456789abcdef0123.png" (1024x768 px).',
        ),
      );
    });

    test('says so when there is no copy to read', () {
      final text = offloadedImageText(
        digest: '0123456789abcdef',
        mediaType: 'image/jpeg',
        bytes: 2048,
      );
      expect(text, contains('(image/jpeg, 2 KB)'));
      expect(text, contains('No local copy is available'));
      expect(text, isNot(contains('Read-only copy')));
    });
  });

  group('imageSize', () {
    test('reads each picture\'s header', () {
      expect(imageSize(pngBytes(640, 480)), (width: 640, height: 480));
      expect(imageSize(gifBytes(32, 24)), (width: 32, height: 24));
      expect(imageSize(jpegBytes(800, 600)), (width: 800, height: 600));
      expect(imageSize(webpBytes(1920, 1080)), (width: 1920, height: 1080));
    });

    test('says nothing of what is not a picture it knows', () {
      expect(imageSize(Uint8List.fromList(List.filled(40, 0x41))), isNull);
      expect(imageSize(pngBytes(1, 1).sublist(0, 12)), isNull);
    });
  });

  group('ImageOffloadStore', () {
    late Directory data;
    late String file;

    setUp(() {
      data = Directory.systemTemp.createTempSync('image-offload-test');
      file = '${data.path}${Platform.pathSeparator}image-offload.json';
    });

    tearDown(() {
      if (data.existsSync()) data.deleteSync(recursive: true);
    });

    test('keeps what was left out, for the next run too', () {
      final store = ImageOffloadStore(() => file);
      expect(store.remembered('s1'), isNull);
      store.remember(
        's1',
        const OffloadedImages([
          OffloadedImage(length: 300, digest: 'aaaa', width: 10, height: 20),
          OffloadedImage(length: 400, digest: 'bbbb'),
        ]),
      );
      final again = ImageOffloadStore(() => file).remembered('s1')!;
      expect(again.count, 2);
      expect(again.images.first.digest, 'aaaa');
      expect(again.images.first.bytes, 225);
      expect((again.images.first.width, again.images.first.height), (10, 20));
      expect(again.images.last.width, isNull);
    });

    test('a file it cannot read is one that remembers nothing', () {
      File(file).writeAsStringSync('{ not json');
      final store = ImageOffloadStore(() => file);
      expect(store.remembered('s1'), isNull);
      store.remember(
        's1',
        const OffloadedImages([OffloadedImage(length: 1, digest: 'cc')]),
      );
      expect(store.remembered('s1')!.count, 1);
    });

    test('keeps each conversation apart', () {
      final store = ImageOffloadStore(() => file);
      store.remember(
        's1',
        const OffloadedImages([OffloadedImage(length: 1, digest: 'aa')]),
      );
      expect(store.remembered('s2'), isNull);
    });

    test('stops at what one conversation may leave out', () {
      final store = ImageOffloadStore(() => file);
      store.remember(
        's1',
        OffloadedImages([
          for (var i = 0; i < ImageOffloadStore.maxRemembered + 5; i++)
            OffloadedImage(length: i, digest: '$i'),
        ]),
      );
      expect(store.remembered('s1')!.count, ImageOffloadStore.maxRemembered);
    });
  });

  group('the proxy', () {
    late FakeUpstream upstream;
    late Directory data;
    late ModelProxy proxy;
    late ModelProvider deepSeek;

    setUp(() async {
      // Real sockets, on this machine: not the test binding's 400s.
      HttpOverrides.global = null;
      upstream = await FakeUpstream.start();
      data = Directory.systemTemp.createTempSync('image-offload-proxy');
      deepSeek = ModelProvider(
        id: 'ds',
        name: 'DeepSeek',
        protocol: ProviderProtocol.anthropic,
        baseUrl: 'https://api.deepseek.com/anthropic',
        // This machine's, in place of the upstream's.
        endpointUrl: '${upstream.base}/v1/messages',
        models: const [ProviderModel(id: 'deepseek-v4')],
      );
      proxy = ModelProxy(
        provider: (id) => id == deepSeek.id ? deepSeek : null,
        key: (_) async => 'sk-upstream',
        findProxy: (_) => 'DIRECT',
        imageOffload: ImageOffloadStore(
          () => '${data.path}${Platform.pathSeparator}image-offload.json',
        ),
        pastesImages: () => '${data.path}${Platform.pathSeparator}images',
        // A pixel's worth, to not ship a screenshot's megabytes here.
        imageBudget: const ImageOffloadBudget(
          maxBytes: 300,
          byteQuantum: 200,
          maxImages: 10,
          countQuantum: 1,
        ),
        token: 'tok',
      );
    });

    tearDown(() async {
      await proxy.close();
      await upstream.close();
      if (data.existsSync()) data.deleteSync(recursive: true);
    });

    Future<Uri> messages() async {
      final endpoint = await proxy.endpoint('ds');
      return Uri.parse('${endpoint.baseUrl}/v1/messages');
    }

    List<Object?> contentSent(int request) {
      final body = upstream.requests[request].body as Map;
      return ((body['messages'] as List).first as Map)['content'] as List;
    }

    test('leaves out the oldest pictures, for every request after', () async {
      final body = request([
        message([
          imageBlock('A' * 200),
          imageBlock('B' * 200),
          imageBlock('C' * 200),
        ]),
      ]);
      final headers = {
        'authorization': 'Bearer tok',
        'x-claude-code-session-id': 'session-1',
      };
      expect(
        (await post(await messages(), body, headers: headers)).status,
        200,
      );
      var sent = contentSent(0);
      expect((sent[0] as Map)['type'], 'text');
      expect((sent[1] as Map)['type'], 'text');
      expect((sent[2] as Map)['type'], 'image');
      expect('${(sent[0] as Map)['text']}', contains('Image omitted'));

      // The same conversation again: still out, and nothing more.
      await post(await messages(), body, headers: headers);
      sent = contentSent(1);
      expect((sent[0] as Map)['type'], 'text');
      expect((sent[2] as Map)['type'], 'image');
    });

    test('another conversation sends its pictures as they are', () async {
      final big = request([
        message([imageBlock('A' * 200), imageBlock('B' * 200)]),
      ]);
      final small = request([
        message([imageBlock('C' * 200)]),
      ]);
      await post(
        await messages(),
        big,
        headers: {
          'authorization': 'Bearer tok',
          'x-claude-code-session-id': 'session-1',
        },
      );
      await post(
        await messages(),
        small,
        headers: {
          'authorization': 'Bearer tok',
          'x-claude-code-session-id': 'session-2',
        },
      );
      expect(contentSent(1), [imageBlock('C' * 200)]);
    });
  });
}
