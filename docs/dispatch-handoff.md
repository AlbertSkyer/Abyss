# Dispatch 任务交接文档（2026-12-10）

> 供新会话直接接手继续推进。Dispatch V1 全部四个阶段、上游凭据接线（`9042d001`）以及实机验收暴露的 2 处细节修复（同仓未交付工单占位保护、调用统计 `dispatch:<taskId>` 显示截断）均已合入主工作区 `D:\AIStudio\Abyss`（分支 `edition/abyss`）并推送远端。

---

## 1. 背景与核心目标

为 Abyss 打造 **「1 个居中轻量主控（Router）+ 后台短生命周期 Worker 自动排队接棒 + 集中 Diff 验收 + 费用/缓存可观测」** 的工单调度工作流，解决上下文膨胀烧钱、多窗口切换成本高、同仓库并发改撞及人肉盯梢问题。

权威设计与实证文档（均在主工作区）：
- 布局设计：`docs/dispatch-layout-preset.md`（三栏居中版：左 24% `dispatch`/`stash`/`agents` → 中 47% `main-chat` 居中 → 右上 `changes` + 右下 `usage`/`team`）
- 队列与流水线设计：`docs/dispatch-queue-design.md`（两层状态模型、纵向任务卡片流、唯一主按钮推进、打回修改回路、1 秒确认受锁提交推送、**Task Spec 任务约束文档与软/硬文件越界拦截**）
- 上线门槛前置验证报告：`docs/dispatch-queue-spike-report.md`
- Windows Job Object 进程树退出专项报告：`docs/dispatch-job-object-spike-report.md`

---

## 2. 已完成里程碑（`edition/abyss`）

1. **三栏布局、队列内核、Task Spec 与 Windows Job Object（`7a41ff0c`）**
   - 注册 `'dispatch'` 停靠面板并升级三栏居中布局，接入工作台与独立浮窗转移。
   - 落地 `DispatchStage` × `DispatchRunState` 双层模型、`DispatchTaskSpec`（软/硬约束越界核对）、同仓 FIFO / 异仓并发调度、基于 NTFS 文件 ID 的 `RepoIdentity` 资源锁、`CommitPushExecutor` 受锁提交推送及 `WindowsJobProcess` 不可脱离 Job Object 进程树管控。
   - 清理全部 7 个阶段性 `Abyss-feat-dispatch-*` 临时 worktree。
2. **上线门槛 A：跨进程 SQLite 持久化（`d080803a`）**
   - 落地 `lib/dispatch/sqlite_dispatch_store.dart`（WAL、`synchronous=FULL`、`BEGIN IMMEDIATE` 短事务与崩溃对账），补齐双进程争抢与重启恢复测试。
   - 在 `tool/build_windows.dart` 增加 Windows Release 产物自带 `sqlite3.dll` 校验。
3. **上线门槛 C：Claude Code CLI 受管 Worker（`0c0155fa`）**
   - 落地 `lib/dispatch/claude_worker_adapter.dart`，接入 `WindowsJobProcess` 管控整树退出与宿主机崩溃回收。
4. **真实入口、真实调度与受锁 Git 接通（`c009de8e`）**
   - 落地 `lib/dispatch/dispatch_controller.dart` 与 `lib/dispatch/dispatch_workbench_panel.dart`，在工作台与 Stash 接入「新建工单 / 加入执行队列…」显式确认入口并切入真实 SQLite + 受锁 Git 执行。
5. **真机验收发现的窄窗 UI 缺陷修复（`9ab50765`）**
   - 修复 1100×650 三栏窄窗下右侧「变更」面板顶部筛选栏（`所有分支`/`路径`/`用户`/`日期`）裁切问题（`lib/ide/git/ide_git_log_view.dart` 紧凑模式改为 `Wrap` 自动换行并补齐 `test/chat/side_panel/side_panel_test.dart` 窄窗回归单测）。
   - 核实测试期间观察到的 `WM_CLOSE` 窗口隐藏后进程驻留现象：查验 `windows/runner/attention.cpp` 确认为托盘启用时的预期行为（`SW_HIDE` 隐藏至托盘，#1107），非退出泄漏。
