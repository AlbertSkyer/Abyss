# Abyss 内置 WebView2 浏览器面板与 Agent CDP 接通设计方案

> 适用范围：Abyss Windows x64（`APP_EDITION=Abyss`，分支 `edition/abyss`）  
> 目标：在 Abyss 窗口内提供基于 Edge WebView2 的独立浏览器 Dock 面板，并通过 Chrome DevTools Protocol (CDP) 无缝接入 `BrowserBridge`，让 Claude Code 与 Antigravity ACP 直接操控内置网页，不再与用户日常 Chrome/Edge 抢焦点、抢标签页。

---

## 一、总体架构

```mermaid
flowchart LR
  Agent["Agent (Claude / ACP)"] -->|"mcp__baocode__browser_*"| Tools["BrowserTools"]
  Tools -->|"active connection"| Bridge["BrowserBridge"]
  Bridge -->|"外部浏览器 (Socket)"| Ext["Chrome / Edge 扩展"]
  Bridge -->|"内置浏览器 (进程内)"| Embedded["EmbeddedBrowserConnection"]
  Embedded <-->|"MethodChannel + CDP"| Plugin["packages/abyss_webview (Windows C++)"]
  Plugin -->|"ICoreWebView2CompositionController"| WV2["Edge WebView2 Runtime"]
  Plugin -->|"DXGI Texture"| UI["BrowserDockPanel (Dock 面板)"]
```

