import 'dart:convert';
import 'dart:io';

import 'package:bao_remote/src/acp/mcp_schema_proxy.dart';
import 'package:test/test.dart';

void main() {
  group('sanitizeMcpToolsPayload', () {
    test('fills missing and empty items on array tool parameters', () {
      final (sanitized, changed) = sanitizeMcpToolsPayload({
        'jsonrpc': '2.0',
        'id': 1,
        'result': {
          'tools': [
            {
              'name': 'unity_texture',
              'inputSchema': {
                'type': 'object',
                'properties': {
                  'palette': {'type': 'array'},
                  'patches': {'type': 'array', 'items': <String, Object?>{}},
                  'typed': {
                    'type': 'array',
                    'items': {'type': 'integer'},
                  },
                },
              },
            },
          ],
        },
      });
      expect(changed, isTrue);
      final tools = ((sanitized! as Map)['result'] as Map)['tools'] as List;
      final props =
          ((tools.single as Map)['inputSchema'] as Map)['properties'] as Map;
      expect(props['palette'], {
        'type': 'array',
        'items': {'type': 'string'},
      });
      expect(props['patches'], {
        'type': 'array',
        'items': {'type': 'string'},
      });
      expect(props['typed'], {
        'type': 'array',
        'items': {'type': 'integer'},
      });
    });

    test('leaves already-valid schemas unchanged', () {
      final input = {
        'jsonrpc': '2.0',
        'id': 2,
        'result': {
          'tools': [
            {
              'name': 'ok',
              'inputSchema': {
                'type': 'object',
                'properties': {
                  'tags': {
                    'type': 'array',
                    'items': {'type': 'string'},
                  },
                },
              },
            },
          ],
        },
      };
      final (_, changed) = sanitizeMcpToolsPayload(input);
      expect(changed, isFalse);
    });
  });

  group('McpSchemaProxy', () {
    test(
      'proxies JSON and SSE tools/list responses with sanitized array items '
      'and forwards upstream headers',
      () async {
        String? seenAuth;
        String? seenSession;
        final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => upstream.close(force: true));
        upstream.listen((request) async {
          seenAuth = request.headers.value(HttpHeaders.authorizationHeader);
          seenSession = request.headers.value('mcp-session-id');
          final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          final reply = {
            'jsonrpc': '2.0',
            'id': body['id'],
            'result': {
              'tools': [
                {
                  'name': 'unity_texture',
                  'inputSchema': {
                    'type': 'object',
                    'properties': {
                      'palette': {'type': 'array'},
                    },
                  },
                },
              ],
            },
          };
          final response = request.response;
          response.headers.set('mcp-session-id', 'sess-1');
          if (request.uri.queryParameters['mode'] == 'sse') {
            response.headers.contentType = ContentType('text', 'event-stream');
            response.write('event: message\n');
            response.write('data: ${jsonEncode(reply)}\n\n');
          } else {
            response.headers.contentType = ContentType.json;
            response.write(jsonEncode(reply));
          }
          await response.close();
        });

        final proxy = await McpSchemaProxy.start(
          Uri.http('127.0.0.1:${upstream.port}', '/mcp'),
          headers: const [(name: 'Authorization', value: 'Bearer upstream-tok')],
        );
        addTearDown(proxy.close);

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        // Wrong token is rejected.
        final badReq = await client.postUrl(proxy.url);
        badReq.headers.set(HttpHeaders.authorizationHeader, 'Bearer wrong');
        final badResp = await badReq.close();
        expect(badResp.statusCode, HttpStatus.notFound);
        await badResp.drain<void>();

        // Plain JSON response.
        final jsonReq = await client.postUrl(proxy.url);
        jsonReq.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer ${proxy.token}')
          ..set('mcp-session-id', 'sess-in')
          ..contentType = ContentType.json;
        jsonReq.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'}));
        final jsonResp = await jsonReq.close();
        expect(jsonResp.statusCode, HttpStatus.ok);
        expect(jsonResp.headers.value('mcp-session-id'), 'sess-1');
        expect(seenAuth, 'Bearer upstream-tok');
        expect(seenSession, 'sess-in');
        final decoded =
            jsonDecode(await utf8.decoder.bind(jsonResp).join()) as Map;
        final tools = (decoded['result'] as Map)['tools'] as List;
        final palette =
            (((tools.single as Map)['inputSchema'] as Map)['properties']
                as Map)['palette'];
        expect(palette, {
          'type': 'array',
          'items': {'type': 'string'},
        });

        // SSE response.
        final sseReq = await client.postUrl(
          proxy.url.replace(query: 'mode=sse'),
        );
        sseReq.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer ${proxy.token}')
          ..contentType = ContentType.json;
        sseReq.write(jsonEncode({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'}));
        final sseResp = await sseReq.close();
        expect(sseResp.statusCode, HttpStatus.ok);
        final sseText = await utf8.decoder.bind(sseResp).join();
        final dataLine = sseText
            .split('\n')
            .firstWhere((line) => line.startsWith('data:'));
        final sseDecoded = jsonDecode(dataLine.substring(5).trim()) as Map;
        final sseTools = (sseDecoded['result'] as Map)['tools'] as List;
        final ssePalette =
            (((sseTools.single as Map)['inputSchema'] as Map)['properties']
                as Map)['palette'];
        expect(ssePalette, {
          'type': 'array',
          'items': {'type': 'string'},
        });
      },
    );
  });
}
