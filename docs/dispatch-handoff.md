# Dispatch 任务交接文档（2026-12-09）

> 供新会话直接接手继续推进。所有本轮成果均已整合至主工作区 `D:\AIStudio\Abyss`（分支 `edition/abyss`，基线 `e4c7d9c0`，尚未 commit / push）。

---

## 1. 背景与核心目标

为 Abyss 打造 **「1 个居中轻量主控（Router）+ 后台短生命周期 Worker 自动排队接棒 + 集中 Diff 验收 + 费用/缓存可观测」** 的工单调度工作流，解决上下文膨胀烧钱、多窗口切换成本高、同仓库并发改撞及人肉盯梢问题。

权威设计与实证文档（均在主工作区）：
- 布局设计：`docs/dispatch-layout-preset.md`（三栏居中版：左 24% `dispatch`/`stash`/`agents` → 中 47% `main-chat` 居中 → 右上 `changes` + 右下 `usage`/`team`）
- 队列与流水线设计：`docs/dispatch-queue-design.md`（两层状态模型、纵向任务卡片流、唯一主按钮推进、打回修改回路、1 秒确认受锁提交推送、**Task Spec 任务约束文档与软/硬文件越界拦截**）
- 上线门槛前置验证报告：`docs/dispatch-queue-spike-report.md`
- Windows Job Object 进程树退出专项报告：`docs/dispatch-job-object-spike-report.md`

---

## 2. 当前已完成并整合到主工作区的成果

### 2.1 三栏居中工单布局与纵向任务卡片面板
- `lib/workspace/dock_layout.dart`：注册 `'dispatch'` 为标准 Dock 面板；升级 `buildDispatchDockPreset()` 为三栏居中布局，左栏默认激活 `'dispatch'`。
- `lib/workbench.dart`、`lib/window/app_windows.dart`、`lib/l10n/app_{zh,en}.arb`：接入「任务队列 / Task queue」停靠面板与独立浮窗转移。
- `lib/dispatch/dispatch_panel_view.dart`：纵向滚动任务卡片流、状态汇总条、阶段步骤条、唯一主操作按钮（排队中/执行中置灰不可点）、打回修改弹窗、「契约」只读预览弹窗、1 秒提交推送快确认弹窗（支持 `DispatchTaskSpec` 软约束越界高亮与硬约束越界阻断，非空暂存区禁用确认）。
- `lib/dispatch/dispatch_demo_panel.dart`：提供工作区级共享 `DispatchDemoController`（已附带真实示例 `DispatchTaskSpec` 与越界演示文件）。

### 2.2 队列内核、资源锁、提交推送执行器与 Windows Job 退出证明
- `lib/dispatch/dispatch_models.dart`：`DispatchStage` × `DispatchRunState` 双层模型、`DispatchTask`、主按钮投影、`DispatchScopeMode` + `DispatchTaskSpec`（JSON/Markdown 往返、`checkScope()` 路径规范化与范围核对）。
- `lib/dispatch/dispatch_store.dart`、`lib/dispatch/dispatch_scheduler.dart`：`requestId` 幂等去重、同仓 FIFO + 异仓默认并行 2、无 Router 自动接棒、迟到回报不误解锁、`unknown` 阻断人工核验、`sendBack` 自动追加 `spec.revisions`。
- `lib/dispatch/repo_identity.dart`：基于 `git rev-parse --path-format=absolute --git-common-dir` + Win32 NTFS 目录句柄（`v1:<volume>:<high>:<low>`），主仓库与 linked worktree 共享资源锁，拒绝非 Git / 缺失路径 / 子模块。
- `lib/dispatch/commit_push_executor.dart`、`lib/dispatch/dispatch_git_adapter.dart`：受锁提交推送（复验分支/HEAD/上游/非空 index，仅暂存选定文件；push 失败保留本地 commit hash 仅允许同 hash 重试，绝不 `force push` / 自动 rebase）。
- `lib/dispatch/windows_job_process.dart`：Windows 不可脱离 Job Object（`KILL_ON_JOB_CLOSE`、禁止 breakaway、`CREATE_SUSPENDED` 挂起纳管并校验 `IsProcessInJob`、`ActiveProcesses == 0` 整树退出证明与整树终止）。

### 2.3 实机 GUI 审查与已修复的 2 处缺陷
第一轮 Windows x64 Release 实机 GUI 审查（截图留存于 `.smoke-artifacts/dispatch-gui-review/`）验证通过了三栏布局、演示卡片、提交确认窗、打回返工、1100×650 窄窗无溢出，并暴露出 2 处缺陷，**均已在代码中修复并补齐回归单测**：
1. **无会话应用「工单调度」中栏消失**：修复于 `lib/workspace/chat_dock.dart` 与 `lib/workbench.dart`（保留 `main-chat` 居中占位槽，首个新建会话直接落入中栏并移除占位）。
2. **任务队列浮出独立窗口再停靠状态清空**：修复于 `lib/dispatch/dispatch_demo_panel.dart`（提升为共享 `DispatchDemoController.shared`，停靠与浮窗同步状态）。

---

## 3. 已通过的验证与当前未验证边界

