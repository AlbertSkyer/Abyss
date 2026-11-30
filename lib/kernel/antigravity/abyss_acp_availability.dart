import 'dart:ffi';
import 'dart:io';

import '../../platform/app_edition.dart';
import 'abyss_acp_release_policy.dart';
import 'abyss_agy_runtime.dart' show AbyssAgyOfficialBuild;

/// Production visibility is derived from the reviewed build and policy, never
/// from a user setting. Visibility is not proof of installed, signed-in setup.
abstract final class AbyssAcpAvailability {
  static const policyRevision = 'abyss-acp-product-v1';

  static bool get canSetUp =>
      AppEdition.isAbyss &&
      Platform.isWindows &&
      Abi.current() == Abi.windowsX64 &&
      AbyssAcpReleasePolicy.production
          .evaluate(
            runtimeVersion: AbyssAgyOfficialBuild.version,
            policyVersion: policyRevision,
            context: const AbyssAcpReleaseContext(),
          )
          .canSetUp;
}