6. **Dispatch Worker 接入 Abyss 模型上游与用量统计（`9042d001`）**
   - `lib/dispatch/dispatch_controller.dart` 优先从 `ModelProviders.current` 解析默认/首个已连接可用自定义模型上游，走 `providerLaunchEnvironment` + 本地 `ModelProxy` 并按 `dispatch:<taskId>` 归集 `UsageLedger`；无自定义上游时平滑回退 `Platform.environment`。
   - `lib/dispatch/claude_worker_adapter.dart` 扩展安全环境变量白名单（含 `NO_PROXY`/`no_proxy`、`UsageHeaders.gatewayHintsVariable` 与云开关清零校验），保持空白 `CLAUDE_CONFIG_DIR` 与 Job Object 进程树隔离。
7. **同仓工作区占位保护与调用统计工单标签修复（本次提交）**
   - `lib/dispatch/dispatch_scheduler.dart` 将“工单级工作区占位”与“尝试级 attempt lease”解耦：同仓库前单在 `implement` → `humanReview` → 打回重做 → `commitPush` 期间独占工作区，后单保持排队并显示「等待『前单标题』释放仓库」；前单交付（`delivered`）或显式「取消工单」（`cancelled`）后自动唤醒后单接棒，异仓仍可并发。
   - `lib/usage/ui/usage_dashboard.dart` 保留 `dispatch:<taskId>` 完整显示，修复「设置 → 调用统计 → 对话」下拉框将不同工单截断为相同 `dispatch` 的问题。

---

## 3. 验证状态与未验证边界

### 已通过（定向测试与静态分析）
- Dispatch 套件定向测试：`test/dispatch/`、`test/workspace/chat_dock_test.dart`、`test/workspace/dock_layout_test.dart`、`test/window/dock_panels_transfer_test.dart`（含 `dispatch_controller_test.dart` + `dispatch_panel_view_test.dart` 18/18、`commit_push_executor_test.dart` 14/14）全部通过。
- 窄窗变更栏修复：`flutter analyze --no-pub lib/ide/git/ide_git_log_view.dart test/chat/side_panel/side_panel_test.dart` → **0 issues**；新增回归测试 `the narrow docked changes page shows all filter buttons` 与 `test/ide/git/log_details_layout_test.dart` 全部通过。

### 已通过（Windows Release 实机 GUI 验收，留证于 `.smoke-artifacts/dispatch-e2e-verify-20261210/`）
- **Release 产物与隔离启动**：`abyss.exe`、`data/app.so`、`sqlite3.dll` 齐备，独立数据目录正常渲染无白屏/灰屏/崩溃（`01-startup.png`）。
- **2 处历史 GUI 缺陷回归**：空会话应用「工单调度」保留中栏占位槽，首个新建会话直接落入中栏（`06-dispatch-layout.png`、`12-first-session.png`）；「任务队列」拖出独立窗口再停靠回左栏后状态完整保留（`31-floating-queue.png`、`33-redocked.png`）。
- **真实入队、契约预览与 SQLite 重启恢复**：工作台真实入队、嵌套仓库拒绝、契约只读预览正常（`22-real-task.png`、`23-spec.png`）；重启新 PID 后任务、契约、历史与租约完整恢复且 `integrity_check=ok`（`38-restarted.png`）。
- **Worker 失败闭锁保护**：隔离环境拉起真实 Claude CLI 子进程返回退出码 1 后，正确闭锁为「状态未知 / 需人工核验」，未误标成功（`34-worker.png`、`35b-verify-dialog.png`）。
- **软/硬越界拦截、非空暂存区与受锁 Git 提交推送**（基于独立备份库预置的提交阶段夹具走真实 GUI、调度器与本地 bare remote）：软约束红框高亮越界且不默认勾选（`41-commit-confirm.png`）、硬约束禁选越界并锁死确认按钮（`44-strict-blocked.png`）、非空暂存区阻断保护（`45-dirty-index.png`）、软约束确认后仅提交范围内文件并推送至远端且释放租约（`47-delivered.png`）。

