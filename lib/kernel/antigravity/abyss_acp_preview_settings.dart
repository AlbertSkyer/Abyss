import 'dart:ffi';
import 'dart:io';

import '../../platform/app_edition.dart';
import 'abyss_agy_preview_runtime.dart';
import '../../settings/user_settings.dart';

/// Explicit opt-in to the standalone, prompt-guided Windows preview. This
/// setting does not change the release policy for Abyss-hosted ACP teams.
abstract final class AbyssAcpPreviewSettings {
  static const key = 'abyss.antigravity.acpPreview';
  static const executionCore = 'agy-preview';

  static bool get supported =>
      AppEdition.isAbyss &&
      Platform.isWindows &&
      Abi.current() == Abi.windowsX64;

  static bool get enabled =>
      supported && SettingsFiles.instance.settings[key] == true;

  static Future<void> setEnabled(bool enabled) async {
    if (!supported) return;
    await SettingsFiles.instance.settings.update(key, enabled ? true : null);
    if (!enabled) await AbyssAgyPreviewRuntime.instance.stopAll();
  }
}
