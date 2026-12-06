#include "abyss_webview_plugin.h"

#include <shellapi.h>
#include <wrl.h>

#include <algorithm>
#include <cmath>
#include <utility>

namespace abyss_webview {
namespace {
using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
constexpr wchar_t kWindowClass[] = L"AbyssEmbeddedWebViewHost";

bool IsWebUrl(const std::wstring& url) {
  return _wcsicmp(url.c_str(), L"about:blank") == 0 ||
         _wcsnicmp(url.c_str(), L"https://", 8) == 0 ||
         _wcsnicmp(url.c_str(), L"http://", 7) == 0;
}

bool GetBool(const Map& args, const char* key) {
  const auto it = args.find(Value(key));
  const auto* value = it == args.end() ? nullptr : std::get_if<bool>(&it->second);
  return value != nullptr && *value;
}

LONG Pixels(double value) {
  return std::isfinite(value) ? static_cast<LONG>(std::lround(
      std::clamp(value, -32768.0, 32767.0))) : 0;
}

HRESULT DiscardCdpResult(ICoreWebView2* web_view, const wchar_t* method,
                         const std::wstring& params) {
  return web_view->CallDevToolsProtocolMethod(
      method, params.c_str(),
      Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
          [](HRESULT, LPCWSTR) -> HRESULT { return S_OK; }).Get());
}

}  // namespace

AbyssWebViewPlugin* AbyssWebViewPlugin::instance_ = nullptr;

void AbyssWebViewPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  registrar->AddPlugin(std::make_unique<AbyssWebViewPlugin>(registrar));
}

void AbyssWebViewPlugin::DetachView(int64_t view_id) {
  AbyssWebViewPlugin* plugin = instance_;
  if (plugin == nullptr) return;
  for (auto& item : plugin->tabs_) {
    Tab* tab = item.second.get();
    if (tab->view_id == view_id) plugin->Detach(tab);
  }
}

AbyssWebViewPlugin::AbyssWebViewPlugin(
    flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar), messenger_(registrar->messenger()) {
  instance_ = this;
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger_, "dev.abyss.webview",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleMethodCall(call, std::move(result));
      });
}

AbyssWebViewPlugin::~AbyssWebViewPlugin() {
  *alive_ = false;
  // Flutter may already have destroyed its messenger here: release the
  // WebView2 objects only, never call back into Flutter.
  messenger_ = nullptr;
  registrar_ = nullptr;
  channel_.reset();
  for (auto& item : tabs_) {
    if (item.second->controller) item.second->controller->Close();
    DestroyHostWindow(item.second.get());
  }
  tabs_.clear();
  environment_.Reset();
  if (instance_ == this) instance_ = nullptr;
}

std::wstring AbyssWebViewPlugin::Utf8ToWide(const std::string& value) {
  if (value.empty()) return {};
  const int length = MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                        static_cast<int>(value.size()), nullptr, 0);
  if (length <= 0) return {};
  std::wstring result(static_cast<size_t>(length), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                      result.data(), length);
  return result;
}

std::string AbyssWebViewPlugin::WideToUtf8(const wchar_t* value) {
  return value == nullptr ? std::string() : WideToUtf8(std::wstring(value));
}

std::string AbyssWebViewPlugin::WideToUtf8(const std::wstring& value) {
  if (value.empty()) return {};
  const int length = WideCharToMultiByte(CP_UTF8, 0, value.data(),
                                         static_cast<int>(value.size()), nullptr, 0,
                                         nullptr, nullptr);
  if (length <= 0) return {};
  std::string result(static_cast<size_t>(length), '\0');
  WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                      result.data(), length, nullptr, nullptr);
  return result;
}

std::string AbyssWebViewPlugin::GetString(const flutter::EncodableMap& args,
                                           const char* key) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return {};
  const auto* value = std::get_if<std::string>(&it->second);
  return value == nullptr ? std::string() : *value;
}

int32_t AbyssWebViewPlugin::GetInt(const flutter::EncodableMap& args,
                                   const char* key, int32_t fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* value = std::get_if<int32_t>(&it->second)) return *value;
  if (const auto* value = std::get_if<int64_t>(&it->second)) return static_cast<int32_t>(*value);
  return fallback;
}

