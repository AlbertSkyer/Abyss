import 'dsh_session_store_types.dart';

/// dsh keeps its session logs on the desktop.
DshSessionStore openDshSessionStore(String root) =>
    throw UnsupportedError('dsh session logs are read on desktop only');
