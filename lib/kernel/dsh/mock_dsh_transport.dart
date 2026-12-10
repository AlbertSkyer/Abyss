import 'dart:async';

import 'dsh_transport.dart';

/// A scripted ACP server for tests: the same shapes dsh 0.2.2-rc.5 sent in
/// the local probes, without a process or a model.
class MockDshTransport implements DshTransport {
  MockDshTransport({this.sessionId = 'dsh-session'});

  final String sessionId;
  final StreamController<Map<String, Object?>> _out =
      StreamController<Map<String, Object?>>.broadcast(sync: true);
  final Completer<void> _exited = Completer<void>();
  final List<Map<String, Object?>> written = [];
  final Map<String, Object?> _config = {
    'model': '["deepseek-official","deepseek-v4-flash"]',
    'reasoning_effort': 'high',
  };
  Map<String, Object?>? _prompt;
  bool cancelled = false;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  @override
  Future<void> get exited => _exited.future;

  @override
  String get diagnostics => '';

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    final method = message['method'] as String?;
    if (method == null) return; // The answer to one of our requests.
    final id = message['id'];
    switch (method) {
      case 'initialize':
        _respond(id, {
          'protocolVersion': 1,
          'agentInfo': {'name': 'deepseek-harness-acp', 'version': '0.0.1'},
          'agentCapabilities': {
            'promptCapabilities': {
              'image': false,
              'audio': false,
              'embeddedContext': false,
            },
            'sessionCapabilities': {
              'close': <String, Object?>{},
              'list': <String, Object?>{},
              'resume': <String, Object?>{},
            },
          },
          'authMethods': <Object?>[],
        });
      case 'session/new':
        _respond(id, {
          'sessionId': sessionId,
          'configOptions': _configOptions(),
        });
      case 'session/resume':
        _respond(id, {'configOptions': _configOptions()});
      case 'session/set_config_option':
        final params = (message['params'] as Map).cast<String, Object?>();
        _config['${params['configId']}'] = params['value'];
        _respond(id, {'configOptions': _configOptions()});
      case 'session/prompt':
        _prompt = message;
      case 'session/cancel':
        cancelled = true;
      case 'session/close':
        _respond(id, const {});
      default:
        _respond(id, const {});
    }
  }

  /// Pushes one `session/update` notification.
  void pushUpdate(Map<String, Object?> update) => push({
    'jsonrpc': '2.0',
    'method': 'session/update',
    'params': {'sessionId': sessionId, 'update': update},
  });

  /// Pushes one live assistant delta from the dsh plugin.
  void pushLive({
    required String attemptId,
    required String kind,
    required String text,
  }) => push({
    'jsonrpc': '2.0',
    'method': 'dsh/live-chunk',
    'params': {
      'sessionId': sessionId,
      'attemptId': attemptId,
      'kind': kind,
      'text': text,
    },
  });

  /// Pushes any server message, e.g. a permission request.
  void push(Map<String, Object?> message) => _out.add(message);

  /// Settles the prompt request the kernel is waiting on.
  void completePrompt({String stopReason = 'end_turn'}) {
    final prompt = _prompt;
    if (prompt == null) return;
    _prompt = null;
    _respond(prompt['id'], {'stopReason': stopReason});
  }

  @override
  void close() {
    if (_out.isClosed) return;
    unawaited(_out.close());
    if (!_exited.isCompleted) _exited.complete();
  }

  void _respond(Object? id, Map<String, Object?> result) =>
      _out.add({'jsonrpc': '2.0', 'id': id, 'result': result});

  List<Object?> _configOptions() => [
    {
      'id': 'model',
      'name': 'Model',
      'category': 'model',
      'type': 'select',
      'currentValue': _config['model'],
      'options': [
        {
          'group': 'deepseek-official',
          'name': 'DeepSeek',
          'options': [
            {
              'value': '["deepseek-official","deepseek-v4-flash"]',
              'name': 'deepseek-v4-flash',
            },
          ],
        },
      ],
    },
    {
      'id': 'reasoning_effort',
      'name': 'Reasoning effort',
      'category': 'thought_level',
      'type': 'select',
      'currentValue': _config['reasoning_effort'],
      'options': [
        {'value': 'off', 'name': 'Off', 'description': 'No reasoning'},
        {'value': 'low', 'name': 'Low', 'description': 'Routine tasks'},
        {'value': 'high', 'name': 'High', 'description': 'Default balance'},
        {'value': 'max', 'name': 'Max', 'description': 'Hardest tasks'},
      ],
    },
  ];
}