int64_t AbyssWebViewPlugin::GetInt64(const flutter::EncodableMap& args,
                                     const char* key, int64_t fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* value = std::get_if<int64_t>(&it->second)) return *value;
  if (const auto* value = std::get_if<int32_t>(&it->second)) return *value;
  return fallback;
}

double AbyssWebViewPlugin::GetDouble(const flutter::EncodableMap& args,
                                     const char* key, double fallback) {
  const auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return fallback;
  if (const auto* value = std::get_if<double>(&it->second)) return *value;
  if (const auto* value = std::get_if<int32_t>(&it->second)) return *value;
  if (const auto* value = std::get_if<int64_t>(&it->second)) return static_cast<double>(*value);
  return fallback;
}

bool AbyssWebViewPlugin::CreateHostWindow(Tab* tab) {
  static ATOM atom = 0;
  if (atom == 0) {
    WNDCLASSEXW klass{};
    klass.cbSize = sizeof(klass);
    klass.lpfnWndProc = &DefWindowProcW;
    klass.hInstance = GetModuleHandleW(nullptr);
    klass.lpszClassName = kWindowClass;
    atom = RegisterClassExW(&klass);
    if (atom == 0 && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
  }
  // Kept off screen and out of Alt+Tab. WebView2's controller needs a window
  // to belong to; while hidden the page lives here, and it is moved onto the
  // Flutter view only when shown.
  const int pixel_width =
      std::max(1, static_cast<int>(tab->width * tab->scale));
  const int pixel_height =
      std::max(1, static_cast<int>(tab->height * tab->scale));
  tab->window = CreateWindowExW(
      WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, kWindowClass, L"Abyss Browser",
      WS_POPUP, -32000, -32000, pixel_width, pixel_height, nullptr, nullptr,
      GetModuleHandleW(nullptr), nullptr);
  if (tab->window == nullptr) return false;
  ShowWindow(tab->window, SW_SHOWNOACTIVATE);
  return true;
}

void AbyssWebViewPlugin::DestroyHostWindow(Tab* tab) {
  if (tab != nullptr && tab->window != nullptr) {
    DestroyWindow(tab->window);
    tab->window = nullptr;
  }
}

AbyssWebViewPlugin::Tab* AbyssWebViewPlugin::FindTab(int32_t id) {
  const auto it = tabs_.find(id);
  return it == tabs_.end() ? nullptr : it->second.get();
}

HWND AbyssWebViewPlugin::ResolveView(int64_t view_id) {
  if (registrar_ == nullptr) return nullptr;
  auto view = registrar_->GetViewById(
      static_cast<flutter::FlutterViewId>(view_id));
  if (view) return view->GetNativeWindow();
  // The implicit view (0) is what the deprecated accessor answers, as a
  // fallback for engines that do not list it by id.
  if (view_id == 0) {
    if (flutter::FlutterView* implicit = registrar_->GetView()) {
      return implicit->GetNativeWindow();
    }
  }
  return nullptr;
}

void AbyssWebViewPlugin::Detach(Tab* tab) {
  if (tab == nullptr) return;
  tab->visible = false;
  tab->view_id = -1;
  if (tab->controller && tab->window != nullptr) {
    // Back to its own host first, so the hide never depends on whatever view
    // the tab was parented to — which may already be gone.
    tab->controller->put_ParentWindow(tab->window);
    tab->controller->put_IsVisible(FALSE);
  }
}

void AbyssWebViewPlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call, Result result) {
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  const flutter::EncodableMap empty;
  const auto& values = args == nullptr ? empty : *args;
  const std::string& method = call.method_name();
  if (method == "initialize") return Initialize(values, std::move(result));
  if (method == "createTab") return CreateTab(values, std::move(result));
  const int32_t id = GetInt(values, "tabId", 0);
  Tab* tab = FindTab(id);
  if (tab == nullptr) {
    result->Error("tab", "The embedded browser tab does not exist.");
    return;
  }
  if (method == "closeTab") return CloseTab(id, std::move(result));
  if (method == "setViewportBounds") {
    SetViewportBounds(tab, values, std::move(result));
  } else if (method == "navigate") {
    const std::wstring url = Utf8ToWide(GetString(values, "url"));
    if (!IsWebUrl(url)) {
      result->Error("url", "Only http, https and about:blank are supported.");
    } else if (tab->web_view) {
      tab->web_view->Navigate(url.c_str());
      result->Success();
    } else {
      result->Error("tab", "The web view is not ready.");
    }
  } else if (method == "goBack") {
    if (tab->web_view) tab->web_view->GoBack();
    result->Success();
  } else if (method == "goForward") {
    if (tab->web_view) tab->web_view->GoForward();
    result->Success();
  } else if (method == "reload") {
    if (tab->web_view) tab->web_view->Reload();
    result->Success();
  } else if (method == "stop") {
    if (tab->web_view) tab->web_view->Stop();
    result->Success();
  } else if (method == "callCdp") {
    CompleteCdp(tab, GetString(values, "method"), GetString(values, "paramsJson"),
                std::move(result));
  } else if (method == "subscribeCdpEvent") {
    const auto event = GetString(values, "eventName");
    if (tab->subscriptions.count(event) != 0) {
      result->Success();
      return;
    }
    Subscription subscription;
    if (FAILED(tab->web_view->GetDevToolsProtocolEventReceiver(
            Utf8ToWide(event).c_str(), &subscription.receiver)) ||
        !subscription.receiver ||
        FAILED(subscription.receiver->add_DevToolsProtocolEventReceived(
            Callback<ICoreWebView2DevToolsProtocolEventReceivedEventHandler>(
                [this, alive = alive_, id, event](
                    ICoreWebView2*,
                    ICoreWebView2DevToolsProtocolEventReceivedEventArgs* args)
                    -> HRESULT {
                  if (!*alive) return S_OK;
                  auto* current = FindTab(id);
                  LPWSTR params = nullptr;
                  if (current && args && SUCCEEDED(
                          args->get_ParameterObjectAsJson(&params))) {
                    EmitEvent(current, event, WideToUtf8(params));
                  }
                  CoTaskMemFree(params);
                  return S_OK;
                }).Get(), &subscription.token))) {
      // The baseline load waiter can still use WebView2's navigation event.
      if (event != "Page.loadEventFired" &&
          event != "Page.domContentEventFired" &&
          event != "Page.frameNavigated") {
        result->Error("cdp", "The DevTools event could not be subscribed.");
        return;
      }
      subscription.receiver.Reset();
    }
    tab->subscriptions.emplace(event, std::move(subscription));
    result->Success();
  } else if (method == "unsubscribeCdpEvent") {
    auto subscription = tab->subscriptions.find(GetString(values, "eventName"));
    if (subscription != tab->subscriptions.end()) {
      auto& entry = subscription->second;
      if (entry.receiver) entry.receiver->remove_DevToolsProtocolEventReceived(entry.token);
      tab->subscriptions.erase(subscription);
    }
    result->Success();
  } else {
    result->NotImplemented();
  }
}

