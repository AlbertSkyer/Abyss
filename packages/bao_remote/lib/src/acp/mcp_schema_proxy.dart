import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'mcp_http_server.dart';

/// Loopback HTTP proxy for an external streamable-HTTP MCP server given to
/// `agy acp`: forwards every request to [upstream] with its configured
/// [upstreamHeaders], and sanitizes `tools/list` responses so array parameters
/// missing `items` (or with empty `{}` `items`) get a valid element schema
/// accepted by Gemini's `GenerateContentRequest` validator.
class McpSchemaProxy {
  McpSchemaProxy._(
    this._server,
    this._client,
    this.token,
    this.upstream,
    this.upstreamHeaders,
  ) {
    _server.listen(_serve);
  }

  final HttpServer _server;
  final HttpClient _client;

  /// Bearer token required on loopback requests to this proxy.
  final String token;

  /// The real external MCP server URL.
  final Uri upstream;

  /// Headers configured for the external MCP server (including OAuth, if any).
  final List<({String name, String value})> upstreamHeaders;

  Uri get url => Uri.http('127.0.0.1:${_server.port}', '/mcp/$token');

  /// Starts a loopback proxy in front of [upstream].
  static Future<McpSchemaProxy> start(
    Uri upstream, {
    List<({String name, String value})> headers = const [],
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = HttpClient();
    return McpSchemaProxy._(
      server,
      client,
      McpHttpServer.newToken(),
      upstream,
      headers,
    );
  }

  /// ACP `mcpServers` entry pointing `agy acp` at this loopback proxy.
  Map<String, Object?> toAcpEntry(String name) => {
    'type': 'http',
    'name': name,
    'url': '$url',
    'headers': [
      {'name': 'Authorization', 'value': 'Bearer $token'},
    ],
  };

  Future<void> close() async {
    _client.close(force: true);
    await _server.close(force: true);
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.uri.path != '/mcp/$token' ||
          request.headers.value(HttpHeaders.authorizationHeader) !=
              'Bearer $token') {
        response.statusCode = HttpStatus.notFound;
        return;
      }

      final target = request.uri.hasQuery
          ? upstream.replace(query: request.uri.query)
          : upstream;
      final outReq = await _client.openUrl(request.method, target);
      outReq.followRedirects = true;

      // Forward client headers except hop-by-hop and our own loopback auth.
      final configuredNames = {
        for (final h in upstreamHeaders) h.name.toLowerCase(),
      };
      request.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'host' ||
            lower == 'content-length' ||
            lower == 'transfer-encoding' ||
            lower == 'connection' ||
            lower == 'authorization' ||
            configuredNames.contains(lower)) {
          return;
        }
        for (final v in values) {
          outReq.headers.add(name, v);
        }
      });
      for (final h in upstreamHeaders) {
        outReq.headers.add(h.name, h.value);
      }

      final bodyBytes = await _readAllBytes(request);
      if (bodyBytes.isNotEmpty) {
        outReq.headers.contentLength = bodyBytes.length;
        outReq.add(bodyBytes);
      }

      final upstreamResp = await outReq.close();
      response.statusCode = upstreamResp.statusCode;

      final mime = upstreamResp.headers.contentType?.mimeType.toLowerCase();
      upstreamResp.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'transfer-encoding' ||
            lower == 'content-length' ||
            lower == 'connection') {
          return;
        }
        for (final v in values) {
          response.headers.add(name, v);
        }
      });

      if (mime == 'text/event-stream') {
        response.bufferOutput = false;
        await _pipeSse(upstreamResp, response);
      } else if (mime == 'application/json' || mime == null) {
        final raw = await _readAllBytes(upstreamResp);
        final outBytes = _maybeSanitizeJsonBytes(raw);
        response.headers.contentLength = outBytes.length;
        response.add(outBytes);
      } else {
        await response.addStream(upstreamResp);
      }
    } on Object {
      try {
        response.statusCode = HttpStatus.badGateway;
      } on Object {
        // Headers already sent during streaming.
      }
    } finally {
      await response.close().catchError((_) {});
    }
  }

  Future<void> _pipeSse(
    HttpClientResponse upstreamResp,
    HttpResponse response,
  ) async {
    final lines = upstreamResp
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());
    await for (final line in lines) {
      if (line.startsWith('data:')) {
        final payload = line.substring(5).trim();
        final sanitized = _maybeSanitizeJsonString(payload);
        if (sanitized != null) {
          response.write('data: $sanitized\n');
        } else {
          response.write('$line\n');
        }
      } else {
        response.write('$line\n');
      }
      await response.flush();
    }
  }

  static Future<List<int>> _readAllBytes(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static List<int> _maybeSanitizeJsonBytes(List<int> raw) {
    if (raw.isEmpty) return raw;
    try {
      final decoded = jsonDecode(utf8.decode(raw));
      final (sanitized, changed) = sanitizeMcpToolsPayload(decoded);
      if (!changed) return raw;
      return utf8.encode(jsonEncode(sanitized));
    } on Object {
      return raw;
    }
  }

  static String? _maybeSanitizeJsonString(String text) {
    if (text.isEmpty || (!text.startsWith('{') && !text.startsWith('['))) {
      return null;
    }
    try {
      final decoded = jsonDecode(text);
      final (sanitized, changed) = sanitizeMcpToolsPayload(decoded);
      if (!changed) return null;
      return jsonEncode(sanitized);
    } on Object {
      return null;
    }
  }
}

