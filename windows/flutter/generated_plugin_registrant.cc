//
//  Generated file. Do not edit.
//

// clang-format off

#include "generated_plugin_registrant.h"

#include <abyss_webview/abyss_web_view_plugin_c_api.h>
#include <bao_screen/bao_screen_plugin_c_api.h>
#include <bonsoir_windows/bonsoir_windows_plugin_c_api.h>
#include <file_selector_windows/file_selector_windows.h>

void RegisterPlugins(flutter::PluginRegistry* registry) {
  AbyssWebViewPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("AbyssWebViewPluginCApi"));
  BaoScreenPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("BaoScreenPluginCApi"));
  BonsoirWindowsPluginCApiRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("BonsoirWindowsPluginCApi"));
  FileSelectorWindowsRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("FileSelectorWindows"));
}