void AbyssWebViewPlugin::Initialize(const flutter::EncodableMap& args,
                                    Result result) {
  if (initialized_) {
    flutter::EncodableMap response;
    response[flutter::EncodableValue("ok")] =
        flutter::EncodableValue(runtime_available_ && environment_ != nullptr);
    result->Success(flutter::EncodableValue(std::move(response)));
    return;
  }
  initialized_ = true;
  LPWSTR available_version = nullptr;
  runtime_available_ = SUCCEEDED(GetAvailableCoreWebView2BrowserVersionString(
      nullptr, &available_version));
  CoTaskMemFree(available_version);
  if (!runtime_available_) {
    flutter::EncodableMap response;
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(false);
    response[flutter::EncodableValue("error")] =
        flutter::EncodableValue("WebView2 Runtime is not installed.");
    result->Success(flutter::EncodableValue(std::move(response)));
    return;
  }
  const std::wstring user_data = Utf8ToWide(GetString(args, "userDataDir"));
  if (user_data.empty()) {
    result->Error("path", "The user data folder was not given.");
    return;
  }
  const auto alive = alive_;
  auto shared_result =
      std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
          std::move(result));
  const HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(
      nullptr, user_data.c_str(), nullptr,
      Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
          [this, alive, shared_result](
              HRESULT error,
              ICoreWebView2Environment* environment) -> HRESULT {
            if (!*alive) return S_OK;
            if (FAILED(error) || environment == nullptr) {
              shared_result->Error("webview2",
                                   "WebView2 environment creation failed.");
              return S_OK;
            }
            environment_ = environment;
            LPWSTR version = nullptr;
            if (SUCCEEDED(GetAvailableCoreWebView2BrowserVersionString(
                    nullptr, &version))) {
              flutter::EncodableMap response;
              response[flutter::EncodableValue("ok")] =
                  flutter::EncodableValue(true);
              response[flutter::EncodableValue("runtimeVersion")] =
                  flutter::EncodableValue(WideToUtf8(version));
              CoTaskMemFree(version);
              shared_result->Success(
                  flutter::EncodableValue(std::move(response)));
            } else {
              flutter::EncodableMap response;
              response[flutter::EncodableValue("ok")] =
                  flutter::EncodableValue(true);
              shared_result->Success(
                  flutter::EncodableValue(std::move(response)));
            }
            return S_OK;
          }).Get());
  if (FAILED(hr)) {
    shared_result->Error("webview2", "WebView2 Runtime is not installed.");
  }
}