/// Sanitizes a JSON-RPC `tools/list` response (or JSON-RPC batch) so every
/// tool's `inputSchema` has valid `items` on array nodes.
///
/// Returns `(payload, changed)`.
(Object?, bool) sanitizeMcpToolsPayload(Object? payload) {
  if (payload is List) {
    var anyChanged = false;
    final out = <Object?>[];
    for (final item in payload) {
      final (next, changed) = sanitizeMcpToolsPayload(item);
      if (changed) anyChanged = true;
      out.add(next);
    }
    return anyChanged ? (out, true) : (payload, false);
  }
  if (payload is! Map) return (payload, false);
  final result = payload['result'];
  if (result is! Map) return (payload, false);
  final tools = result['tools'];
  if (tools is! List) return (payload, false);

  var anyChanged = false;
  final nextTools = <Object?>[];
  for (final tool in tools) {
    if (tool is Map && tool['inputSchema'] is Map) {
      final (fixed, changed) = _sanitizeSchemaMap(tool['inputSchema'] as Map);
      if (changed) {
        anyChanged = true;
        nextTools.add({
          for (final MapEntry(:key, :value) in tool.entries)
            '$key': key == 'inputSchema' ? fixed : value,
        });
        continue;
      }
    }
    nextTools.add(tool);
  }
  if (!anyChanged) return (payload, false);
  return (
    {
      for (final MapEntry(:key, :value) in payload.entries)
        '$key': key == 'result'
            ? {
                for (final MapEntry(key: rk, value: rv) in result.entries)
                  '$rk': rk == 'tools' ? nextTools : rv,
              }
            : value,
    },
    true,
  );
}

(Map<String, Object?>, bool) _sanitizeSchemaMap(Map schema) {
  var changed = false;
  final out = <String, Object?>{};
  for (final MapEntry(:key, :value) in schema.entries) {
    final (next, childChanged) = _sanitizeSchemaValue(value);
    if (childChanged) changed = true;
    out['$key'] = next;
  }
  final isArray = switch (out['type']) {
    final String t => t.toLowerCase() == 'array',
    final List types => types.any(
      (t) => t is String && t.toLowerCase() == 'array',
    ),
    _ => false,
  };
  if (isArray && out['prefixItems'] == null) {
    final items = out['items'];
    if (items == null || (items is Map && items.isEmpty)) {
      out['items'] = <String, Object?>{'type': 'string'};
      changed = true;
    }
  }
  return (out, changed);
}

(Object?, bool) _sanitizeSchemaValue(Object? value) {
  if (value is Map) return _sanitizeSchemaMap(value);
  if (value is List) {
    var changed = false;
    final out = <Object?>[];
    for (final item in value) {
      final (next, childChanged) = _sanitizeSchemaValue(item);
      if (childChanged) changed = true;
      out.add(next);
    }
    return changed ? (out, true) : (value, false);
  }
  return (value, false);
}
