import 'dsh_locator_stub.dart'
    if (dart.library.io) 'dsh_locator_io.dart'
    as impl;
import 'dsh_locator_types.dart';

export 'dsh_locator_types.dart';

/// Finds the dsh CLI as the user's terminal would: the path set for it,
/// the PATH, then the usual npm/pnpm/Volta locations.
abstract final class DshLocator {
  static Future<DshCli> locate({
    String? namedPath,
    Map<String, String>? environment,
  }) => impl.locateDsh(namedPath: namedPath, environment: environment);
}
