# Abyss 2.0.2 — Antigravity ACP 独立预览

这是 Windows x64 的 Abyss 预发行版本，不是正式稳定版。外部 Claude Code CLI 仍为普通会话默认内核。ACP 预览不接入 Abyss 的常驻团队或统一审批。

## 启用与使用

1. 在独立测试 Windows 环境安装 Abyss，不要覆盖正式 Abyss 或选择 BaoCode 的安装目录。关闭或卸载预览前先备份 Abyss 会话数据。
2. 在「设置 → 模型」添加 Antigravity ACP 上游，阅读说明并启用独立预览。安装固定的 Google 官方 Antigravity CLI；仅在明确点击登录后由官方流程打开浏览器。预览不会复用 BaoCode 或系统 Antigravity 的登录。
3. 在新的本地桌面会话中选择预览模型。只支持文本；不会附带文件、图片或项目工具。重开已保存的预览会话会尝试续接官方原会话，失败会明确提示，不切换内核或另建对话。

## 已知限制

- 提示词要求 Antigravity 只对话、不调用工具或启动原生子代理，但它不是沙箱、强制执行规则或 Abyss 审批。官方运行时内部的工具和派工可能不经过 Abyss。独立配置目录也不隔离同一 Windows 账户能访问的资源；请勿用于敏感文件、真实账户密钥或生产项目。
- 不提供 Abyss 团队、SSH、Bot、Link 手机发送、临时聊天、会话分叉、附件或辅助模型调用。
- 如下载页只提供本地候选而没有已验证的 GitHub 预发行链接，说明安装版验收仍未完成。不要把候选当正式升级包。

## 文件与校验

预发行附件为 Windows x64 安装器、同次构建生成的独立浏览器扩展 ZIP、本安装说明及 SHA-256 清单。下载后可在终端执行 `sha256sum -c SHA256SUMS.txt`，或用 PowerShell `Get-FileHash -Algorithm SHA256` 对照。扩展解压后可在 Chrome/Edge 的扩展管理页以开发者模式加载；独立于 BaoCode 的扩展。
