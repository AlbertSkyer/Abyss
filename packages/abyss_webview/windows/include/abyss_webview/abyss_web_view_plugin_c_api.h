#ifndef ABYSS_WEBVIEW_PLUGIN_C_API_H_
#define ABYSS_WEBVIEW_PLUGIN_C_API_H_

#include <flutter_plugin_registrar.h>
#include <stdint.h>

#ifdef FLUTTER_PLUGIN_IMPL
#define FLUTTER_PLUGIN_EXPORT __declspec(dllexport)
#else
#define FLUTTER_PLUGIN_EXPORT __declspec(dllimport)
#endif

#if defined(__cplusplus)
extern "C" {
#endif

FLUTTER_PLUGIN_EXPORT void AbyssWebViewPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar);

// The runner tells the plugin a Flutter view is about to be destroyed, so
// every embedded browser tab shown in that view is moved back to its own
// hidden host window before the view's HWND goes away.
FLUTTER_PLUGIN_EXPORT void AbyssWebViewPluginDetachView(int64_t view_id);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // ABYSS_WEBVIEW_PLUGIN_C_API_H_
