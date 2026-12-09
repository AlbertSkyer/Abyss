# Dispatch Phase 2：Windows 上线门槛验证

范围：`feat/dispatch-queue-spike`，基线 `e4c7d9c0`；Windows 11 / Flutter 3.47.5 / Dart 3.13.4 / Git 2.46.1.windows.1。设计输入为主工作树中未跟踪的 `docs/dispatch-queue-design.md`（§2–4、§6）；未将该文件复制、修改或纳入本分支。实测只使用临时仓库和临时数据库。

| 门槛 | 判定 | 证据与边界 |
| --- | --- | --- |
| A：事务存储与打包 | **条件通过** | Windows SQLite 的 WAL、短写事务排他、唯一约束与重开持久性已实测；**未验证**选定的 Dart 库、Abyss Release/安装产物及双实例恢复。 |
| B：仓库资源身份 | **通过（核心机制）** | 真实 Dart Win32 FFI 验证主仓库、linked worktree、大小写别名收敛；不同仓库不冲突；拒绝非 Git、缺失路径及子模块。其他别名及生产限制见下。 |
| C：受管进程树退出 | **阻塞** | 尚无现有后端提供完整的启动前纳管、工具边界及 Job 活动进程归零证明。 |

**决策：Phase 3 可开发 UI、持久化状态机和假执行器；真实派发及自动接棒保持关闭，直到 A 的产物和 C 的后端验收通过。**

## A：推荐 `sqlite3` 3.x + Dart native assets