核心设计原则：
1. **复用全部现有浏览器 MCP 工具**：不重写一套 `browser_*` 工具，而是把内置 WebView2 封装为 `BrowserBridge` 里的一个 `BrowserConnection` 实现（`EmbeddedBrowserConnection`），零成本复用 `browser_open`、`browser_tabs`、`browser_snapshot`、`browser_screenshot`、`browser_click`、`browser_type`、`browser_scroll`、`browser_press`、`browser_inspect` 等现有工具。
2. **完全隔离**：WebView2 用户数据目录独立存放在 `%APPDATA%\abyss\webview\`，与系统 Edge 及原版 BaoCode 完全隔离；所有更改限定在 Abyss 路径下，不影响非 Abyss（BaoCode）构建及 macOS/Linux 编译。
3. **纹理渲染防遮挡**：使用 `ICoreWebView2CompositionController` + Flutter `TextureRegistrar`（DXGI / PixelBuffer Texture），确保 Dock 拖拽遮罩、右键菜单、下拉菜单和弹窗不会被原生子 HWND 盖住。

---

## 二、模块详细设计

### 2.1 本地 Windows 插件：`packages/abyss_webview`

- **目录结构**：
  - `packages/abyss_webview/pubspec.yaml`（注册 Windows Flutter 插件，Dart 层提供跨平台接口，非 Windows 返回 `supported = false`）
  - `packages/abyss_webview/lib/abyss_webview.dart`（`AbyssWebViewController`、`AbyssWebViewTab`、`AbyssWebViewTexture`、`AbyssWebViewPlatform`）
  - `packages/abyss_webview/windows/CMakeLists.txt`（拉取/引用固定版本 `Microsoft.Web.WebView2` NuGet 包并静态链接 `WebView2LoaderStatic.lib`，避免额外部署 Loader DLL）
  - `packages/abyss_webview/windows/abyss_webview_plugin.{h,cpp}`（插件注册、环境单例、标签页管理、Texture 渲染、输入转发、CDP 桥接）
- **环境与隔离**：
  - 单例 `ICoreWebView2Environment`，用户数据目录由 Dart 层传入（`p.join(DataDirectory.current.path, 'webview')`，即 `%APPDATA%\abyss\webview`）。
  - 所有新建标签页共享同一 `ICoreWebView2Environment`（共享 Cookie/登录态与缓存，重启持久保留）。
- **渲染与输入**：
  - 使用 `ICoreWebView2CompositionController` 创建无窗口 WebView，通过 Visual / D3D11 / DXGI Surface 或离屏捕获输出到 Flutter `TextureRegistrar`（`FlutterDesktopGpuSurfaceDescriptor` 或 `FlutterDesktopPixelBuffer`）。
  - 优先采用 DirectComposition / D3D11 纹理（低 CPU、高帧率）；若环境不支持 GPU surface，安全回退到 PixelBuffer。
  - 将 Flutter 侧指针事件（按下、抬起、移动、悬停、滚轮、右键）、键盘事件（含基本功能键/快捷键）与焦点状态转发至 WebView2；尺寸或 DPR 变化时同步更新 `Bounds` 与 `RasterizationScale`。
  - 拦截 `NewWindowRequested`：不在系统默认浏览器弹窗，改为通过回调通知 Dart 层在内置浏览器中新建标签页。
- **MethodChannel 协议（`dev.abyss.webview`）**：
  - Dart → Native：
    - `initialize({userDataDir})` -> `{ok, runtimeVersion}`
    - `createTab({url, width, height, scale})` -> `{tabId, textureId}`
    - `closeTab({tabId})` -> `void`
    - `resize({tabId, width, height, scale})` -> `void`
    - `navigate({tabId, url})` -> `void`
    - `goBack({tabId})` / `goForward({tabId})` / `reload({tabId})` / `stop({tabId})`
    - `setFocus({tabId, focused})`
    - `sendPointerEvent({tabId, kind, x, y, buttons, deltaX, deltaY})`
    - `sendKeyEvent({tabId, type, vk, scanCode, text, modifiers})`
    - `callCdp({tabId, method, paramsJson})` -> `String`（JSON 结果）
    - `subscribeCdpEvent({tabId, eventName})` / `unsubscribeCdpEvent({tabId, eventName})`
  - Native → Dart：
    - `onTabStateChanged({tabId, url, title, loading, canGoBack, canGoForward})`
    - `onNewWindowRequested({sourceTabId, url})`
    - `onCdpEvent({tabId, method, paramsJson})`

### 2.2 `BrowserBridge` 接入：`EmbeddedBrowserConnection`

- **改造文件**：
  - `lib/browser/browser_bridge.dart`
  - `lib/browser/embedded_browser.dart`（新建：管理内置标签页状态、对外暴露 `EmbeddedBrowserConnection` 与 UI 监听）
  - `lib/browser/browser_tools.dart`（确认 `_browser()` 逻辑兼容内置连接，不破坏外部扩展）
- **接口抽象**：
  - 保持现有 `BrowserConnection` 公开 API 不变（`request`、`cdp`、`call`、`subscribe`、`configure`、`displayName`、`executable`、`compatible`、`can`），允许通过受保护构造函数或接口基类派生 `EmbeddedBrowserConnection`。
  - `BrowserBridge` 增加注册/注销进程内连接的方法（如 `registerEmbedded(BrowserConnection)` / `unregisterEmbedded(BrowserConnection)`），将其纳入 `browsers`、`active`、`chosen` 与 `used` 判定。
- **`EmbeddedBrowserConnection` 行为映射**：
  - `executable`: `'abyss-embedded-browser'`，`displayName`: `'Abyss 内置浏览器'`，`protocol`: `BrowserBridge.protocol`，`compatible`: `true`。
  - `capabilities`: 一期声明基础 CDP 能力（不声明 `cdp.session` 与 `call`）。
  - `request('tabs.list')`: 返回当前内置浏览器全部打开标签页 `[{id, url, title, active}]`；若尚无标签页则返回 `[]`。
  - `request('tabs.create', {'url': ...})`: 通过 `EmbeddedBrowserService` 新建内置标签页（默认尺寸如 `1280x800`，若面板已挂载则用面板当前尺寸），返回 `{id, url, title, active: true}`，并通知工作台在需要时显示或高亮 `'browser'` Dock 面板。
  - `cdp(tabId, method, params, timeout)`: 转发到 `abyss_webview` 的 `callCdp`，解析返回 JSON。
  - CDP 事件转发：订阅 `Page.loadEventFired`、`Page.frameNavigated`、`Page.domContentEventFired` 等，转成 `BrowserEvent(this, 'cdp', {'tabId': tabId, 'method': method, 'params': params})` 推入 `BrowserBridge._events`，满足 `BrowserTools._loading` 等待页面加载完成的逻辑。
- **工具自动可用与首选优先级**：
  - Abyss Windows 启动 `BrowserTools.start()` 时，若 WebView2 运行时可用，自动初始化并注册 `EmbeddedBrowserConnection`，使 `BrowserBridge.used` 为 `true`（即使未安装 Chrome 扩展，Claude Code / Antigravity ACP 启动时也能直接获得 `mcp__baocode__browser_*` 工具）。
  - 优先级：遵循 `Settings → Browser` 的 `preferred` 配置；若用户未显式指定外部浏览器，Abyss 下默认优先使用 `EmbeddedBrowserConnection`（有外部扩展时可在设置页一键切回外部 Chrome/Edge）。

### 2.3 Dock 浏览器面板 UI

- **改造文件**：
  - `lib/workspace/dock_layout.dart`（在 `dockDefaultPanelIds` 或 Abyss 可用面板中注册 `'browser'`）
  - `lib/workbench.dart`（在 `_dockTitle`、`_buildDockPanel`、`_dockWindowItems` 中接入 `'browser'` 面板）
  - `lib/browser/browser_dock_panel.dart`（新建：内置浏览器 Dock 面板组件）
  - `lib/l10n/app_en.arb`、`lib/l10n/app_zh.arb` 及生成的本地化文件
- **界面构成**：
  - **顶部标签栏**：横向标签列表（站点标题 + 加载指示 + 关闭按钮 + `+` 新建标签页）；当 Agent 正在操作某标签页时显示活跃指示点。
  - **地址工具栏**：后退、前进、刷新/停止、地址输入框（回车导航，无 scheme 时自动补 `https://`）、“在系统浏览器中打开”按钮。
  - **视口内容区**：挂载 `Texture(textureId: tab.textureId)`，包裹 `LayoutBuilder` 监听尺寸与 `devicePixelRatio` 同步 `resize`，包裹 `Listener` + `Focus` 转发鼠标/滚轮/键盘事件。
  - **空态与降级态**：未打开任何标签时显示“新建标签页”引导按钮；若本机缺少 WebView2 Runtime，显示清晰的友好提示与官方下载指引，不崩溃、不影响外部 Chrome 扩展。

