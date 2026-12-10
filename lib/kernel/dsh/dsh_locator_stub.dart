import 'dsh_locator_types.dart';

/// dsh is a desktop runtime; the web build cannot run it.
Future<DshCli> locateDsh({
  String? namedPath,
  Map<String, String>? environment,
}) => throw UnsupportedError('dsh runs on desktop only');