void AbyssWebViewPlugin::CreateTab(const flutter::EncodableMap& args,
                                   Result result) {
  if (!environment_) {
    result->Error("webview2", "The WebView2 environment is not initialized.");
    return;
  }
  auto tab = std::make_unique<Tab>();
  tab->id = next_tab_id_++;
  tab->width = std::max(1, GetInt(args, "width", 1280));
  tab->height = std::max(1, GetInt(args, "height", 800));
  tab->scale = std::max(0.1, GetDouble(args, "scale", 1));
  tab->url = Utf8ToWide(GetString(args, "url"));
  if (tab->url.empty()) tab->url = L"about:blank";
  if (!IsWebUrl(tab->url)) {
    result->Error("url", "Only http, https and about:blank are supported.");
    return;
  }
  if (!CreateHostWindow(tab.get())) {
    result->Error("window", "The WebView host window could not be created.");
    return;
  }
  Tab* raw = tab.get();
  const auto alive = alive_;
  const std::wstring url = tab->url;
  auto shared_result =
      std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
          std::move(result));
  const HRESULT hr = environment_->CreateCoreWebView2Controller(
      raw->window,
      Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
          [this, alive, raw, url, shared_result](
              HRESULT error, ICoreWebView2Controller* controller) -> HRESULT {
            if (!*alive) return S_OK;
            if (FAILED(error) || controller == nullptr) {
              const int32_t id = raw->id;
              CloseTab(id, nullptr);
              shared_result->Error("webview2",
                                   "The WebView2 controller could not be created.");
              return S_OK;
            }
            raw->controller = controller;
            if (FAILED(raw->controller->get_CoreWebView2(&raw->web_view)) ||
                !raw->web_view) {
              const int32_t id = raw->id;
              CloseTab(id, nullptr);
              shared_result->Error("webview2", "The WebView2 could not be reached.");
              return S_OK;
            }
            raw->web_view->add_NavigationStarting(
                Callback<ICoreWebView2NavigationStartingEventHandler>(
                    [this, raw](ICoreWebView2*,
                                ICoreWebView2NavigationStartingEventArgs*)
                        -> HRESULT {
                      raw->loading = true;
                      EmitState(raw);
                      return S_OK;
                    }).Get(),
                nullptr);
            raw->web_view->add_NavigationCompleted(
                Callback<ICoreWebView2NavigationCompletedEventHandler>(
                    [this, raw](ICoreWebView2*,
                                ICoreWebView2NavigationCompletedEventArgs*)
                        -> HRESULT {
                      raw->loading = false;
                      BOOL can_go_back = FALSE;
                      BOOL can_go_forward = FALSE;
                      raw->web_view->get_CanGoBack(&can_go_back);
                      raw->web_view->get_CanGoForward(&can_go_forward);
                      raw->can_go_back = can_go_back != FALSE;
                      raw->can_go_forward = can_go_forward != FALSE;
                      EmitState(raw);
                      return S_OK;
                    }).Get(),
                nullptr);
            raw->web_view->add_SourceChanged(
                Callback<ICoreWebView2SourceChangedEventHandler>(
                    [this, raw](ICoreWebView2*,
                                ICoreWebView2SourceChangedEventArgs*)
                        -> HRESULT {
                      LPWSTR value = nullptr;
                      if (SUCCEEDED(raw->web_view->get_Source(&value))) {
                        raw->url = value;
                        CoTaskMemFree(value);
                      }
                      EmitState(raw);
                      return S_OK;
                    }).Get(),
                nullptr);
            raw->web_view->add_DocumentTitleChanged(
                Callback<ICoreWebView2DocumentTitleChangedEventHandler>(
                    [this, raw](ICoreWebView2*, IUnknown*) -> HRESULT {
                      LPWSTR value = nullptr;
                      if (SUCCEEDED(
                              raw->web_view->get_DocumentTitle(&value))) {
                        raw->title = value;
                        CoTaskMemFree(value);
                      }
                      EmitState(raw);
                      return S_OK;
                    }).Get(),
                nullptr);
            raw->web_view->add_NewWindowRequested(
                Callback<ICoreWebView2NewWindowRequestedEventHandler>(
                    [this, raw](ICoreWebView2*,
                                ICoreWebView2NewWindowRequestedEventArgs* args)
                        -> HRESULT {
                      LPWSTR uri = nullptr;
                      args->put_Handled(TRUE);
                      if (SUCCEEDED(args->get_Uri(&uri)) && uri != nullptr) {
                        if (IsWebUrl(uri)) {
                          if (channel_ != nullptr) {
                            flutter::EncodableMap message;
                            message[flutter::EncodableValue("sourceTabId")] =
                                flutter::EncodableValue(raw->id);
                            message[flutter::EncodableValue("url")] =
                                flutter::EncodableValue(WideToUtf8(uri));
                            channel_->InvokeMethod(
                                "onNewWindowRequested",
                                std::make_unique<flutter::EncodableValue>(
                                    std::move(message)));
                          }
                        } else {
                          const std::wstring external = uri;
                          const HINSTANCE started = ShellExecuteW(
                              nullptr, L"open", external.c_str(), nullptr,
                              nullptr, SW_SHOWNORMAL);
                          if (reinterpret_cast<INT_PTR>(started) <= 32) {
                            DiscardCdpResult(raw->web_view.Get(), L"Runtime.evaluate",
                                             L"window.console && console.warn("
                                             L"'Abyss could not open this link "
                                             L"outside the browser.')");
                          }
                        }
                        CoTaskMemFree(uri);
                      }
                      return S_OK;
                    }).Get(),
                nullptr);
            // Hidden until the panel says where to show it (setViewportBounds):
            // the page still loads, and CDP works while hidden.
            Microsoft::WRL::ComPtr<ICoreWebView2Controller3> controller3;
            if (SUCCEEDED(raw->controller.As(&controller3)) && controller3) {
              controller3->put_BoundsMode(
                  COREWEBVIEW2_BOUNDS_MODE_USE_RAW_PIXELS);
              controller3->put_RasterizationScale(raw->scale);
            }
            const int pixel_width =
                std::max(1, static_cast<int>(raw->width * raw->scale));
            const int pixel_height =
                std::max(1, static_cast<int>(raw->height * raw->scale));
            raw->controller->put_Bounds(RECT{0, 0, pixel_width, pixel_height});
            raw->controller->put_IsVisible(FALSE);
            raw->web_view->Navigate(url.c_str());
            flutter::EncodableMap response;
            response[flutter::EncodableValue("tabId")] =
                flutter::EncodableValue(raw->id);
            // No texture: the page is drawn as WebView2's own child window.
            response[flutter::EncodableValue("textureId")] =
                flutter::EncodableValue(static_cast<int32_t>(-1));
            response[flutter::EncodableValue("url")] =
                flutter::EncodableValue(WideToUtf8(raw->url));
            response[flutter::EncodableValue("title")] =
                flutter::EncodableValue("");
            shared_result->Success(
                flutter::EncodableValue(std::move(response)));
            return S_OK;
          }).Get());
  if (FAILED(hr)) {
    DestroyHostWindow(raw);
    shared_result->Error("webview2",
                         "The WebView2 controller could not be created.");
    return;
  }
  tabs_.emplace(raw->id, std::move(tab));
}

