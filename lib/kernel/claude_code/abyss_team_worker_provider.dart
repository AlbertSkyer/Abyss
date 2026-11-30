import '../../models/launch_environment.dart'
    show ProxyEndpoint, isModelProxyUrl;
import '../../models/model_provider.dart' show builtinProviderId, parseModelRef;
import 'abyss_team_worker.dart' show AbyssTeamWorkerUnsafeLaunch;

/// Resolves the loopback model-proxy endpoint for one authorized
/// provider-qualified model, or null when the host does not allow it.
///
/// [provider] and [model] are the parsed parts of `@provider/model`.
/// The host must decide from its own approved model list and provider
/// settings, never from prompt text, a session's environment, or any other
/// value the worker can influence. Use a scoped `ModelProxy.workerEndpoint`
/// grant, never the general-purpose proxy token or an upstream credential.
typedef AbyssTeamWorkerAuthorize = Future<ProxyEndpoint?> Function(
  String provider,
  String model,
);

/// The exact model and host-proxied endpoint a text-only worker may use.
final class AbyssTeamWorkerRoute {
  const AbyssTeamWorkerRoute({
    required this.provider,
    required this.model,
    required this.endpoint,
  });

  /// The provider parsed from [model].
  final String provider;

  /// The exact provider-qualified model the CLI is bound to.
  final String model;

  /// The loopback model-proxy endpoint and its run token.
  final ProxyEndpoint endpoint;
}

/// Routes text-only Abyss team workers through the app's existing model
/// proxy.
///
/// It is deliberately narrow: it accepts one exact, host-authorized
/// provider-qualified model (`@provider/model`) and returns only a loopback
/// proxy endpoint. It never accepts an environment map, a base URL, an API
/// key, a CLI alias, or a provider chosen by a prompt. A model is exactly
/// what the host bound it to: no effort suffix, fast marker or fallback.
/// Everything unsafe throws [AbyssTeamWorkerUnsafeLaunch] before a worker
/// is started.
final class AbyssTeamWorkerProvider {
  const AbyssTeamWorkerProvider({required this.authorize});

  final AbyssTeamWorkerAuthorize authorize;

  /// Provider ids become a URL path segment of the model proxy.
  static final _providerId = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

  /// What may not appear in a model id here: a provider-qualified model is
  /// an exact id, not an alias, an effort (`model(high)`), a fast marker
  /// (`;fast`) or anything with whitespace or control characters.
  static final _unsafeModel = RegExp(r'[\s\x00-\x1f\x7f();]');

  static final _whitespace = RegExp(r'\s');

  /// Validates [qualifiedModel] and resolves the host's proxy endpoint for
  /// it. The returned model is [qualifiedModel] unchanged.
  Future<AbyssTeamWorkerRoute> route(String qualifiedModel) async {
    final ref = _exactRef(qualifiedModel);

    final ProxyEndpoint? endpoint;
    try {
      endpoint = await authorize(ref.provider, ref.model);
    } on AbyssTeamWorkerUnsafeLaunch {
      rethrow;
    } on Object catch (error) {
      throw AbyssTeamWorkerUnsafeLaunch(
        'The worker model is not authorized.',
        detail: '$error',
      );
    }
    if (endpoint == null) {
      throw AbyssTeamWorkerUnsafeLaunch(
        'The worker model is not authorized.',
        detail: '$qualifiedModel is not an approved provider model.',
      );
    }

    return AbyssTeamWorkerRoute(
      provider: ref.provider,
      model: qualifiedModel,
      endpoint: _exactEndpoint(ref.provider, endpoint),
    );
  }

  /// The provider and model [value] names, only if it is one exact,
  /// routeable provider-qualified model.
  static ({String provider, String model}) _exactRef(String value) {
    Never unsafe(String detail) => throw AbyssTeamWorkerUnsafeLaunch(
      'The worker model is not a provider-qualified model.',
      detail: detail,
    );

    if (value.isEmpty || value != value.trim()) {
      unsafe('The model has surrounding whitespace.');
    }
    final ref = parseModelRef(value);
    if (ref == null) {
      unsafe('Expected @provider/model, got "$value".');
    }
    if (ref.provider == builtinProviderId) {
      unsafe('$builtinProviderId is not a model proxy upstream.');
    }
    if (!_providerId.hasMatch(ref.provider)) {
      unsafe('The provider id "${ref.provider}" is not routeable.');
    }
    if (_unsafeModel.hasMatch(ref.model)) {
      unsafe(
        'The model id "${ref.model}" is not an exact model id; '
        'no alias, effort, fast marker or whitespace is allowed.',
      );
    }
    return ref;
  }

  /// [endpoint] only if it is this machine's model proxy for [provider].
  static ProxyEndpoint _exactEndpoint(String provider, ProxyEndpoint endpoint) {
    Never unsafe(String detail) => throw AbyssTeamWorkerUnsafeLaunch(
      'The worker endpoint is not the host model proxy.',
      detail: detail,
    );

    final base = endpoint.baseUrl;
    if (base.isEmpty || base != base.trim()) {
      unsafe('The proxy URL has surrounding whitespace.');
    }
    final url = Uri.tryParse(base);
    if (url == null ||
        url.scheme != 'http' ||
        url.host != '127.0.0.1' ||
        !url.hasPort ||
        url.port < 1 ||
        url.port > 65535 ||
        url.userInfo.isNotEmpty ||
        url.hasQuery ||
        url.hasFragment ||
        !isModelProxyUrl(base, provider)) {
      unsafe('Expected http://127.0.0.1:<port>/p/$provider, got "$base".');
    }
    final token = endpoint.token;
    if (token.isEmpty || token != token.trim() || _whitespace.hasMatch(token)) {
      unsafe('The proxy endpoint has no usable run token.');
    }
    return (baseUrl: base, token: token);
  }
}
