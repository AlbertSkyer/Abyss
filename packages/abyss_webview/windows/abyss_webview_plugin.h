#ifndef ABYSS_WEBVIEW_PLUGIN_H_
#define ABYSS_WEBVIEW_PLUGIN_H_

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <wrl/client.h>

#include <cstdint>
#include <memory>
#include <string>
#include <unordered_map>

#include "WebView2.h"

namespace abyss_webview {

// The embedded browser, drawn by WebView2 itself as a plain child window over
// the Flutter view that hosts it — no composition surface, no texture, no
// Windows.Graphics.Capture. Each tab keeps its own off-screen host window for
// its lifetime, and is moved (put_ParentWindow) onto the Flutter view's HWND
// only while it is shown. A tab is therefore never invalidated by a view
// moving, resizing or going away: hiding moves it back to its own host, and
// the runner tells the plugin (DetachView) before a view's HWND is destroyed.
class AbyssWebViewPlugin final : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  // The runner calls this before a Flutter view is destroyed, so every tab
  // shown in that view is moved back to its own hidden host window first.
  static void DetachView(int64_t view_id);

  explicit AbyssWebViewPlugin(flutter::PluginRegistrarWindows* registrar);
  ~AbyssWebViewPlugin() override;
  AbyssWebViewPlugin(const AbyssWebViewPlugin&) = delete;
  AbyssWebViewPlugin& operator=(const AbyssWebViewPlugin&) = delete;

 private:
  using Result = std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>;

  struct Subscription {
    Microsoft::WRL::ComPtr<ICoreWebView2DevToolsProtocolEventReceiver> receiver;
    EventRegistrationToken token{};
  };

  struct Tab {
    int32_t id = 0;
    // Its own host window, kept off screen for the tab's whole life: the
    // controller is created on it and moved back to it whenever the tab is
    // hidden or the view it was shown in goes away.
    HWND window = nullptr;
    Microsoft::WRL::ComPtr<ICoreWebView2Controller> controller;
    Microsoft::WRL::ComPtr<ICoreWebView2> web_view;
    // The Flutter view the tab is parented to while shown; -1 when hidden.
    int64_t view_id = -1;
    // The viewport Flutter asked for: bounds in the view's physical pixels,
    // and the device scale the page is rasterized at.
    LONG x = 0;
    LONG y = 0;
    int width = 1280;
    int height = 800;
    double scale = 1.0;
    std::wstring url;
    std::wstring title;
    bool loading = false;
    bool can_go_back = false;
    bool can_go_forward = false;
    bool visible = false;
    std::unordered_map<std::string, Subscription> subscriptions;
  };

  void HandleMethodCall(const flutter::MethodCall<flutter::EncodableValue>& call,
                        Result result);
  void Initialize(const flutter::EncodableMap& args, Result result);
  void CreateTab(const flutter::EncodableMap& args, Result result);
  void CloseTab(int32_t id, Result result);
  void SetViewportBounds(Tab* tab, const flutter::EncodableMap& args,
                         Result result);
  void EmitState(Tab* tab);
  void EmitEvent(Tab* tab, const std::string& method, const std::string& params);
  void CompleteCdp(Tab* tab, const std::string& method, const std::string& params,
                   Result result);
  // Moves the tab back to its own host window and hides it, without looking at
  // whatever view it may have been parented to.
  void Detach(Tab* tab);
  // The HWND of the Flutter view named by |view_id|, null when there is none.
  HWND ResolveView(int64_t view_id);
  Tab* FindTab(int32_t id);
  bool CreateHostWindow(Tab* tab);
  void DestroyHostWindow(Tab* tab);
  static std::wstring Utf8ToWide(const std::string& value);
  static std::string WideToUtf8(const wchar_t* value);
  static std::string WideToUtf8(const std::wstring& value);
  static std::string GetString(const flutter::EncodableMap& args,
                               const char* key);
  static int32_t GetInt(const flutter::EncodableMap& args, const char* key,
                        int32_t fallback);
  static int64_t GetInt64(const flutter::EncodableMap& args, const char* key,
                          int64_t fallback);
  static double GetDouble(const flutter::EncodableMap& args, const char* key,
                          double fallback);

  flutter::PluginRegistrarWindows* registrar_ = nullptr;
  flutter::BinaryMessenger* messenger_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  Microsoft::WRL::ComPtr<ICoreWebView2Environment> environment_;
  std::shared_ptr<bool> alive_ = std::make_shared<bool>(true);
  std::unordered_map<int32_t, std::unique_ptr<Tab>> tabs_;
  int32_t next_tab_id_ = 1;
  bool initialized_ = false;
  bool runtime_available_ = false;

  // The one instance, for the runner's DetachView: there is a single engine.
  static AbyssWebViewPlugin* instance_;
};

}  // namespace abyss_webview

#endif  // ABYSS_WEBVIEW_PLUGIN_H_