void AbyssWebViewPlugin::CloseTab(int32_t id, Result result) {
  auto it = tabs_.find(id);
  if (it != tabs_.end()) {
    if (it->second->controller) it->second->controller->Close();
    DestroyHostWindow(it->second.get());
    tabs_.erase(it);
  }
  if (result) result->Success();
}

void AbyssWebViewPlugin::SetViewportBounds(Tab* tab,
                                           const flutter::EncodableMap& args,
                                           Result result) {
  if (!GetBool(args, "visible")) {
    // Hiding never needs the Flutter view: the tab goes back to its own host.
    Detach(tab);
    result->Success();
    return;
  }
  const int64_t view_id = GetInt64(args, "viewId", 0);
  const HWND view = ResolveView(view_id);
  if (view == nullptr) {
    result->Error("view", "The Flutter view does not exist.");
    return;
  }
  tab->x = Pixels(GetDouble(args, "x", 0));
  tab->y = Pixels(GetDouble(args, "y", 0));
  tab->width = std::max(1, static_cast<int>(Pixels(
      GetDouble(args, "width", tab->width))));
  tab->height = std::max(1, static_cast<int>(Pixels(
      GetDouble(args, "height", tab->height))));
  tab->scale = std::max(0.1, GetDouble(args, "scale", tab->scale));
  if (tab->controller) {
    tab->controller->put_ParentWindow(view);
    Microsoft::WRL::ComPtr<ICoreWebView2Controller3> controller3;
    if (SUCCEEDED(tab->controller.As(&controller3)) && controller3) {
      controller3->put_BoundsMode(COREWEBVIEW2_BOUNDS_MODE_USE_RAW_PIXELS);
      controller3->put_RasterizationScale(tab->scale);
    }
    tab->controller->put_Bounds(
        RECT{tab->x, tab->y, tab->x + tab->width, tab->y + tab->height});
    tab->controller->put_IsVisible(TRUE);
  }
  tab->view_id = view_id;
  tab->visible = true;
  result->Success();
}