### 已通过（主工作区实测）
- `D:\SDKCollection\flutter\bin\flutter.bat analyze --no-pub lib/dispatch lib/workspace/chat_dock.dart lib/workspace/dock_layout.dart lib/workbench.dart test/dispatch test/workspace/chat_dock_test.dart test/workspace/dock_layout_test.dart test/window/dock_panels_transfer_test.dart` → **0 issues**。
- 定向测试（`test/dispatch/` + `test/workspace/chat_dock_test.dart` + `test/workspace/dock_layout_test.dart` + `test/window/dock_panels_transfer_test.dart`，`--dart-define=APP_EDITION=Abyss`）→ **110/110 全部通过**（含 Windows 真机原生 PE Job 进程树 6 项专项测试、真实临时仓库 Git 提交推送测试、Task Spec 越界与两处 GUI 缺陷回归测试）。

### 未验证 / 保持关闭的边界
- **真实生产自动派发当前保持关闭**（工作台左栏默认空态，可手动点「查看本地演示」）。
- 本轮新增的「2 处 GUI 缺陷修复 + Task Spec 契约预览/越界高亮」**尚未重新构建 Release 做二次真机 GUI 截图回归**。
- 跨进程 SQLite 绑定与 Release 打包产物、真实 Claude Code CLI 接通 `WindowsJobProcess` 边界均尚未接入（见下方第 4 节）。

---

## 4. 接下来的执行计划（按顺序推进）

1. **阶段收口（立即可做）**
   - 将主工作区当前全部改动（剔除无关的 `linux/flutter/generated_*`、`macos/Flutter/GeneratedPluginRegistrant.swift` 及 `.smoke-artifacts/`）整理提交到本地 `edition/abyss`。
   - 清理以下 7 个已合入或已停止的阶段性临时 worktree：
     - `D:/AIStudio/Abyss-feat-dispatch-layout-3col`
     - `D:/AIStudio/Abyss-feat-dispatch-queue-spike`
     - `D:/AIStudio/Abyss-feat-dispatch-queue-core`
     - `D:/AIStudio/Abyss-feat-dispatch-job-object-spike`
     - `D:/AIStudio/Abyss-feat-dispatch-panel-ui`
     - `D:/AIStudio/Abyss-feat-dispatch-task-spec`
     - `D:/AIStudio/Abyss-feat-dispatch-gui-fixes`（已停止，修复已在主工作区完成）
2. **解除上线门槛 A：接入跨进程 SQLite 持久化**
   - 按 `docs/dispatch-queue-spike-report.md` 锁定 `sqlite3` 3.x（Dart native assets，不混 `sqlite3_flutter_libs`），实现 `SqliteDispatchStore` 替换单进程存储（`BEGIN IMMEDIATE` 短事务 + WAL + `synchronous=FULL` + 崩溃对账）。
   - 补测双进程争抢、崩溃重启恢复，并验证 Windows Release 打包产物自带原生库、无外部 PATH 依赖。
3. **解除上线门槛 C：接通首个真实受管 Worker（Claude Code CLI）**
   - 将 `lib/dispatch/windows_job_process.dart` 接入 Claude Code CLI 受管适配器（关闭宿主侧 SDK/用户 MCP 逃逸通道，确认 `ActiveProcesses == 0` 且取得可信结果后才同事务写终态并释放锁）。
   - 补齐专项实证：宿主崩溃 `KILL_ON_JOB_CLOSE`、重启持锁对账、受管失败哨兵、`dart.exe` 启动链边界限制核查。
4. **打通真实入口与真实 Git 执行 + 真机全链路验收**
   - 在 Stash 卡片与中央 Router 挂载「加入执行队列…」显式确认入口（自动生成 `DispatchTaskSpec` 契约草案）。
   - 将左栏 `dispatch` 面板切换为真实 `DispatchScheduler` + 真实 `CommitPushExecutor`。
   - 增量构建 Windows Release，在隔离数据目录做实机 GUI 全链路验收（含本轮 2 处修复回归、契约预览与越界拦截、无 Router 自动接棒与真实 3 任务 `usage` 成本验证）。
   - V2 后续扩展：自动 `AI 审查` 阶段、每任务独立 Git worktree 隔离。

---

## 5. 环境与操作红线（新会话必读）

- **Flutter SDK**：`D:\SDKCollection\flutter\bin\flutter.bat`（未在默认 PATH 中）。
- **协作委派**：复杂开发优先通过 BaoCode 协作会话委派给已配置的 GPT（`@provider/gpt-6.2-sol` / `@provider/gpt-6.1-sol`）或 DeepSeek（`@provider-2/deepseek-flash`）。
- **worktree 测试依赖**：新建 worktree 首次跑测试若缺 `bao_iroh` 原生资产，直接从主检出复制 `D:\AIStudio\Abyss\packages\bao_iroh\build\prebuilt\x86_64-pc-windows-msvc\`（已 gitignore）。
- **进程与配置红线**：严禁关闭或操作运行中的旧 Abyss 进程与原版 BaoCode；实机测试必须使用独立隔离数据目录且只清理本次新启动的 PID；禁止跑全量测试。