### 已通过（已安装版 `9042d001` 实机全链路验收，留证于 `.smoke-artifacts/dispatch-installed-e2e-20261210/`）
- **1100×650 窄窗右侧「变更」栏换行**：实机确认 `所有分支`、`路径`、`用户`、`日期` 自动排为三行、完整可读无裁切（`09-opened-project.png`、`B08-enqueue2.png`）。
- **真实 LLM Worker 执行与受锁 Git 交付**：通过 `9042d001` 上游接线真实调用 SkyLink `gpt-6.2-sol`（6 次调用全 HTTP 200），连续两张无害工单分别修改 `note1.txt` / `note2.txt` 并经 GUI 受锁提交推送至测试远端（`e7d0c994`、`46ea2ac5`），最终工作区干净、无残留 lease（`B34-task2-delivered.png`、`B35-git-verification.txt`）。
- **用量与缓存落账**：`设置 → 调用统计` 与只读账本完整记录两单调用：`dispatch:task-1` 3 次调用 8,217 token（缓存读 4,608）、`dispatch:task-2` 3 次调用 8,125 token（`B29-usage-calls-first.png`、`B20-usage-ledger.json`）。

### 实测发现项的处理状态与未验证边界
- **同仓未交付工单提前接棒**：**代码与定向单测已修复**（52 项定向测试全绿，0 issues）；尚未重打安装器做二次实机复核。
- **调用统计 `dispatch:<taskId>` 显示截断**：**代码与定向单测已修复**；尚未重打安装器做二次实机复核。
- **货币费用未验证**：测试模型 `gpt-6.2-sol` 未配置单价，费用列显示 `—`（非 0）。

---

## 4. 接下来的执行计划

1. **补齐 V1 最后一项真机闭环**
   - 使用用户独立授权的测试凭据（隔离目录，不碰原版 BaoCode），在增量构建的 Windows Release 中提交至少 2 张无害工单，验证「真实 CLI Worker 成功 → 无 Router 自动接棒 → `用量` 面板统计 → 受锁 Git 交付」，并顺手复核 1100×650 窄窗变更栏截图。
2. **V1 打包发版（待上述真机闭环通过后）**
   - 按 `CLAUDE.md` 规范发布 GitHub Release：同时上传 Windows 安装器、独立 Abyss 浏览器扩展 ZIP、安装说明与 `SHA256SUMS`，并核验远端二进制大小与 SHA-256。
3. **V2 后续扩展**
   - 自动 `AI 审查` 阶段。
   - 每任务独立 Git worktree 隔离（解除同仓并发写冲突）。

---

## 5. 环境与操作红线（新会话必读）

- **Flutter SDK**：`D:\SDKCollection\flutter\bin\flutter.bat`（未在默认 PATH 中）。
- **协作委派**：复杂开发优先通过 BaoCode 协作会话委派给已配置的 GPT（`@provider/gpt-6.2-sol` / `@provider/gpt-6.1-sol`）或 DeepSeek（`@provider-2/deepseek-flash`）。
- **worktree 测试依赖**：新建 worktree 首次跑测试若缺 `bao_iroh` 原生资产，直接从主检出复制 `D:\AIStudio\Abyss\packages\bao_iroh\build\prebuilt\x86_64-pc-windows-msvc\`（已 gitignore）。
- **进程与配置红线**：严禁关闭或操作运行中的旧 Abyss 进程与原版 BaoCode；实机测试必须使用独立隔离数据目录且只清理本次新启动的 PID；禁止跑全量测试。