void AbyssWebViewPlugin::EmitState(Tab* tab) {
  if (messenger_ == nullptr || channel_ == nullptr || tab == nullptr) return;
  flutter::EncodableMap args;
  args[flutter::EncodableValue("tabId")] = flutter::EncodableValue(tab->id);
  args[flutter::EncodableValue("url")] =
      flutter::EncodableValue(WideToUtf8(tab->url));
  args[flutter::EncodableValue("title")] =
      flutter::EncodableValue(WideToUtf8(tab->title));
  args[flutter::EncodableValue("loading")] =
      flutter::EncodableValue(tab->loading);
  args[flutter::EncodableValue("canGoBack")] =
      flutter::EncodableValue(tab->can_go_back);
  args[flutter::EncodableValue("canGoForward")] =
      flutter::EncodableValue(tab->can_go_forward);
  channel_->InvokeMethod(
      "onTabStateChanged",
      std::make_unique<flutter::EncodableValue>(std::move(args)));
}

void AbyssWebViewPlugin::EmitEvent(Tab* tab, const std::string& method,
                                   const std::string& params) {
  if (messenger_ == nullptr || channel_ == nullptr || tab == nullptr) return;
  flutter::EncodableMap args;
  args[flutter::EncodableValue("tabId")] = flutter::EncodableValue(tab->id);
  args[flutter::EncodableValue("method")] = flutter::EncodableValue(method);
  args[flutter::EncodableValue("paramsJson")] = flutter::EncodableValue(params);
  channel_->InvokeMethod(
      "onCdpEvent",
      std::make_unique<flutter::EncodableValue>(std::move(args)));
}

void AbyssWebViewPlugin::CompleteCdp(Tab* tab, const std::string& method,
                                     const std::string& params,
                                     Result result) {
  if (!tab->web_view) {
    result->Error("tab", "The web view is not ready.");
    return;
  }
  const auto alive = alive_;
  auto shared_result =
      std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
          std::move(result));
  const std::wstring wide_method = Utf8ToWide(method);
  const std::wstring wide_params = Utf8ToWide(params.empty() ? "{}" : params);
  const HRESULT hr = tab->web_view->CallDevToolsProtocolMethod(
      wide_method.c_str(), wide_params.c_str(),
      Callback<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler>(
          [alive, shared_result](HRESULT error, LPCWSTR value) -> HRESULT {
            if (!*alive) return S_OK;
            if (FAILED(error)) {
              shared_result->Error("cdp",
                                   "The DevTools Protocol method failed.");
            } else {
              shared_result->Success(
                  flutter::EncodableValue(WideToUtf8(value)));
            }
            return S_OK;
          }).Get());
  if (FAILED(hr)) {
    shared_result->Error("cdp",
                         "The DevTools Protocol method failed to start.");
  }
}

}  // namespace abyss_webview
