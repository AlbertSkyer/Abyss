#include "include/abyss_webview/abyss_web_view_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "abyss_webview_plugin.h"

void AbyssWebViewPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  abyss_webview::AbyssWebViewPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}

void AbyssWebViewPluginDetachView(int64_t view_id) {
  abyss_webview::AbyssWebViewPlugin::DetachView(view_id);
}