---

## 三、分期实施与验收门槛

### Phase 1（本次执行范围 — 核心闭环）
1. 实现 `packages/abyss_webview`（Windows WebView2 Texture 渲染 + 输入转发 + `callCdp` + 基础页面事件 + 非 Windows stub）。
2. 在 `lib/browser/browser_bridge.dart` 与 `lib/browser/embedded_browser.dart` 实现 `EmbeddedBrowserConnection` 并接入 `BrowserBridge` 与 `BrowserTools`。
3. 实现 Dock `'browser'` 面板 UI（多标签 + 地址栏 + 导航控制 + 视口渲染）并接入 `lib/workbench.dart` 和 l10n。
4. 补齐单元测试与回归测试：
   - `EmbeddedBrowserConnection` 协议映射（`tabs.list` / `tabs.create` / `cdp` / `Page.loadEventFired` 事件流）与 `BrowserBridge` 选择优先级测试。
   - `BrowserDockPanel` widget 测试（多标签切换/关闭/地址栏导航/空态）。
   - 已有 `test/browser/` 与 `test/workspace/` 测试不回归。
5. 静态分析（`dart analyze --fatal-infos` 0 issues）+ Windows Release 编译（`dart run tool/build_windows.dart --abyss --build-only`）通过隔离身份校验。
6. 真机 GUI 验收（启动新版 `Abyss.exe`）：
   - 打开 `'browser'` Dock 面板，手动访问网页、切多标签、验证滚轮/点击/输入正常、菜单不被遮挡。
   - 用 ACP / Claude 会话调用 `browser_open` / `browser_snapshot` / `browser_screenshot` / `browser_click` 操作内置页面，确认不触碰系统 Chrome。

### Phase 2（后续迭代）
- 补全 CDP 事件订阅（`Runtime.consoleAPICalled`、`Network.*`），完整打通 `browser_history` 与 `browser_intercept`。
- `Settings → Browser` 页面展示内置浏览器状态、首选浏览器切换与一键清理 WebView 缓存/Cookie。
- 中文 IME 候选窗定位与多屏不同 DPI 切换细节打磨。