- [依赖清单](../pubspec.yaml#L21) 要求 Dart 3.13.4，未声明 SQLite；[根锁文件中的 `ffi`](../pubspec.lock#L212) 和 [`win32`](../pubspec.lock#L917) 是传递依赖，不提供数据库。首选在隔离验证工程中锁定并验证一个具体 `sqlite3` 3.x 版本；它走 Dart build hook / code assets，**不同时添加**面向旧版接入的 `sqlite3_flutter_libs`。旧路线只有在明确锁定兼容的旧版 `sqlite3`、插件和 DLL 后才应考虑。系统 `winsqlite3.dll` 仅作为本次 Windows 锁行为探针；不能据此认定其导出、编译选项和版本满足生产 Dart 绑定，也不建议自动回退至它。
- **已有接缝。** [Windows CMake](../windows/CMakeLists.txt#L77) 引入生成的插件规则，[插件库安装](../windows/CMakeLists.txt#L118) 与 [native assets 拷贝](../windows/CMakeLists.txt#L136) 是两条路径。采用 code assets 时沿用后者；[bao_iroh hook](../packages/bao_iroh/hook/build.dart#L17) 是仓库内已有的 bundled code asset 例子。[Windows 打包入口](../tool/build_windows.dart#L246) 跑 Flutter Release，[必需文件清单及检查](../tool/build_windows.dart#L77) / [校验调用](../tool/build_windows.dart#L281) 可扩展为按选定 hook 的实际输出核验 SQLite 产物（不要在选型前假定名字或路径）；[Inno Setup](../tool/baocode.iss#L155) 递归打包 bundle。若默认 hook 依赖下载，应锁定版本并验证缓存、离线/干净 CI 重现和来源校验；禁止从 CWD/PATH 动态找任意同名 DLL。
- **数据库位置。** 每个 Abyss 配置一个固定的本机可写数据目录，而非安装目录、工作区或网络盘；同配置的实例打开同一个绝对数据库，保持 DB、`-wal`、`-shm` 同目录。连接建立时检查 WAL 实际返回 `wal`；每连接启用 `foreign_keys`、有限 `busy_timeout`；对崩溃/掉电持久性优先设 `synchronous=FULL` 并单测故障路径。忙时退避并重新读取，不在 UI isolate 阻塞，不删 WAL/SHM 解锁，不从打不开的库回退至内存。按需 checkpoint，避免长读事务拖大 WAL；备份用 SQLite backup API 或在全部关闭后进行，不单独复制主文件。
- **事务与恢复。** 在 `BEGIN IMMEDIATE` 内重读容量、最老可领候选、尝试代次和资源唯一键；同事务写尝试与所有权，`COMMIT` 后才接触执行器。Worker 活动期间不持写事务。终态与释放必须在同一短事务中按 `taskId + attemptId` 条件写入。迁移也要跨进程串行；未知/新 schema、I/O 错误和无法判定写入结果时暂停并对账。SQLite 的单写者只串行短事务，不等于不同资源 Worker 不能并行。
- **放行补测。** 锁定具体依赖后，用真实 Dart 绑定做双进程争抢、写进程异常退出/重开、迁移竞态及状态机对账，再在每个实际交付架构的干净 Release 与隔离安装目录启动产物，验证 SQLite 版本、加载来源、无开发环境/PATH 依赖和双实例同库行为。缺产物或架构不匹配必须明确报错并关停调度，不得静默降级。此次未构建安装包、未运行 GUI。

独立探针：[sqlite_wal_spike.py](../test/dispatch/sqlite_wal_spike.py)；Python 只负责启动独立进程以及通过绝对路径调用 Windows 系统 DLL。B 第一次尝试发生在 A 未提交时；第二次是新的 B 进程，发生在 A 提交后。该结果不涵盖断电及后端 Dart 绑定。

```text
$ py -3 -I test/dispatch/sqlite_wal_spike.py
Windows system SQLite 3.53.4
B while A uncommitted: reads old snapshot; BEGIN IMMEDIATE -> SQLITE_BUSY (5)
B after A commit: sees A; duplicate -> SQLITE_CONSTRAINT (19); independent claim committed
Both committed owners are visible after reopening the database
```

## B：Git 定位，Win32 句柄确定身份

[独立验证测试](../test/dispatch/repo_identity_spike_test.dart) 先确保目录在 Git worktree 内且没有 superproject，再用 `git -C <path> rev-parse --path-format=absolute --git-common-dir`（选项须在查询之前）。主仓库及 linked worktree 会解析到共享的 common dir；不能用 `--git-dir`，后者可能是 `.git/worktrees/<name>`。两者各自的工作路径保留用于界面与执行；锁键存版本号和三个整数（卷序列号、文件索引高 32 位、低 32 位），不存路径哈希。通过 `CreateFileW(OPEN_EXISTING, FILE_READ_ATTRIBUTES, SHARE_READ|SHARE_WRITE|SHARE_DELETE, FILE_FLAG_BACKUP_SEMANTICS)` 打开目录，不传 `FILE_FLAG_OPEN_REPARSE_POINT`；读 `GetFileInformationByHandle`、验证目录属性和可用 ID、始终关句柄。Windows `win32` 6.4.0 的 `CreateFile` 封装调用宽字符 API；生产接入应将 `ffi`/`win32` 写成直接依赖，不沿用验证测试的 lint 豁免。

- **别名。** 大小写对照与 linked worktree 已实测；不同盘符/`subst`、目录符号链接和 junction 如果最终打开的是同一受支持本机文件系统上的同一个目录对象，则预期得到同一键，不靠大小写转换和字符串前缀判断；这些别名**未实测**。生产用句柄解析最终卷与文件系统，拒绝 UNC、映射网络盘、指向远端的 reparse 路径以及未经准入的文件系统；不能只检查输入的驱动器前缀。首版建议限定本机 NTFS，无法确认或卷身份冲突时拒绝，扩展至 ReFS 时另证 `GetFileInformationByHandleEx(FileIdInfo)` 的 128 位文件 ID 并迁移键版本。路径别名收敛不是沙箱或跨机器保证。
- **拒绝与复验。** Git 非零退出、bare/非 worktree、存在 superproject、发现不支持的嵌套仓库、未解析/越界配置、无权限/共享冲突或 Win32 无有效 ID，一律拒绝或停在准备检查，绝不降级字符串键。`--show-superproject-working-tree` 不是发现任意独立嵌套仓库的通用手段；针对项目目录再验证 Git 顶层是否为受支持根，检查父级仓库及受管任务涉及的嵌套路径。生产固定可信 Git 可执行路径、不经 shell，清理允许重定向仓库的 Git 环境变量，处理 Git/Win32 Unicode 与长路径，设置超时。记录确认时资源键和执行目标；领取后、执行前重新解析并比较，失配暂停。仅复验仍有目录重命名/替换的竞态，不能宣称提供强外部隔离；高风险配置拒绝，必要时在受管启动协议中绑定目标和句柄。测试的驱动器正则不是生产的本地卷准入策略。
- **实测范围。** 临时目录路径包含空格；验证主/linked 同键、两个仓库不同键、大小写别名命中；非 Git、缺失路径和已初始化子模块被拒。未实测 ACL 拒绝、映射盘、`subst`、符号链接、卷重挂载、路径替换竞态。

```text
$ flutter test --no-pub --no-test-assets --reporter expanded test/dispatch/repo_identity_spike_test.dart
00:00 +0: main and linked worktree share an ID; independent repo does not
Win32 IDs (volume, high, low): main=(1582413175, 393216, 1765259) linked=(1582413175, 393216, 1765259) other=(1582413175, 458752, 1765322); case alias matches
00:01 +1: rejects non-Git, missing and submodule paths
00:03 +2: All tests passed!
[exited with code 0]
```

`--no-test-assets` 仍会执行 native asset hook；本工作树原先缺少 `bao_iroh` 的本地原生资产，首次运行因该 hook 找不到 `rustup` 而归为环境失败。为只跑此测试，复制了主工作树已有、并由源码指纹校验的 `packages/bao_iroh/build/prebuilt/` 产物；它位于 `.gitignore` 覆盖的构建目录，未被改动或纳入本次交付。

## C：当前阻塞，唯一推荐 Claude Code CLI

现有本地后端**没有**以 `CreateJobObjectW` / `AssignProcessToJobObject` 建立的受管执行边界。[创建会话和送出首条消息](../lib/workspace/session_tools.dart#L416)可复用，但不能把普通会话回报当作领取或启动确认。[`session_stop`](../lib/workspace/session_tools.dart#L720) 调用 [`ChatSession.stop`](../lib/chat/chat_session.dart#L1756) 后就返回 `Stopped.`，不等待 OS 退出；[内核 cancel](../lib/kernel/claude_code/claude_code_kernel.dart#L1906) 发出协议中断并结束本地 turn。CLI 传输在 Windows 以 `taskkill /pid <pid> /T /F` [尝试清理进程树](../lib/kernel/claude_code/process_transport_io.dart#L269)；若根已退出还会跳过，不能证明子孙退出。关闭宽限超时后内核仍继续收尾（见 [teardown](../lib/kernel/claude_code/claude_code_kernel.dart#L1316)）。[子进程登记](../lib/platform/child_process_registry.dart#L57) 在 Windows 跳过启动回收。

| 本地后端 | 首版可接入不可脱离 Job？ | 主要理由与代码接缝 |
| --- | --- | --- |
| **Claude Code CLI**（外部进程，`ProcessTransport`） | **推荐，但尚待实现与实测** | 唯一“一次尝试 = 一个根进程子树”的生产后端；[启动](../lib/kernel/claude_code/process_transport_io.dart#L149) 与 [关闭](../lib/kernel/claude_code/process_transport_io.dart#L269) 都是集中接缝。**但** `dart:io Process.start` 不能传 `STARTUPINFOEX`，所以“后来再 assign”有逃逸竞态。应新增 FFI 启动器，以 `PROC_THREAD_ATTRIBUTE_JOB_LIST` 原子入 Job，校验 `IsProcessInJob` 后才放行首轮交互；Job 须 `KILL_ON_JOB_CLOSE`、不启用 breakaway、句柄不继承。可用 `CreateJobObjectW` 建立 Job 后通过属性列表关联；若用 `AssignProcessToJobObject`，必须在 `CREATE_SUSPENDED` 根进程恢复前完成，失败只清理本次未放行进程。正常退出保留 Job 句柄查询；取消时调用 `TerminateJobObject` 后等待；两者都须在关句柄**之前**实测 `JobObjectBasicAccountingInformation.ActiveProcesses == 0`。其他 CLI 启动点（[团队 Worker](../lib/kernel/claude_code/abyss_team_worker_launch.dart#L274)、[预览 Worker](../lib/kernel/claude_code/abyss_preview_team_worker.dart#L146)）默认不属于受管路径；若未来接入必须复用同一边界。 |
| 内置 `bao_agent`（Dart isolate 引擎） | 现有形态不可直接接入 | [本地传输启动 isolate](../lib/kernel/claude_code/dart_core_transport_io.dart#L35)，没有“每次尝试”的根进程；前台工具、后台任务进程是 App 的直接子进程（[bash 工具](../packages/bao_agent/lib/src/tools/bash_tool.dart#L156)、[后台启动](../packages/bao_agent/lib/src/engine/tasks.dart#L287)）。[任务取消](../packages/bao_agent/lib/src/engine/tasks.dart#L656)仅覆盖已登记任务；若未来接入，优先将整个引擎和工具移入每尝试一个独立受管宿主进程，而非把 App 放进 Job。 |
| ACP/`agy` | 外部根进程技术上可纳管，但不纳入首版 | [生产宿主为 null](../lib/kernel/antigravity/abyss_acp_desktop_host.dart#L39)，[Abyss 生产启动分流](../lib/remote/remote_claude.dart#L56)直接拒绝 `agy`。未来接入须覆盖[通用启动](../lib/kernel/antigravity/agy_runtime_io.dart#L259)、[Abyss 启动](../lib/kernel/antigravity/abyss_agy_runtime.dart#L581)、[预览启动](../lib/kernel/antigravity/abyss_agy_preview_runtime.dart#L95)，并检查可能在 App 内执行的桥接工具；[ACP 当前关闭](../packages/bao_remote/lib/src/acp/acp_process_transport.dart#L87)只是清理请求。 |
| Codex | 否 | 仅有 mock 传输，[未在应用中提供](../lib/kernel/mock/mock_kernels.dart#L29)。 |
| ConPTY / PTY | 否（终端设施，不是 Agent 后端） | Windows [ConPTY 启动](../packages/bao_conpty/lib/src/windows_pty.dart#L136) 已有 `STARTUPINFOEX` 属性列先例，但只中止根进程（[关闭](../packages/bao_conpty/lib/src/windows_pty.dart#L336)），不保证控制台中的子孙退出。 |

**首版受管档案。** 即使 Job 落地，App 内的 SDK MCP 工具（[claude_sdk_tools](../lib/kernel/claude_code/claude_sdk_tools.dart#L1)）也不在 CLI 的进程树里。受管 Worker 必须不挂 SDK 工具、`--strict-mcp-config` 且无用户 MCP；工具先用 edit-only，`git add/commit/push` 由宿主在本仓资源锁内完成。否则 `ActiveProcesses == 0` 不能代表工具副作用结束。同时要求原生 PE 启动（不经 `cmd.exe`），固定可执行文件/配置目录/TEMP，启动失败即拒绝而不回退 `taskkill`。

**退出和结果分别证明。** 调度器只消费绑定 `attemptId` 的独立结构化证据，不把既有通用 `exited`（仅根）或 `_teardown` 的宽限到期改读成整树退出。Job 归零还需要可信结果，才能在短事务中写终态并释放资源。启动前持久化意图；能观察时记录 PID 与创建时间，避免 PID 复用误判。若启动器崩溃后 Job 句柄已消失，不能凭“根 PID 不在”或“查无 Job”标记退出；`KILL_ON_JOB_CLOSE` 是安全兜底，不是重启后证明。无法复认并获取可信证据的尝试标记未知、持锁、不重派；无证据时不自动抢占。原则上只允许本次尝试的审批响应与取消，不开放普通会话追加工作。

**放行证明（未实测，Phase 3 前置）。** 用新建隔离的测试宿主，绝不操作运行中的 Abyss/BaoCode：成功和取消均看到根先退、孙进程仍挂起时不解锁，直到 `ActiveProcesses == 0`；Job 内的 breakaway 请求不能产生脱离子进程；纳管失败时哨兵文件不出现；模拟宿主崩溃时受管根、子、孙退出且重启对账不重派；验证无 SDK/用户 MCP 及未经批准的 hooks/外部服务等宿主侧执行通道。Job 不是安全沙箱，不覆盖外部服务代启的进程，因此不支持这类工具。现有 [`claude_process_test.dart`](../test/claude_process_test.dart#L1) 明确排除 Windows，不能作为证据。

## Phase 3 建议模块划分与放行顺序

| 模块 | 职责 | 依赖 |
| --- | --- | --- |
| 存储层 | 具体的 `sqlite3` 版本封装、迁移、`BEGIN IMMEDIATE` 短事务、状态机、`requestId`/`attemptId` 条件写入、恢复对账 | A 的放行补测；空库/损坏库/版本不支持时关停调度 |
| 资源身份与锁 | 可信 Git 定位、Win32 卷/文件 ID、拒绝规则、领取前后复验；资源键版本化 | B；补 symlink/映射盘/ACL/嵌套仓库与运行时复验 |
| 调度器 | 重新扫描、同资源 FIFO、2 个执行名额、外部占用等待、取消/停止请求、通知唤醒与低频对账 | 存储层；多重启/双实例/崩溃注入测试 |
| 纵向任务卡片面板 | 研发阶段 × 机器执行态、唯一主操作、等待原因、跳转 Worker、打回修改 | Phase 1 布局；纯 UI 可先用假执行器开发和验收 |
| 提交推送执行器 | 1 秒确认、仅选定文件、`git add → commit → push`、失败保留本地提交、记录 hash | 资源锁；仓库干净度/部分暂存测试 |
| 受管 Worker 适配器 | 原子 Job 启动、可信启动确认、终止、`ActiveProcesses == 0`、PID+创建时间持久化 | **C 放行前只接假 Worker**；真实 CLI 仅在完成 Windows 专项证明后接入 |

**提交边界。** `git add` 只指定选中文件并不能排除原本已暂存的文件。首版可直接拒绝非空 index，确认时锁定分支、HEAD、远端和变更范围，领取后复验，提交前重查暂存文件恰等于确认集合，失配停止且不清理用户的 index。推送失败只对同一个已记录 commit 提供重试，重新核验远端/分支，不重新提交、不 force、不自动 rebase。Git hooks、传输和凭据助手也可能启动子进程；执行器在支持的范围内同样需要可证明的进程退出与失败关闭，不能用根 Git 退出替代整树证据。资源锁不约束外部 Git/IDE，因此遇到未提交变更或并发改动不自动推进同仓下一任务。

**放行顺序。** 先做存储、资源身份、假 Worker 调度与面板，验证事务/排队/失败关闭；再补 A 的 Dart 绑定与安装产物验证；最后实现并在真实 Windows 上通过 C 的 Job 专项证明，才打开首个真实 Worker 的自动接棒。模拟夹具、编译通过和静态分析都不替代这两个真实运行门槛。

## 命令实测边界

- 目标测试通过（输出见上）。独立测试的定向分析通过；工作树 `flutter analyze --no-pub` **未通过**（退出码 1），13 个既有诊断，未涉及本次新增文件：1 条多余 import 信息、7 条警告（未用 import ×1 / 多余 cast ×6）、5 条错误。错误分别为 [Worker 参数少一个字段](../test/kernel/abyss_team_worker_live_test.dart#L122)、[可空值访问](../test/kernel/agent_member_projection_test.dart#L98-L100) ×3、[switch 未覆盖 `AgentApprovalRequest`](../test/kernel/bash_exe_windows_e2e_test.dart#L173)。

```text
$ flutter analyze --no-pub
Analyzing Abyss-feat-dispatch-queue-spike...
[... 13 diagnostics in unchanged test files ...]
13 issues found. (ran in 27.1s)
[exited with code 1]

$ flutter analyze --no-pub test/dispatch/repo_identity_spike_test.dart
Analyzing repo_identity_spike_test.dart...
No issues found! (ran in 3.2s)
```

- 未运行全量测试；未构建 Release/安装包；未运行 GUI 或双实例；未启动或停止运行中的 Abyss/BaoCode；未执行 `git push`。
- 交付：本报告、[B 测试](../test/dispatch/repo_identity_spike_test.dart)、[A 探针](../test/dispatch/sqlite_wal_spike.py)。A 探针依赖本机 Python 3，仅用于独立进程和 `winsqlite3.dll` 实测，不用于生产。
