import 'dsh_transport.dart';

/// dsh is a desktop runtime; the web build cannot start it.
Future<DshTransport> startDshProcess(DshLaunch launch) =>
    throw UnsupportedError('dsh runs on desktop only');
