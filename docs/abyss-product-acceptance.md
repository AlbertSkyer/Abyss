# Abyss 产品目标与验收

## 交付约束

> 以下逐任务审批约束记录早期已交付行为。新的目标合同见 [产品目标](abyss-product-goals.md)：自动模式默认开启且可关闭，关闭时手动审批。文档目标不代表当前发行包已实现自动调度，阶段状态见文末。

- Abyss 与原版 BaoCode 可同时安装、启动，数据、会话、配置、任务和凭据独立；不读取或复制原版凭据。
- 用户只与主代理对话；所有代理使用外部 Claude Code CLI，不以内置内核替代验收。
- 主代理提出子任务后，必须先展示任务说明和模型下拉选择；确认后才执行，取消不启动。并发审批不能覆盖彼此。
- 子任务详情只读，无 composer；不同提供商的可用模型可分配给并行子任务，实际路由必须与选择一致。
- 关闭主会话窗口不等于退出整个应用；前者不终止后台子任务。整个应用退出或崩溃后的执行不承诺继续，但恢复状态不能把中断误报为失败或完成。
- 子任务结果返回主代理，由主代理汇总；完整子任务历史供只读浏览，不自动灌入主对话。
- 整体侧栏及每个主会话的子任务列表独立折叠，保留偏好和运行/未读提示。

## 验收口径

分别记录三层证据，不能混称端到端通过：

1. **单元/组件测试**：隔离路径、状态机、UI 只读边界、模型选择接线。
2. **真实 CLI 协议测试**：实际外部 CLI 进程和本地受控响应，验证审批/取消/模型输入及会话文件；不使用真实上游凭据或付费请求。假 transport 不能替代此层。
3. **真实产品流程**：运行交付包，用户在审批界面确认/取消，真实上游执行小规模任务并回报主代理。未配置 Abyss 自己的上游时不得借用 BaoCode 凭据。

核心场景：提出两个无害只读子任务，二者都在审批前不执行；取消一个、为另一个选择模型并确认；另测两个获批任务并发。检查主模型未变、实际请求路由、侧栏条目、只读详情、主窗口关闭后执行、重新打开后的结果与状态。

## 2026-11-15 已有证据

- 托盘修复检查点 `fdee1630` 已推送至 `origin/edition/abyss`；未向 upstream 推送。
- 交付包 `dist/Abyss-portable-20261115-tray-verified` 已与原版共存启动，窗口身份及托盘交互通过。
- `test/platform/app_edition_test.dart` 和 `test/tool/build_windows_test.dart` 共 4 项通过。
- `test/platform/app_edition_abyss_test.dart` 原有身份/目录测试及新增 Windows secret-store 目录、onboarding 写入隔离测试共 5 项通过。测试只使用临时目录与虚构标记，不读取真实秘密，不代表真实模型会话已经写入成功。

## 当前开发轮次的定向验证

- Abyss CLI-only 内核选择与设置界面：BaoCode/Abyss 两种配置各 2 项通过。Abyss 即使没有安装 CLI 或保存旧 builtin 设置，也选择 CLI；不能据此声称远程路径或真实模型执行已经验收。
- 整体侧栏显隐/宽度持久化、延迟偏好不覆盖用户操作、窄窗口/侧板临时布局不写偏好，以及原有切换/拖拽：5 项通过。
- 恢复根任务的最终报告映射：completed/failed/interrupted 共 3 项通过；另有 host 审批能力不冒充私有任务控制能力测试。使用受控协议帧，不是 CLI 自身恢复实证。
- 上述修改文件定向静态分析通过。
- 中英文 ARB 键一致和中文翻译检查 2 项通过。尝试运行整个 `test/l10n_test.dart` 时另有一项未通过：命令目录仍写 `Star BaoCode on GitHub`，英文翻译已是 `Star Abyss on GitHub`；本轮新增内核文案未引入该不一致，尚未修复。

- 左侧主会话下新增真实 AgentItem 子任务分组，与可写 /btw asides 分开；父会话独立折叠持久化、运行/未读提示、点击只读详情定向测试通过。不为绘制列表启动未打开历史会话的 kernel；未加载的历史任务列表仍不展示。
- Abyss 的 AgentApprovalRequest 使用独立模态，复用原有任务说明与模型选择；确认、取消、外部回答、请求替换测试通过。BaoCode 保持内联审批。
- 新增 `tool/verify_cli_agent_hook.dart`，真实 CLI 2.1.311 + loopback 假 endpoint，无真实凭据/付费请求。已实测 PreToolUse 在执行前等待、deny 后 spawned=0；任意全模型 ID 不可直接写 Agent.model。静态命名 agent definition 支持全 ID，但不能据此覆盖内置 Explore 并声称语义不变。初始化缺少 `hooks_applied:true` 时 Abyss 拒绝开始会话，避免旧 CLI 静默跳过审批。
- 已实测合法 alias + ANTHROPIC_DEFAULT_HAIKU_MODEL 可让保留原 subagent_type 的子代理向本地 endpoint 请求 `@other/provider-model`。当前实现将本地 provider 会话模型池的前 **3** 个可用模型映射到 sonnet/opus/haiku，审批显示模型 ID 后转换 alias；主模型不变。超过 3 个模型、远程会话和无 provider 的会话尚不支持任意跨提供商选择，不能称无限模型池。进程强制 subagent 设置不被覆盖。
- 主窗口隐藏/托盘保活与显式 Quit 的组件测试通过，但真实耗时子任务在交付包中的关闭/重开流程仍待验收。
- 真实 CLI `--persist` 本地受控请求产生 JSONL，只写入新建的 build/cli-hook-probes 临时 config，不使用用户原版配置。此证据不涉及真实付费模型。
- 第一轮 agent-workbench Release 已成功构建并通过独立身份检查；用新建测试数据目录实际启动，查看非空界面、打开设置并执行 Ctrl+B，隐藏状态已写入测试 state.json。测试实例已单独退出，原版 BaoCode 和用户旧 Abyss 保持响应。
- 最后修订已重新构建到 `dist/Abyss-portable-20261115-agent-workbench-final`，app.so SHA-256 为 `634E005ED5880134E79948AED52607590988332CA53A1A51AE6444D9A49AB4E9`；隔离启动及非空界面截图通过。复用托盘驱动在同机多实例时未捕获菜单，返回失败，不能标记本轮托盘交互通过。最终实例的 Ctrl+B 因前台窗口检查失败未发送按键，不能把第一轮交互冒充最终包交互；已单独退出测试实例。
- 真实 CLI loopback 双任务实验：两次审批都在确认前等待；分别允许后实际请求 `@other/provider-model` 与 `@other/second-model`；另一次取消第一任务，仅第二模型收到子代理请求。两次脚本退出 0。此实验是 CLI 协议证据，不是 GUI+真实 provider 的端到端验收。

## 2026-11-15 真实交付包 + 上游验收

用户随后明确撤销了此前人民币 5 元的预算门禁，要求直接验证功能；本轮只执行小规模、无工具、无文件修改的心算子任务。用户修正 Abyss 自身的上游配置后继续验收，不读取或复制 BaoCode 凭据。此前的未登录错误不作为修正配置后的验收结论。

运行包为 `dist/Abyss-portable-20261115-agent-workbench-final`，外部 CLI 2.1.311。Abyss 窗口属性为 `Abyss.OpenRequests=1`、`BaoCode.OpenRequests=0`，与原版 BaoCode 同时响应。以下是该运行包的证据，不代表后续修复包已通过同样的 GUI 验收：

- **审批与取消：** A/B 两任务逐个展示任务说明和模型下拉框，即使完全访问模式也需审批。取消 A 后没有启动子代理，B 确认后返回 `667`，主代理正确汇总。实际发现缺陷：A 在侧栏被显示为“失败”，而不是取消；该状态错误需修复，不能把取消流程整体标为无缺陷。
- **跨提供商路由：** 临时通过设置加入 DeepSeek、Kimi 两个池模型；C 选择 DeepSeek 返回 `1147`，D 选择 Kimi 返回 `1763`。CLI 的 resolvedModel 与子日志实际响应模型分别吻合，主会话保持 `gpt-6.1-sol`。C/D 是先后提出，不计为并发通过。
- **后台保活：** D 获批后关闭主窗口，Abyss 窗口隐藏、MainWindowHandle 为 0，但应用和外部 CLI 进程仍运行；重新打开同一个包后结果返回主代理。没有执行整个应用的 Quit，不声称退出或崩溃后仍可继续运行。
- **只读详情：** 点击侧栏 B 子任务，实际界面显示子任务结果、没有 composer。截图 `build/abyss-live-child-readonly.png`。
- **并发排查：** E/F 也得到正确结果，但 E 于 07:35:13.960Z 完成、F 于 07:38:53.014Z 才启动，没有重叠；不计入并发通过。
- **真实跨提供商并发通过：** 最后一组 G/H 在同一条 assistant 消息提出，消息时间为 07:40:36.950Z / .955Z；两次审批分别确认，界面同时显示两个运行中任务。G 实际为 Kimi，运行区间 07:41:20.463Z–07:41:22.844Z，返回 `G=4891`；H 实际为 DeepSeek，区间 07:41:20.910Z–07:41:22.149Z，返回 `H=5609`。运行区间重叠约 **1.239 秒**。主代理收到两份真实报告后汇总，未用预期答案冒充报告。截图 `build/abyss-live-overlap-started.png` 与 `build/abyss-live-overlap-complete.png`；时间均为 UTC。
- **侧栏交互：** 折叠当前父会话的子任务组，另一 Test 会话的子任务组保持展开，折叠组仍显示 6 个未读提示；Ctrl+B 实际隐藏、再次展开整体会话栏。截图 `build/abyss-live-folded-parent.png`、`build/abyss-live-sidebar-hidden.png`。偏好跨整个应用重启仍仅有组件测试证据。
- **验收清理：** 两个临时模型池条目已通过设置移除，恢复原空池；未移除 provider 或凭据，验收会话和结果保留。截图 `build/abyss-live-pool-restored.png`。

真实日志仅检查本次验收会话 `c1deb9b9-5b31-4d67-937f-b739308abd13` 的 Agent 调用、模型和子日志时间，不收集完整配置或密钥。小任务证明可重叠运行及正确路由，**没有测试最大吞吐或持续打满多个 provider 的额度**。

### 本轮缺陷与未验收边界

- 取消的 Agent 错标“失败”：已修复当前 translator 生命周期内的 host hook 拒绝映射，侧栏显示“已取消”，迟到的 permission_denied/error 不会覆盖；真实执行错误仍为失败。取消决议目前仅存内存，整个应用重启后缺少持久化的 host 决议仍可能恢复为失败，**这一恢复缺陷尚未解决**，旧运行包和既有历史记录也不能自动当作已修复。
- 模型设置说明仍称“CLI 不使用模型池”：改为 Abyss 专属中英文说明，明确本地 provider 会话、前 3 个可用模型、逐任务审批与强制模型优先；BaoCode 原文案不变。
- 尚未实证：整个应用退出/重启后的完整任务恢复索引、远程 CLI 跨 provider、超过 3 个模型的池、长期高吞吐；不能据本轮小任务称整个产品全部验收完成。

### 本轮修复的定向验证

- Abyss hook 审批组 7 项与新增侧栏取消/中断/失败区分 1 项：共 8 项通过。
- 取消状态回归、模型池设置组、中英文 ARB 一致性：合并筛选共 8 项通过；BaoCode 原模型池说明单项另行通过。
- 审批测试文件与历史报告测试文件最终联合运行：19 项通过。
- 修改的 kernel、translator、模型设置、侧栏及其测试文件静态分析：无问题。
- 首次文案测试碰到并行编辑中的 Dart 编译错误，修正后已重跑通过；一次使用 plain-name 传正则没有匹配测试，改用 name 后实际执行通过。
- 子代理额外运行整个 `test/kernel_test.dart`：135 通过、8 跳过、9 失败（Windows 路径断言及模型选择相关）。没有把该文件称为通过，也没有扩展修复范围；普通停止 turn 的定向用例单独通过。未运行全产品测试套件。

### 修复包交付

- 新包：`dist/Abyss-portable-20261115-agent-live-fixes/Abyss.exe`，未覆盖正在运行的 agent-workbench-final，也未删除旧包。
- Release 实际构建成功，Flutter 保留的 build-dir 指向 `build/abyss-independent-final-20261115`；首次脚本检查了错误的 `build/abyss` 旧产物而失败。随后对日志中实际新产物执行 skip-build 打包，Abyss.exe 与 app.so 独立身份检查通过，没有用旧产物冒充新构建。
- SHA-256：Abyss.exe `73544A4215ADA774731E492A2D725ED7BE926A2B02042F93CBF24E32002B8521`；data/app.so `0754908543B5A381B2795D0EDD30B535C92DE45B31FC2234FC93CF7EAE5A75C6`。
- 用新建空数据目录隔离启动修复包，实际打开模型设置并查看截图，确认中文模型池说明已更新；窗口响应及 Abyss-only 属性正确。截图 `build/agent-live-fixes-smoke/window.png`、`build/agent-live-fixes-smoke/models.png`。此空测试实例已单独退出，用户 Abyss 与原版 BaoCode 仍响应。
- 修复包没有复制真实凭据或重复运行付费任务；取消显示修复是定向 kernel/widget 测试证据，不宣称已在修复包内重新完成真实上游端到端验收。

## 编辑器工作区第一批（2026-11-15）

### 已实现的增量

- Abyss 顶部“窗口”菜单，复用真实会话导航、搜索、现有 IDE/终端/侧栏及设置入口；列出已打开标签而非全部历史。BaoCode 的菜单栏不增加该入口。不是所有功能已变成通用可停靠面板。
- 会话右键“在新标签页打开”“在右侧打开”；单击预览、双击固定、输入即时固定，固定标签不因旧覆盖栈容量而被静默淘汰。
- 真实多会话分屏、同会话去重、标签排序和跨标签组拖动；右侧打开移动已有标签，不复制 session/CLI。首批仍为最多四个分屏区域，不是任意停靠树。
- 草稿按原会话保存，关闭最后标签允许空工作区；布局、活动会话、固定/预览状态兼容原存储结构并恢复。阅读位置暂沿用已有 feed 内存锚点，**跨整个应用重启的阅读锚点持久化未实现**。
- Abyss 视图 detach 不释放 session kernel，已打开会话由业务 dispose 管理；不为了隐藏列表或恢复布局预启动全部历史。此首批采用会话生命周期保活，不是完整资源预算/闲置回收策略。
- “显示左侧子代理列表”独立设置 `abyss.sidebar.showAgentTasks` 默认 false，可在设置和窗口菜单切换；仅隐藏行，不清除历史、未读或折叠状态，不影响审批。BaoCode 保留原显示行为。

### 定向测试与分析

- 网格测试文件 17 项通过，包含新增固定标签不淘汰、移除分屏不丢其他标签、活动/覆盖标签移动排序。
- 最终 Abyss 定向组合 13 项通过：标签/分屏/拖动、预览草稿保护、布局空态恢复、菜单导航、显示设置、生命周期及 ARB 一致性；非整套测试通过声明。
- BaoCode 生命周期及原窗格恢复定向组合 5 项通过；另验证默认显示规则与生命周期 2 项通过。
- 分屏点击焦点、已有会话定位、鼠标前后导航与新增标签场景组合 5 项通过。没有据此声称付费模型发送/停止/审批在新包内全部重验。
- 修改文件定向静态分析无问题。实现中遇到的 Dart 类型/状态错误已由主代理接手修复；设置测试修正真实文件 IO 的 runAsync 和错误重建 Workspace 夹具后，仍通过真实 UI 点击验证，未绕过 onChanged 冒充通过。

### 真实外部 CLI 续接门禁

扩展既有 `tool/verify_cli_agent_hook.dart --resume-agent`，保留创建场景；新增纯本地 fixture `tool/cli_agent_resume_probe.dart`。所有请求只到 loopback endpoint，使用全新配置目录与假 token，无真实凭据、无付费上游请求。

- 本机 CLI 2.1.311：general-purpose 创建后 `SendMessage` 的 PreToolUse 可拦截；未批准前 300ms 内无新增 child 请求。
- 允许后实际 `task_started.task_id` 与首次 agentId 相同，续接子请求历史包含首次随机标记，实际请求模型仍为 `@other/provider-model`，主请求模型不变。
- `--deny-send`：拒绝后额外观察 500ms，新增 child 请求为 0，脚本退出 0。
- `--restart-resume`：退出主 CLI 后以同主 session resume，再次 SendMessage，实际 task_id、历史标记和 child 模型保持；脚本退出 0。
- 最终使用 Abyss 自己的 CLI 可执行文件进行严格复核。日志 `build/cli-resume-verified-restart.log`、`build/cli-resume-verified-deny.log`；JSONL 均在本轮新建 `build/cli-hook-probes/resume-agent-*` 中。
- 初版探针错误等待首条 user 消息之前的 system/init，并有异步背景任务及响应去重假设问题，已修复；这些失败不被归因为 CLI 不支持。CLI 实际可能对同一逻辑响应发出多次请求，因此比较增量而不硬编码请求数。
- 这证明协议可用于后续常驻成员，不代表产品已接入成员账本、生产 SendMessage 授权、自动派工/选模或持久化停止决议。用户主动取消后的禁止续接仍待专项验证。

### 真实 GUI 验收

- 第一轮包 `dist/Abyss-portable-20261115-editor-tabs` 使用全新测试数据目录、两份人工构造本地 JSONL 会话，不复制任何用户历史或凭据，也没有发送模型任务。
- 实际点击 Alpha，右键 Beta → 新标签，确认同时保留两个标签；再右键 → 右侧打开，实际看到两个不同会话和独立输入框。
- 两侧分别输入未发送草稿 `ALPHA unsent draft` / `BETA unsent draft`，重启自建测试实例后双分屏、活动会话和两份草稿均恢复，截图已查看。
- 实际展开“窗口”菜单，看到真实导航与显示开关。窗口属性 Abyss.OpenRequests=1、BaoCode.OpenRequests=0，界面响应。
- 证据位于 `build/editor-tabs-gui-check/{two-tabs,two-panes,window-menu,drafts,restored}.png`。新建假会话初次因 JSON 空格格式未被现有 catalog 快速扫描器识别，压缩为 CLI 常用格式后正常加载；这是验收夹具调整，不改生产历史解析器。
- 用户自己的 Abyss 和原版 BaoCode 未关闭；只重启自建隔离实例。此证据不覆盖新包内真实上游发送/停止，也不覆盖浮动多屏。

### 最终包与复核

- 最终入口 `dist/Abyss-portable-20261115-editor-tabs-final/Abyss.exe`，增量 Release 成功，独立身份检查通过；未覆盖早期包。
- Abyss.exe SHA-256 `73544A4215ADA774731E492A2D725ED7BE926A2B02042F93CBF24E32002B8521`；data/app.so SHA-256 `093DD21B1DD9DCFF29FAC0F0F6EF6F3730893EAD69FA4BC321A6E8ECA06252F9`。
- 最终包使用同一隔离假会话数据启动，实际查看双会话、草稿恢复及窗口菜单，截图 `build/editor-tabs-gui-check/final-restored.png`、`final-window-menu.png`。此次没有重跑真实 provider 任务。
- 已单独退出自建最终测试实例，用户原有 Abyss 与原版 BaoCode 均仍响应；没有删除测试产物或旧包。

### 当前未完成目标

此处为第一批结束时的状态：常驻成员账本及任务证据、默认开启的自动派工选模开关、续接生产授权与并发队列、取消/停止跨重启持久化、通用停靠/面板注册、浮动多屏、跨重启阅读锚点、范围冲突及完整执行记录均未完成。后续增量见下节，不把第一批 UI 或协议探针说成整个方向完成。

## 第二批底座：宿主任务账本（2026-11-15）

### 已实现范围

- 新增 Abyss 自有 `state/agent-task-ledger.json`，不改写 CLI transcript；主会话、成员、任务、工具调用、CLI agent 与 run ID 分字段保存。同一成员可关联多项运行任务。
- 默认只接本地 Abyss Claude CLI；BaoCode 与远程路径不启用该账本。实例按文件路径共享内存与串行写队列，使用现有原子写入工具；坏文件保留并显示加载错误，未知字段兼容保留。
- Agent 创建被宿主拒绝、待审批过程结束，以及明确停止任务时记录取消/停止决议；CLI 后续失败或完成不能覆盖决议。停止与未启动取消用独立 flag 区分，当前 UI 均显示“已取消”。
- 历史回放及读取更早历史时补用宿主决议，不从错误文案猜取消。此前已取消但没有宿主账本的旧历史不会被追溯性猜改。
- 主 CLI 退出或恢复时，账本遗留 running 保守标为 interrupted，不自动重启任务。关闭仅展示面板仍不触发业务退出。
- 正常业务退出等待 kernel stopped 时包含账本 flush；写入失败可被 flush 观察，后续写入仍可恢复。
- CLI task_started/task_notification/task_updated 按实际运行关联记录，不从复用成员卡片的旧完成状态推断新任务已完成。恢复时重建成员与工具调用关联。

### 定向验证

- 账本 9 项测试、内核接线 3 项测试：共 12 项通过。存储重载测试实际从磁盘复制重开，不以同路径内存单例冒充磁盘恢复。
- 与审批及历史报告测试联合运行 31 项通过；最后成员关联小修后账本及接线 12 项重跑通过。修改文件静态分析无问题。
- 覆盖取消重建后迟到 error、真实失败不误判取消、运行任务停止后 failed 回执、同成员两次运行互不提前完成、退出后 interrupted、不同主会话隔离、错误关联保护、坏文件保留、写入失败与恢复、未知字段保留。
- 测试使用临时目录及假 CLI，不读取真实凭据、不调用付费模型，也不代表真实交付包中的取消重启流程已验收。

### 交付包与真实验收

- 新包 `dist/Abyss-portable-20261115-agent-ledger/Abyss.exe`，Release 构建与独立身份检查通过；app.so SHA-256 `AA4C3F49ABF4A2E10125D0E46E6636F9B7EF20FF291E55C08ABEFD21D60785F0`。没有覆盖运行中的旧包。
- 隔离人工历史+账本 GUI 验证：正常显示取消卡片，重启后侧栏仍为“已取消”；截图 `build/agent-ledger-gui-check/restart.png`。夹具最初缺 parentUuid 分支链，修正后正常；未因此修改生产解析器。
- 用户已授权自行控制 Abyss 进程。检查无运行任务后，通过真实托盘退出正常切换到新包，原有双会话布局恢复，原版 BaoCode 保持响应。
- 在用户 Abyss 的 Test 会话提出一次小规模无工具心算子任务 `Ledger cancellation check`，真实审批点击取消；主代理确认未启动且不重试/替代。宿主账本实际保存 hostCancelled=true。
- 随后正常退出并重开同一包，临时开启列表查看，任务仍明确显示“已取消”。查看证据 `build/abyss-ledger-live-{approval,before-restart,after-restart,restored-status}.png`；验收后已恢复左侧列表隐藏偏好，并保持新包运行。
- 本轮只核对当前验收任务的账本 session/tool ID 和取消标志，未收集凭据。真实主模型请求已发生，子任务未获批准所以没有子模型执行；没有验证真实运行中停止、常驻续接调度或故障切换。
- BaoCode 原审批/历史恢复定向 5 项另行通过。未运行全套测试。

### 边界

以上为账本增量结束时的边界。没有历史宿主决议时不会猜测取消；远程会话与旧包不自动获得这些语义。自动派工接线与后续状态见下节。

## 自动派工与真实成员续接增量（2026-11-15）

### 已接通

- 设置 `abyss.agents.autoDispatch`，Abyss 默认开启；false 关闭，删除键恢复默认。自动派工不改变普通工具权限；设置重启保留，不隐式批准已经弹出的旧请求。
- 主代理每次用户回合收到当前会话可用池模型与 CLI alias 对照、既有成员 ID/绑定模型等摘要，自行选择模型；宿主仅校验并改写 alias，不用轮询或关键词规则冒充任务适配。
- 自动新建必须明确选择池内且本次 CLI 已映射的可用模型，不指定、池外、禁用/缺失、无法使用的强制模型或状态不可用均拒绝。仍限本地 provider 会话前三映射，非无限模型池；池为空时不越权使用其他模型。
- PreToolUse 覆盖 `Agent|Task|SendMessage`。已知同主会话成员可续接、保持绑定模型；未知、已记录停止/取消、仍运行的成员不能自动继续。取消的续接按独立工具调用关联至原成员，供后续拒绝依据。
- 关闭自动模式后新建及续接都确认；续接仅显示绑定模型，不向 SendMessage 塞入 model 参数。新文案明确“成员绑定”而非环境变量强制。
- 自动运行最多 3 项，包含启动前预留槽，防止同批请求越过限制。**满额目前明确拒绝要求等待，不是完整持久化队列，也尚不可配置上限。** 手动模式仍使用原执行规则。
- 自动派工在主会话显示成员/模型动态；会话项目副标题附模式图标与悬浮信息。尚无完整常驻团队管理面板和独立角色配置。

### 定向验证

- 账本/审批/自动选模/设置相关筛选组合 25 项通过；后续成员绑定、拒绝续接后禁止自动恢复与 ARB 组合 18 项通过。修改文件定向静态分析无问题。
- 自动选择池项无需 InteractionRequested；未选择/池外被拒绝；3 个预留槽后第 4 项拒绝；手动待审批请求切回自动仍保留待审批。真实 UI 点击开关双向写入通过，修正测试窗口高度与异步文件写入等待，不绕过真实点击。
- 尚未验证所有第三方 provider、超三模型及远程路径，不运行全套。

### 真实上游与应用验收

- 运行包第一轮 `dist/Abyss-portable-20261115-auto-dispatch`，使用用户原有模型池（本次查看为 GPT、DeepSeek、Kimi 三项，未修改模型池或凭据）。
- Test 会话中主代理自动选择 sonnet alias 对应 `@provider/gpt-6.1-sol`，无审批弹窗，新建一个 general-purpose 成员，实际返回 `AUTO=323`，零子工具调用。主模型未切换。
- 再请求同成员通过 SendMessage 回忆此前私有标记，新续接消息未重述标记；实际返回 `CEDAR-824`。宿主账本为一个成员、两次完成任务，未通过新建 Agent 冒充续接。
- 实际设置关闭自动模式，续接弹窗出现，点击取消；主代理确认未恢复、不重试或替代。初轮弹窗误用强制环境变量说明，最终包已改为绑定模型专属说明。
- 正常退出并启动最终包，手动模式偏好保持关闭。重新开启自动，再向同成员派工，仍正确回忆 `CEDAR-824`；账本实际 cliAgentId 未变，一个成员、三次完成任务。此次取消发生于首轮包，旧记录未关联成员，因此不把它作为最终版“已关联取消后拒绝续接”的实证；该修复只有定向测试证据。
- 截图已实际查看：`build/abyss-auto-live-{first,complete,continue,recalled}.png`、`abyss-auto-manual-continue.png`、`abyss-auto-final-settings.png`、`abyss-auto-restart-recalled.png`。
- 最终包 `dist/Abyss-portable-20261115-auto-dispatch-final/Abyss.exe`；app.so SHA-256 `C128C27ADB21041A6563B1941FC13B58597FFAEE31CCEDBD239FDD45A936ACAC`。Release 与身份检查通过，旧包保留。用户实例已正常切换并保持运行；原版 BaoCode 未关闭。
- 自动模式已恢复开启，左侧子代理列表仍隐藏；验收曾误关的提示建议开关已恢复原开启状态。没有更改模型池。

### 仍未完成

此处为自动派工增量结束时的边界；成员管理、能力标签与通用停靠的后续状态见下节。完整任务证据卡、持久化并发排队与配置、跨 provider 有限故障切换、用户停止后的全调度路径防替代、浮动多屏、跨重启阅读锚点、范围冲突提示及执行记录面板仍未完成。三次心算/记忆任务证明实际续接，不证明长期工程质量或持续高吞吐。

## 1.9.7：成员管理、内部停靠与临时聊天（2026-11-15）

### 已交付范围

- 成员团队面板复用宿主账本：显示真实成员、职责、绑定模型、任务数量及 running/standby/disabled/stopped/unverified 投影；支持改名/职责、启用禁用、归档。待命是可复用上下文，不是常驻推理进程；禁用不停止已经运行的任务。
- 模型池可维护能力标签，保存时规范化并去重；调度上下文含标签、职责和真实成员状态。主代理作选择，宿主强校验模型池、绑定、禁用/归档、停止与忙碌；不按模型名猜能力，不承诺性能排行。
- 单一 dock 树管理会话工作区、文件、变更、终端、用量、计划、智能体、端口、代理团队和临时聊天。支持四边拆分、标签合并/排序、分隔调整、关闭找回、最大化/还原。
- 窗口菜单统一打开面板，提供专注对话、多代理协作、开发布局、默认重置，以及命名布局保存/应用/重命名/删除。结构与活动项持久化；坏布局过滤/回退，不序列化业务对象。面板移动不另建 session/TerminalService。
- 临时聊天通过真实 fork 继承已完成上下文快照，之后独立保存、不自动回写主会话；显示来源/快照边界，可从历史找回，新聊天不删除旧记录。不能 fork 时明确提示并允许空独立聊天。
- 持久化 chatOnly 硬策略：最终启动 tools 和 MCP 列表为空、不启用用户 MCP，不注入派工上下文；控制边界拒绝 Agent、SendMessage 及其他工具。继承历史中的 tool_use 不等于新会话具有工具权限。
- 本批仅主窗口内停靠；原生浮动窗口/多屏保留为后续目标。

### 定向测试与静态检查

- 最终定向组合 **44 项通过**：dock 状态与组件、scratch fork/恢复、chatOnly、成员投影/管理/授权、能力标签、安装脚本。日志 `build/abyss-1.9.7-final-tests.log`。
- 版本一致性测试另 **5 项通过**；工作台真实面板接线与中英文键/翻译组合另 **3 项通过**，日志 `build/abyss-1.9.7-final-integration-tests.log`。复核发现应用内版本常量仍为 1.9.6+32，已同步为 1.9.7+33，随后重新 Release 构建并打包；未交付修正前安装器。
- 修改业务模块定向 analyze 无问题：`build/abyss-1.9.7-final-analyze.log`；git diff --check 无空白错误。共享工作台的 BaoCode 焦点/侧栏兼容用例另 **2 项通过**，日志 `build/abyss-1.9.7-baocode-compat-tests.log`。未运行全套测试。
- 组件/协议测试覆盖禁用成员续接拒绝及持久化、能力标签规范化/存储、工具边界、fork 独立与恢复；调度文本含能力标签由代码接线复核，未另做真实上游按标签选模实验。不把 mock 测试称作真实上游验证。

### 实际运行证据

- beta 包中实际将文件、变更、终端、用量、计划、团队及临时聊天拖动到不同组/边缘；已查看截图 `build/abyss-dock-{files-bottom,changes-bottom,terminal-moved,usage-moved,plan-moved,team-scratch-moved,restored}.png`。终端页面本次为空，证明页面移动不重复创建实例，**未用运行中的真实终端输出验证状态保留**。
- 实际团队最大化/还原，关闭后从窗口菜单找回，数据保留；证据 `build/abyss-dock-{maximized,restored,team-reopened}.png`。
- 真实成员先显示待命，编辑职责为“心算与上下文记忆验收”，点击禁用后为已禁用；正常退出并启动最终 1.9.7 后仍保持职责与禁用状态。证据 `build/abyss-team-edit-dialog.png`、`build/abyss-team-disabled-real.png`、`build/abyss-1.9.7-final-disabled-persisted.png`。禁用后的真实付费续派拒绝未再次发起，拒绝路径有定向测试证据。
- 从 Test 创建临时快照，真实上游正确回忆继承历史中的 CEDAR-824，未新建成员；本次临时请求实际 init tools=[]，无新工具调用，结果只在临时会话。证据 `build/abyss-scratch-live-answer.png`。没有把继承历史里的旧工具调用误算作临时会话的新执行。双向追加不同标记的完整真实上游独立性实验未执行；fork 独立性有定向测试证据。
- 保存命名布局“Tonight acceptance”，切换专注布局后实际应用恢复。最终包正常重启恢复复杂停靠树、主会话标签、成员禁用状态、临时聊天内容；命名预设重启后仍可应用。证据 `build/abyss-1.9.7-final-{restored,scratch-restored,preset-applied}.png`。
- 用户实例已正常切换并运行 `dist/Abyss-1.9.7-windows-x64-final/Abyss.exe`，Abyss.OpenRequests=1、BaoCode.OpenRequests=0。原版 BaoCode 未关闭、仍响应；未复制其凭据。旧发行目录保留。禁用重启验收后已重新启用该测试成员，显示待命，避免把临时验收禁用留给用户；截图 `build/abyss-1.9.7-final-member-restored.png`。

### Windows 安装包与交付边界

- 最终版本 **1.9.7+33，Windows x64**；构建日志 `build/abyss-1.9.7-release-final.log`。不是单独主程序，setup 包含 Flutter、assets、app.so、插件、VC 运行库及 OpenSSH。
- 安装器 `build/installers/Abyss-1.9.7-setup.exe`，**25,992,365 字节**。
- 安装器 SHA-256：`416E5C1BA9A5A67283B1F4EF3AC360A6FCF030F8ABA0A911F61D10B56B33E0D8`。
- 最终 Abyss.exe SHA-256：`166CE0F9CD6E703559CCD0AB59B6EF9F4864327A3A884E9A70F0B1C6711A6DEF`；app.so：`5262278E87729BAEB2FA3F049D4E87B559F8FA5F84469381B7BE4D7998A40DA1`。
- 构建器的原生/AOT Abyss-only 身份检查、bundle 完整性检查通过。独立 GUID、abyss 协议，默认当前用户安装；未包含 BaoCode 主程序/浏览器宿主或用户凭据，不注册 BaoCode Native Messaging。
- 实际启动 setup，看到“Setup - Abyss 1.9.7”及默认 `%LOCALAPPDATA%/Programs/Abyss` 目标目录，截图 `build/abyss-1.9.7-installer-welcome.png`；在写入前取消。**无可用隔离安装环境，完整安装/卸载及其他电脑首次运行未实测**；未在当前用户下安装再卸载，以免覆盖现有注册。
- 安装器 **未签名**，可能出现 SmartScreen/未知发布者提示；不建议关闭系统保护。无需开发机 Flutter/Dart/Rust SDK；首次 CLI 下载和模型服务配置需要网络及用户自己的账号/API。Git 功能需要目标机安装 Git，语言开发工具另行安装；远程服务端首次使用需下载。不能称完全离线包。
- 本批不等于整个产品完成：原生浮动多屏、完整队列/故障切换、跨重启阅读锚点及完整任务证据仍待后续。

## 单个对话标签全工作区停靠（2026-11-16）

### 实现范围

- Abyss 主会话不再整体嵌在 `main-chat` 四窗格容器内。每个对话是统一 Dock 树的动态 `chat:*` 面板，可与文件/终端等工具混合成标签组，并向局部分组或整个内容区的四边拆分。
- Workspace 持有停靠协调器和唯一会话绑定；保留原 AgentThread、ChatSession 与 GlobalKey，拖动不复制会话或启动新请求。BaoCode 仍使用原 ChatGrid/PaneTabs。
- 对话标签提供标题、状态标记、预览样式、固定/关闭/右键菜单；侧栏打开、右侧打开、导航、快捷键和窗口菜单查询统一树。工具获得焦点时保留最后主会话作为工具归属，不强行显示隐藏会话。
- 版本化保存动态绑定、组顺序、活动项和选中会话；旧 `chat + workbench.dock` 一次性迁移。新会话未取得 session ID 时使用独立 slot，首次获得 ID 不改变 panel key；同项目多个新聊天草稿分别保存。
- 预设保存聊天插槽而非具体 session，应用时保留全部当前会话；关闭只移除显示，后台任务和草稿不因此结束。空工作区可恢复，不自动复活最后关闭会话。

### 定向验证

- 停靠状态、DockHost 与 ChatDock 协调器：**43 项通过**，日志 `build/chat-dock-release-model-tests.log`。
- Abyss 工作台/单对话四向真实 widget 拖拽、旧布局迁移、新会话草稿重启恢复及 scratch 相关筛选：**14 项通过**，日志 `build/chat-dock-release-integration-tests.log`。scratch 完整文件与持久化组合此前另有 6 项通过，重叠用例不累计。
- BaoCode 焦点/侧栏共享路径定向 **2 项通过**，日志 `build/chat-dock-baocode-compat.log`。
- 修改模块 analyze 无问题，日志 `build/chat-dock-release-analyze.log`；未运行全套测试。早期迁移注册通知重入、空树恢复及测试夹具/手势等待问题已修正并重跑，未把失败轮次算通过。

### 实际 GUI 与验证包

- 全新人工历史与数据目录 `build/chat-dock-gui-20261116/data`，只复用此前自建的两个无敏感内容假会话，不复制任何用户或 BaoCode 凭据。本轮不发送付费模型请求；隔离目录首次自动下载了外部 CLI。
- preview 包实际将 Beta 对话拖到文件下方、整体上/下/左/右边缘，再与文件合并标签；Alpha 不随动。截图 `build/chat-dock-gui-20261116/{beta-below-files,beta-root-top,beta-root-bottom,beta-root-left,beta-root-right,beta-merged-files}.png` 均已查看。
- 在界面输入未发送的 `BETA dock draft`，移动、关闭后从侧栏找回、正常退出再重开均保留。截图 `closed-reopened.png`、`restarted.png`。
- 最终新目录 `dist/Abyss-chat-dock-20261116-verified/Abyss.exe`，Release/独立身份检查通过，日志 `build/chat-dock-verified-build.log`；app.so SHA-256 `0FD15ED7F1821A5A733BA9F7731B44A574FEB2EF4DED6D6DFAC9E7426E7AF95A`。
- 最终包实际恢复布局和草稿、将 Beta 合并回 Alpha 标签组，再仅拆出 Beta 到文件下方；截图 `final-restored.png`、`final-merged-conversations.png`、`final-split-one.png` 已查看。验收后正常退出隔离实例，原版 BaoCode 仍响应，未操作其配置或进程。
- 上述功能验收使用标识清晰的本地验证包，内部版本为 1.9.7+33，并非新安装版本。用户随后明确要求提交推送和 GitHub Release，本批发版版本同步为 **1.9.8+34**；不覆盖 GitHub 1.9.7 Release 或其安装器，不删除旧包。

### 1.9.8 发布构建

- 版本 **1.9.8+34**，版本一致性 5 项测试通过；完整重新 Release 构建与 Inno Setup 打包成功，日志 `build/abyss-1.9.8-release-build.log`。未使用 skip-build 或覆盖旧发行目录。
- 安装器 `dist/Abyss-1.9.8-release/Abyss-1.9.8-setup.exe`，**26,016,116 字节**；SHA-256 `A9269F03DBC268B91A09AC1296FC5BBA5701B1083E8E04BF1C932D4277BD36F8`。
- 运行目录 `dist/Abyss-1.9.8-windows-x64`，app.so SHA-256 `2819B15775E17296C5F75095DD7864A68D3310EC4CBE4BE069FD23077F57F7AB`；独立身份检查通过。
- 该发行包使用同一独立人工数据实际启动，布局和 BETA 未发送草稿恢复，关于页面显示 1.9.8（34）。截图 `build/chat-dock-gui-20261116/release-1.9.8-{restored,about}.png` 已查看；未把此前包截图当新版本截图。
- 发布附件仅含安装器、安装说明与校验文件；未包含配置或历史。未签名、完整隔离安装/卸载及第二台电脑首次使用未实测的限制保持不变。

### 边界

- 本轮未重新做真实上游运行中任务的拖动/审批压力验证；移动时 session/ChatScreen State 不变由 widget 测试验证。跨整个应用重启阅读锚点仍未新增实现。
- 新布局/预设的恢复有定向测试和基础重启 GUI 证据；所有自定义坏数据/所有快捷键组合没有穷举真实手工验收。
- 原生系统浮动窗口、多屏不属于本次实现，整个产品其他目标不据此宣称完成。

## 团队“查看任务”重启为空修复（2026-11-16）

### 原因与修复

- 用户在另一台电脑报告重启后成员仍在、查看任务却为空。本机代码确认：成员/任务计数来自完整宿主账本，而智能体页仅遍历当前已读 transcript（初次最近10轮）；团队入口还丢弃 memberId。没有读取另一台机器数据，不把代码复现冒充该机完整诊断。
- 新增 ReportsAgentTasks 公共只读投影，每个 run 保留自身 toolUseId、memberId、taskId/runId、状态、模型、报告及原成员卡映射。恢复仍执行 reconcileInterrupted，不凭残留记录伪造在线。
- 入口按来源 session 保留成员筛选，提供全部任务；页直接列持久任务和各次已保存报告，原始执行过程按需加载，不依赖用户先滚主聊天。旧 transcript 卡未入账本时仍保留入口，不被新索引遮掉。
- 详情仅显式点击才读取本地历史，每次最多3页，每页沿用20轮；找到即停，重复点击合并，无进展/异常准确收尾，离开视图停止后续批次，不自动派工或重试模型。
- 原始记录缺失时保留任务/报告并明确提示完整历史不可用；续接共享成员执行历史，不把最新共享卡报告当旧run专属报告。任务详情仍只读，运行时停止入口仅在原session确实提供stop能力时显示。

### 定向验证

- 只读任务页/边界加载、真实磁盘账本重开、成员管理相关组合15项通过，日志 `build/team-task-final-regression.log`。
- 工作台“查看任务”接收端保留成员与session用例1项通过；原BaoCode任务页9项通过；中英文键/翻译2项通过。日志 `build/team-task-workbench-test.log`、`team-task-baocode-compat.log`、`team-task-l10n-tests.log`。未运行全套测试。
- 最初数据投影加载标志未清导致测试失败，已修正并重跑。工作台用例用pumpAndSettle碰到加载动画超时，改为显式pump后验证接线；翻译首轮遇到并行Flutter原生资产锁，串行重跑通过。不把失败轮次计为通过。

### 实际 GUI

- 全新人工数据 `build/team-task-restore-gui-20261116/data`，35轮会话中任务位于第1轮，账本同成员两次完成运行；另有完全缺原Agent卡但保留账本的会话。没有复制真实配置或调用付费模型，首次隔离CLI下载不等于模型执行。
- 实际启动，主聊天停在第32—34轮，不向上翻历史，直接点击恢复成员“查看任务”：两次运行均出现；展开第一run显示FIRST durable report，未加载的历史提示准确。截图 `tasks-from-team.png`、`saved-report-before-load.png`。
- 显式读取执行历史后找到原卡，再打开只读成员共享历史，无composer。截图 `history-found.png`、`readonly-shared-history.png`。
- 正常退出重开，再直接从团队查看，列表仍有两项；缺原卡会话读取到末端后显示“已保留任务记录，但完整执行历史不可用”，仍显示保存报告。截图 `restart-tasks.png`、`missing-history.png`，均位于该验收目录且已查看。
- 最终修复验证包 `dist/Abyss-team-task-restore-20261116-verified/Abyss.exe`，Release与Abyss-only身份检查通过（`build/team-task-final-build.log`）；app.so SHA-256 `E86013521EC3F770BC880BC87D3948444079DBBF2B5D7D199AAEEED1CC26CC70`。最终包再次实际从团队打开两项运行，截图 `final-restart-tasks.png` 已查看；修改模块静态分析无问题（`build/team-task-clean-analyze.log`）。
- 这些是本机独立夹具的运行证据；尚未在用户报告的另一台电脑复验，不能保证找回被删除且从未保存的完整执行内容。修复不要求删除账本或重建成员。上述验证包内部版本为1.9.8+34；用户随后要求推送发版，发行版本同步为1.9.9+35，重新构建安装器，不覆盖1.9.8 Release。

### 1.9.9 发行构建

- 版本1.9.9+35，版本一致性5项测试通过；完整Release及Inno Setup打包成功，日志 `build/abyss-1.9.9-release-build.log`，原生/AOT独立身份检查通过。
- 安装器 `dist/Abyss-1.9.9-release/Abyss-1.9.9-setup.exe`，26,047,905字节，SHA-256 `0B115E1ACBFBB203672AFCC4EBE80677815B96838435AA1109CA01CA3F104949`。
- 新运行目录 `dist/Abyss-1.9.9-windows-x64`，app.so SHA-256 `49315ADD774C041A8F987123742106CA7D726B9B4126F5E659034699797A6A20`。发行包在独立人工数据下实际启动，恢复两项任务，关于显示1.9.9（35）；截图 `release-1.9.9-restored.png`、`release-1.9.9-about.png` 已查看。
- 安装器未签名；完整隔离安装/卸载与报告问题的另一台电脑复验仍未执行，发版不扩大这些验收结论。

## 独立 Abyss 浏览器扩展（2026-11-16）

### 实现与隔离

- Windows Chrome/Edge 首批离线扩展0.1.0，配套应用1.9.10+36。共享原MV3/CDP实现，通过独立identity entry生成Abyss品牌、公钥、图标与本地化；不复制维护第二套协议。
- 独立ID `kecjiojfloffimkeghgongilhienkdlh`，host `dev.abyss.browser`，exe `abyss-browser-host.exe`，组名Abyss。新密钥在仓库外生成，公开key/ID固定，私钥未输出/打包/提交并限制访问权限；不读取BaoCode密钥。
- Dart与host使用独立TEMP/Abyss-browser-bridge端点，loopback随机token与精确origin校验保留；创建私有目录，host打开文件后核对owner/DACL并拒绝reparse。BaoCode端点/扩展身份不变。
- CMake生成本edition host/manifest；build工具要求Abyss自身文件且继续禁止BaoCode宿主混入。安装/卸载仅注册自身Chrome/Edge/Chromium叶键，Abyss停止脚本仅匹配本安装目录完整host路径，不全局按进程名杀BaoCode或其他目录实例。
- 随包提供unpacked目录和ZIP，设置页指向本地目录并隐藏BaoCode商店入口，不伪造Abyss商店地址。ZIP包含GPL许可和来源说明。Windows portable仍不自动写registry。
- 内部 `mcp__baocode__browser_*` 保留兼容命名，通过外部CLI SDK通道调用；chatOnly禁用工具/MCP的边界不变。共享范围/权限集合未扩大，Abyss与BaoCode分组不互认。

### 定向与实际验证

- Node生成物/公钥ID/权限/两edition共享隔离4项通过（`build/abyss-extension-verified-tests.log`）；ZIP根目录/引用/无私钥检查通过，固定归档时间戳。
- Windows原生Abyss和BaoCode宿主均实际编译并执行断言，0 failures；覆盖私有端点接受、Everyone/Users/NULL DACL拒绝、reparse目录、origin隔离等。外owner设置需要SeRestore等权限，测试明确SKIP未伪称通过（`build/abyss-browser-host-final-tests.log`）。
- Abyss桥接/私有目录/设置/身份/chatOnly定向15通过、5个原Unix用例在Windows跳过；默认设置/bridge与安装脚本也按相关组执行。安装脚本/版本组合11通过、BaoCode下载兼容组合7通过、Abyss下载不访问BaoCode+翻译/chatOnly组合7通过（日志browser/abyss-browser前缀）。不累计重叠用例，不运行全套。
- 修改模块静态分析无问题（`build/browser-clean-analyze.log`）。安装器两edition曾用空夹具compile-only验证，最终完整Abyss ISCC打包成功；没有把fake进程选择/注册文本检查当完整升级卸载实测。
- **真实Edge通过**：新临时profile、仅临时Abyss HKCU leaf注册，实际扩展→真实host→Dart→SDK读取人工网页，输入点击改变标题，截图。最终包host/unpacked复验通过（`build/abyss-final-edge-live.log`）。
- **真实Chrome通过**：branded Chrome未接受命令行load-extension，使用临时profile扩展页开启开发者模式、加载目录后连接成功，执行同一人工网页操作和截图（`build/abyss-chrome-live2.log`）。没有改默认profile、企业策略或关闭保护。首轮等待超时失败不计通过。
- 外部CLI kernel的sdkMcpServers与mcp_message经FakeCli协议帧驱动到真实Edge成功（`build/abyss-edge-kernel-live2.log`）；这不是付费模型端到端请求，也不是本轮启动真实CLI二进制调用证据。
- 配套应用实际启动，浏览器设置显示本地扩展目录及Microsoft Edge已连接；关闭开关后状态隐藏/连接断开，恢复开关后重连。截图 `build/abyss-browser-{settings-live,app-connected,app-disabled}.png`及网页截图已查看。
- 测试结束仅关闭自建浏览器/应用进程、恢复Abyss专用registry快照；Chrome/Edge的临时Abyss注册均检查为不存在。没有修改BaoCode注册项或默认浏览器profile。

### 本地交付与限制

- 最终目录 `dist/Abyss-1.9.10-browser-final-delivery`；setup26,397,602字节，SHA-256 `B48720D846CFA7BE071C39AAFA6C2ADF1247CF4CA7B4E39759B63097F63FA0BC`。
- 扩展ZIP59,962字节，SHA-256 `9C42991ABF2F004CB73626FADE57EC7A15354285536BB811FB2E6DF608F79F11`。app.so SHA-256 `BEA7C44D992E7355DF6BB6048B8FBD67E050E2EFA5B8CEF702260605A761CB82`。完整构建日志 `build/abyss-browser-1.9.10-final-build.log`，三项独立身份检查通过。
- 未执行完整隔离安装/升级/卸载，未在另一台电脑实测；安装器未签名。最初仅本地交付；2026-11-17用户明确要求提交推送并发布GitHub Release，使用已核验的1.9.10安装器和0.1.0扩展ZIP，保留1.9.9及旧附件。不商店上架，发版不扩大上述验收结论。
- 自动化页面操作、SDK调用与共享拒绝覆盖已述场景；真实toolbar共享/取消、所有console/network诊断操作及长时间重连未逐项穷举手工验收。macOS/Linux的Abyss扩展本次不启用、不宣称支持。
- 安装步骤及权限限制见 `docs/abyss-browser-extension.md`。

## 提升令牌端点所有权修复（2026-11-17）

- 用户从另一台内置Administrator电脑反馈只读诊断：注册、宿主、端口监听均正常，但port/lock文件owner为Administrators组；宿主按TokenUser核验owner，因此不连接。源码检查确认目录owner不会传递给提升令牌创建的文件，这是1.9.10兼容缺陷，不是扩展/manifest安装问题。
- 应用在原子发布端口前显式设置port staging和lock文件owner为当前TokenUser，施加受保护、仅当前用户/SYSTEM/Administrators的DACL，并回读校验；失败不发布文件，清理staging并关闭server/lock。宿主严格owner/DACL/reparse/token/origin校验不放松，BaoCode路径不变。
- 本机非提升令牌下：endpoint/bridge定向5通过、Windows不适用旧Unix用例5跳过；修改模块analyze无问题。独立owner probe验证原子rename后port与lock owner均是当前用户。
- 修复后的Dart桥经原1.9.10真实宿主+独立扩展+临时Edge完成页面输入/点击/截图及SDK协议路径回归（`build/browser-owner-fix-edge-live.log`），截图已查看。不代表本轮启动真实付费模型。
- 提升令牌验收脚本 `windows/BrowserBridge/tests/endpoint_owner_probe.ps1` 可在全新隔离目录验证修复前默认owner与修复后owner；本机未提升，未申请UAC或伪称内置Administrator环境实测通过，仍待报告问题的电脑复验。
- 配套修复版本1.9.11+37，扩展0.1.0/ID及原生宿主保持不变，不要求重装扩展、修改registry或关闭UAC。最初仅本地修复交付；用户随后明确要求提交推送并发布1.9.11 GitHub Release，复用已核验安装器，保留1.9.10及旧附件。发版不扩大提升令牌环境的验收结论。
- 安装器 `dist/Abyss-1.9.11-owner-fix-delivery/Abyss-1.9.11-setup.exe`，26,400,978字节，SHA-256 `5B5DD92833147A8FE14A2ED67F849149EB41327EE7E4BE5C774EA4CE5CD0A31A`；完整Release/ISCC成功，日志 `build/abyss-1.9.11-owner-fix-build.log`。
- 实际启动新目录 `dist/Abyss-1.9.11-owner-fix`，about显示1.9.11（37），实际port/lock owner均匹配当前用户且DACL受保护，未输出令牌。app.so SHA-256 `3054DE3F5A1C3E30D21C9A1EF990AC2A419315AC5C456D75A103A3E2499D99B7`。BaoCode loopback定向2项、版本5项另通过；未运行全套。

## 自动派工并发可配置（2026-11-17）

- 1.9.12+38：设置 → 通用 → 子代理并发上限，可选整数1–16，默认3，保存于Abyss自己的 `abyss.agents.autoDispatchConcurrency`。缺失、越界或非整数回退3；选择默认值移除配置键。仅约束每个主会话的自动派工，不改变手动审批和CLI前三个模型alias接线。
- 内核实时读取配置，运行任务与待启动预留合计占名额；待命成员不占。提高对后续派工生效，调低不停止已有任务。主代理上下文与拒绝消息报告当前上限；满额仍提示等待，未实现自动排队。
- 定向测试：Abyss内核/账本/版本18项，设置8项，ARB资源2项通过；BaoCode相同内核目标3项通过、5项Abyss专用跳过；修改模块静态分析无问题。未运行全套，未发起付费模型调用。内核使用FakeCli覆盖1/2/5并发、默认3、预留转运行、实时升降、错误/完成释放及手动审批。
- 设置widget测试验证菜单内容、选项回调、真实文件持久化/重载及恢复默认；菜单关闭后回调需额外帧，在fake-async测试中分离回调与真实I/O。真实鼠标选择另通过下述Release GUI验收，不把回调测试称为完整点击测试。
- 实际启动 `dist/Abyss-1.9.12-concurrency`，隔离 `ABYSS_DATA_DIR`：默认3，鼠标选择7，关闭自动派工，正常退出/重启后仍显示7及关闭状态；再鼠标恢复3，确认键移除。所有截图已查看，about显示1.9.12（38），最后正常退出测试进程；不修改原版BaoCode或用户正式配置。
- 完整Release/ISCC及三项独立身份检查通过，构建日志 `build/abyss-1.9.12-concurrency-build.log`。安装包 `dist/Abyss-1.9.12-concurrency-delivery/Abyss-1.9.12-setup.exe`，26,398,077字节，SHA-256 `C163972EFFA1EF46DA1B76FC84539A6DBBF97E343C361CDAE9E099BD5C822BF3`。app.so SHA-256 `6FBD559AAEB3BD8666F13206A81A58F0364BE4D7FE238838D8F1B75BD5BEC674`。
- 用户授权测试后提交推送至origin并发布v1.9.12，保留旧Release。安装器未签名；完整隔离安装/升级/卸载、第二台电脑及内置Administrator浏览器修复复验仍未完成，本次并发改动不扩大此前验收结论。

## 文件预览刷新（2026-11-17）

- 1.9.13+39：文件预览顶部右侧新增刷新按钮，复用当前文件读取路径及load generation保护，更新Markdown预览/源码；图片刷新重新读取字节。保留 `SidePanelFileEdit.reload` 的dirty保护，不覆盖未保存编辑，不自动写盘。
- 定向测试刷新/Markdown回归6项及版本5项通过，相关静态分析无问题。覆盖外部改写后刷新、脏编辑保留、源码切换、文件消失后重试、图片重新读取及既有Markdown行为。未运行全套。首次较宽名称筛选额外命中旧拖放用例，在Windows出现 `/p/docs/shot.png` 与 `/p/docs\\shot.png` 路径分隔符断言失败；本次不修改无关拖放逻辑，最终限定相关测试通过。
- 完整Release/ISCC及三项独立身份检查通过，日志 `build/abyss-1.9.13-refresh-build.log`。安装器 `dist/Abyss-1.9.13-file-refresh-delivery/Abyss-1.9.13-setup.exe`，26,397,998字节，SHA-256 `AE6807AF995A44E6983E6C0673D9363AC4C89888983C2C25BBDE33391616522D`；exe版本1.9.13+39。
- 实际从新目录启动Release并查看截图，使用隔离数据及人工fixture；文件选择交互未完成，未完成真实GUI刷新按钮链路，不将启动或widget测试称为完整真机验收。测试进程正常退出，未触碰BaoCode或正式用户数据。
- 用户授权提交推送及发布v1.9.13，保留旧Release。安装器未签名；完整隔离安装/升级/卸载及另一台机器未验收，本次不扩大浏览器修复等历史结论。

## 代理团队成员删除（2026-11-17，源码验收）

- 团队成员行的归档/恢复改为删除，确认后移除该成员及其团队任务和结果记录；保留主会话原始消息、项目文件和共享CLI历史，不声称日志已物理擦除。旧归档成员可删除，旧archived数据兼容读取。
- 确认取消无副作用，异步删除期间防重复提交，持久化失败显示错误。运行中、待审批续接或已批准但尚未明确启动的成员拒绝删除；失败发送结果不解除未决续接保护，等待实际启动或内核退出后再处理。
- 账本原子保存最小删除标识，成员/任务/结果及对应extra移除；重启、迟到事件和旧历史不能重建团队记录。新发现的迟到call加入删除标识。任务树派生投影过滤已删节点及子树，最后一个成员删除也不从legacy任务回退复活；主transcript保留。
- 团队widget、账本、内核、任务展示及派工回归共40项通过，ARB资源2项通过，修改模块静态分析无问题。包含确认/取消、已归档删除、错误反馈、写入失败及重试、跨session隔离、重开账本、迟到事件和续接竞态。不跑全套、不产生真实付费调用。
- 2026-11-17用户授权提交推送并发布1.9.14+40。发版复验团队/账本/内核/派工/版本45项、ARB2项通过，相关静态分析无问题；完整Release/ISCC及独立身份检查通过，日志 `build/abyss-1.9.14-team-delete-build.log`。
- 真实Release使用新目录 `dist/Abyss-1.9.14-team-delete` 及全新隔离数据/人工35轮历史fixture：取消删除后再次打开确认，确认删除后成员消失，正常退出重启仍为空；隔离账本目标session成员0/任务0、其他session成员1、删除标识1，主JSONL仍存在。截图已查看，测试进程最后正常退出；未运行真实付费模型。
- 安装器 `dist/Abyss-1.9.14-team-delete-delivery/Abyss-1.9.14-setup.exe`，26,415,763字节，SHA-256 `72303F17CAA4483E52BD1D756D76982D11FCBB7B08E6D3581893BDB5B198CF17`，exe身份版本1.9.14+40。保留旧Release及旧包；安装器未签名，完整隔离安装/升级/卸载、另一台机器及历史Administrator浏览器问题未复验，不扩大验收结论。

## 临时聊天新建选择与删除（2026-11-18，源码验收）

- “新的临时聊天”不再确认后直接reset，而是回到现有“继承当前会话 / 开始空白聊天”选择页；显式选择状态避免被旧聊天自动恢复覆盖。仅选定后创建新对象，旧临时历史和来源关系保留，可通过历史下拉切换。
- workspace创建接口新增forceNew，默认仍保留复用语义；显式新建可多次继承同一来源，也可不带历史新建空白。chatOnly禁工具/禁子代理边界不变。多个未发送空白聊天草稿键独立且稳定，已存在的旧草稿入口继续兼容。
- 临时聊天头部新增删除按钮，确认后复用Workspace.delete停止/释放当前临时聊天并清理其数据；删除不影响来源主会话或其他临时聊天。取消保留当前聊天，删除后回到选择页；无session ID的未发送聊天清理身份映射。底层catalog删除仍沿用原有异步实现及错误处理，不承诺物理删除失败的新增可靠回执。
- scratch workspace及面板交互13项、普通新会话草稿重启回归1项、ARB资源2项通过，修改模块静态分析无问题。覆盖新建选择页不回跳、带历史/空白显式新建、保留历史、下拉选择回调、删除确认/取消、来源隔离与未发送草稿；不跑全套、不产生付费请求。
- 2026-11-18用户要求提交推送及发布，版本1.9.15+41。发版复验临时聊天与版本18项、草稿回归1项、ARB2项通过，相关静态分析无问题；完整Release/ISCC及独立身份检查通过，日志 `build/abyss-1.9.15-scratch-build.log`。
- 新目录 `dist/Abyss-1.9.15-scratch` 真实GUI使用全新隔离数据与人工35轮历史：创建空白、New回原选择页、再继承历史并显示人工内容；删除取消后记录保留，再确认后回选择页且旧空白仍在历史下拉，来源及另一主会话JSONL均保留（最终只剩原2份历史JSONL）。截图已查看，测试进程正常退出；未请求付费模型，未读取BaoCode凭据。
- 安装器 `dist/Abyss-1.9.15-scratch-delivery/Abyss-1.9.15-setup.exe`，26,407,887字节，SHA-256 `28513D4F8E8AAA3E311906EE201C723BA065C3FB7AAD1F2F7C7088625C7EA96D`，exe身份1.9.15+41。旧Release/旧包保留；安装器未签名，完整隔离安装/升级/卸载、第二台电脑及历史Administrator浏览器修复未复验。

## 临时聊天纯文本提醒与当前标签来源修正（2026-11-18，源码验收）

- 用户截图含原始DSML/function_calls/Bash文本，不是UTF-8乱码；当前协议层把上游content当普通文本，不执行该标记。chatOnly每次发送新增提醒：继承消息仅作上下文、不继续旧工具任务，禁工具/MCP/子代理，直接自然语言回答，信息不足需说明；用户明确要求解释/引用DSML仍可显示惰性文本，不做破坏性正则清洗或工具执行转换。
- chatOnly内核6项Abyss及6项默认edition通过；scratch workspace+chatOnly组合18项通过，相关内核静态分析无问题。覆盖提醒及原文保留、普通主会话不受影响、与截图相同中点DSML标记不生成工具调用、原tools/MCP/permission拒绝继续生效。旧测试固定要求Abyss hooks的断言改为edition-aware，不改变BaoCode运行配置。
- 临时聊天创建来源改为优先当前主会话，不再优先旧临时聊天origin或chooser缓存；选择页显示来源标题，页面打开后切换主标签会更新来源。已发起的异步创建仍捕获点击时来源，历史切换和删除对象不变。
- 面板3项widget回归通过，包含真实DockTab点击切换A/B再新建、chooser已开后切A/B、来源标题及origin断言，既有历史/删除用例通过。测试等待tab双击识别窗口后再断言，未使用直接activation回调代替关键主标签点击。相关4个修改模块静态分析无问题。
- 目前是提示级防误输出，不承诺所有上游必定遵守；未进行用户截图所用真实上游复验，旧会话中已经生成的DSML不会被改写。
- 用户要求提交推送发版，1.9.16+42复验临时聊天/内核/版本26项、默认edition兼容6项通过，相关静态分析无问题。Windows生成插件链接因跨路径解析错误448而失败，离线pub重建未恢复；仅在ignored生成目录以缓存文件暂存插件，使用与原Flutter一致的Visual Studio CMake 3.31 Release INSTALL完成构建，再由原打包工具检查独立身份并生成ISCC安装器。不修改依赖版本或系统安全策略。
- 新目录 `dist/Abyss-1.9.16-scratch-regression` 真实GUI使用隔离人工历史：A创建空白临时聊天后切到B，New选择页显示B；chooser打开后点击A/B主标签来源同步更新，再继承B，保存metadata的source与B的session ID一致；截图已查看，最后正常退出。未发送付费模型请求，未复验DSML真实上游输出。
- 安装器 `dist/Abyss-1.9.16-scratch-regression-delivery/Abyss-1.9.16-setup.exe`，26,406,978字节，SHA-256 `76005D52A15A9D76AFFF12FF4D30F9E8246D48A9AE515E7A21E4F628C1B7FAC0`，exe身份1.9.16+42。保留旧Release/旧包；安装器未签名，完整隔离安装/升级/卸载、另一台机器及历史Administrator浏览器问题未复验。

## 会话统筹新建与出厂默认值（2026-11-19，源码验收）

- 新增 `session_new(text, project?)`，通过现有SDK MCP/开关接线在已有可见项目中后台新建独立主会话并发送首个任务。未指定项目取调用方会话项目（找不到时仅匹配cwd），不取UI焦点；项目路径优先、名称必须唯一，拒绝未知/歧义项目及非法输入。返回现有稳定ID可继续read/send/wait，不新增自动通知或worktree/模型配置系统。
- `Workspace.startAgent(forceNew:true)` 明确强制新建，不复用临时聊天/已有草稿，不抢当前标签；其他调用默认复用行为保持。新会话沿用目标项目正常kernel/model/权限，不复制调用方临时授权，首任务注明统筹来源。短期同调用方/项目/首任务去重，并发相同调用只创建一次；取消检查在副作用前，已删除目标不复用。发送异常会告知已创建会话ID但未送达，不伪报完成。
- Abyss无配置时自动派工开启、并发默认16（仍可1–16）、会话统筹开启；显式false和已有并发3等不覆盖。统筹关闭写false，重新开启移除默认键。BaoCode默认仍统筹关闭/并发3，侧边栏子代理显示开关不改。无用户配置或凭据被复制/写入安装包。
- 24项Abyss定向测试（统筹新建/设置/chatOnly）、默认edition兼容14项通过/4项Abyss专用跳过、ARB资源2项通过，修改模块静态分析无问题。覆盖后台不抢焦点/不复用scratch草稿、caller项目优先、显式项目、歧义/非法参数、取消前零副作用、并发去重、删除目标后新建、ID后续read/send/wait、默认及显式关闭重载、16恢复默认与3显式保存。仅mock CLI执行，不跑全套或付费模型调用。
- 2026-11-19用户授权提交推送发版，并要求以后每次Release附浏览器扩展ZIP，已写入CLAUDE.md。版本1.9.17+43发版复验Abyss功能/设置/chatOnly/版本29项、默认edition兼容14项通过/4项跳过、ARB2项及扩展打包4项通过，相关静态分析无问题。
- 复用已验证Visual Studio CMake Release INSTALL及原打包工具，独立身份检查/ISCC成功，日志 `build/abyss-1.9.17-build.log`。新目录 `dist/Abyss-1.9.17-session-new`、新隔离数据没有这三个设置的显式配置，真实界面分别确认自动派工开/并发16及统筹开；截图已查看（桌面另有非本应用悬浮内容遮挡部分区域，不将被遮挡内容当本应用结果），验证进程最后正常退出。不声称已做真实付费CLI统筹新会话验收。
- 附件目录 `dist/Abyss-1.9.17-session-new-delivery`：安装器26,413,530字节，SHA-256 `A5C11855C6AFF42E4348DE982857F90E2A6B9756912A61A5CB183E798B4CF14F`；本次生成扩展 `Abyss-browser-0.1.0.zip` 59,962字节，SHA-256 `9C42991ABF2F004CB73626FADE57EC7A15354285536BB811FB2E6DF608F79F11`。ZIP完整、MV3版本/公钥存在、不含私钥，扩展ID及版本不变，旧扩展不强制重装。
- 安装器未签名；完整隔离安装/升级/卸载、另一台电脑及历史Administrator浏览器问题未复验。保留旧Release和包，不扩大定向测试结论。

## 文件面板浮动窗口（1.9.18+44，2026-11-22）

- Abyss Windows 首阶段仅文件面板：拖标签到主窗口外（或使用按钮）进入独立原生窗口。支持按原项目/会话固定、同文件多开、置顶、独立关闭和按钮回停靠；额外只读视图用于防止同文件编辑覆盖。普通未固定面板仍跟随会话。
- 新增定向多视图测试覆盖项目绑定、同文件独立范围、关闭隔离与回停靠；窗口及相关用例75项、本地化2项、扩展打包4项通过，相关静态分析无问题。旧文件树环境用例在本次及基线用同一文件树断言失败，未改该测试。
- Windows 使用隔离数据和两个人工项目，真实 Release 实际拖出、跨屏、同文件多开并移动第二个、重启确认两个原生窗口都可见且保留位置和文件；切换主会话后确认来源不变，未保存编辑可取消并在再次确认后保存回停靠，文件核对仅目标被修改，关闭浮动窗口未关闭主会话。最终截图保存在 build 目录。
- 安装器与浏览器扩展本地交付：dist/Abyss-1.9.18-file-windows-delivery，校验见同目录 SHA256SUMS.txt。未做完整安装升级卸载、其他电脑或系统验收；未提交推送或发布 Release。跨系统窗口拖回尚未实现，使用“停靠回主窗口”按钮。

## 全部 Dock 标签拖出（1.9.19+45，2026-11-22）

- 主会话和九种工具标签可直接拖出；同窗内仍使用原停靠交互。文件面板用锁图标固定当前会话，并保留只读多开。回停靠使用浮窗按钮，关闭会话浮窗也会返回主 Dock。
- 打包用的同一 Windows Release 文件在隔离数据与人工会话下实测全部十种标签拖出，并查看截图。锁定后切换会话仍显示原项目，解锁后显示所选会话的项目。会话浮窗与两个文件窗正常退出重启后恢复位置，历史、未发送草稿和文件预览仍在；会话关闭、文件和终端按钮回停靠均实测。PowerShell 提示符在跨屏拖出和停靠后仍在；未验证跨重启 PTY。
- 相关静态分析无问题；98 项定向用例、2 项本地化检查、4 项扩展打包测试通过。未运行全套，不重报预存的旧退出文案和文件树夹具失败为通过。
- 本地附件见 `dist/Abyss-1.9.19-dock-windows-delivery`。端口只验证打开面板，未验证 SSH 转发；未做完整安装升级卸载、另一台电脑及历史 Administrator 浏览器问题复验。

## 浮动文件窗口锁（1.9.20+46，2026-11-22）

- 浮动文件窗口也可使用锁图标：默认固定原会话，解锁后跟随主会话；多个窗口的锁独立，和置顶不是同一功能。回停靠保留锁定选择。
- 用户已确认 1.9.20 安装包验收通过，并授权提交、推送及发布 GitHub Release。按用户要求，此增量未另跑自动化测试或 GUI 验收；1.9.19 的运行和测试证据不计为 1.9.20 的独立验收。

## Windows 托盘注册恢复候选（1.9.21+47，2026-11-22）

- 已观察到受影响的 1.9.20 实例没有可查询的托盘图标，也无法通过托盘回调打开菜单。早期人工历史工作区出现过相同现象，旧版 1.9.17 亦有；后续诊断构建和相同流程的原版对照均正常注册，未抓到失败的注册环节。根因未证实。
- 候选版只在 Windows Abyss 启用托盘更新确认及有界重试。回执依据原生注册/更新结果；不把 Explorer 图标位置查询当回执。停用、切换状态或销毁服务时取消旧重试；BaoCode 和其他平台保留既有路径。
- 实际用打包对应的 Windows 构建冷启动 10 次（5 次人工已保存工作区与浮窗，5 次清洁数据），10 次均查到原生注册；打开托盘菜单、主窗隐藏后保留图标、托盘正常退出均通过。隔离设置文件改写触发关闭和重新注册；界面开关脚本因未获得前台未验证，不将设置文件测试冒充点击验证。
- 相关静态分析通过；默认测试版 14 项、新增 Abyss 定向重试 2 项与原生托盘图标/句柄检查通过。较广的 Abyss 组合中另有五项 mock 会话未产生预期问题/计划及一项 macOS 设置页点击越界失败；不归入通过。
- 本地附件见 `dist/Abyss-1.9.21-tray-recovery-delivery`。按用户确认的发布计划，此版本作为预发布版，不替换最新正式版 v1.9.20。未替换用户安装；待原受影响机器/工作区复核，不声称问题已根治。

## BaoCode v2.0.10 底座同步（Abyss 2.0.0+48，2026-11-29）

- 本地集成分支 `integration/upstream-2.0.10` 保留两个父提交：Abyss `bcacde74`、官方上游 `c314312ffec077b0de9d94f43492863e0df7d251`。未推进 `edition/abyss`、推送或发布。
- Abyss 继续隔离 Windows 安装、数据、凭据、CLI 配置和浏览器身份，主/子代理用外部 Claude Code CLI；Antigravity、内置内核和手机控屏不开放。SSH 文件、终端路径仍在；SSH 代理及其远端会话目录暂禁用，因为当前远端 Claude 配置与会话目录未做 edition 隔离。Windows 包附同源新编译的 Windows x64 和 Linux x64/arm64/riscv64 server；未构建 macOS 和 Windows ARM64 server。
- 定向检查：Abyss 回归组 124 项、追加组 24 项、独立托盘兜底 1 项、默认 edition 兼容组 33 项、扩展打包 4 项通过；应用库静态分析通过。原生托盘资源和句柄检查（对照 v2.0.10）通过；浏览器 host 两个 edition 的 ACL、路径重解析及 origin 检查通过。实际 Claude Code CLI 2.1.326 loopback 探针验证首次派工批准/否决与续接否决，不代表用真实上游的端到端验收。
- Windows Release 载荷用隔离人工 1.9.21 风格数据打开了历史和草稿，打开侧栏铃铛并通过索引搜到两条历史对话；实际锁定文件后切换主会话、拖出文件和会话、重启见到两个原生浮窗及草稿，并实际回停靠。确认托盘注册、原生菜单和正常退出。无托盘时保留窗口为定向测试，未注入真实 Windows 注册失败。
- Inno Setup 构建通过，安装向导已打开，未进入安装步骤；自动取消未正常退出，只结束了验收启动的安装器进程。未覆盖旧安装，未验实际安装/升级/卸载、第二台电脑、真实付费上游、手机配对与控屏或真实浏览器连通。独立 Windows x64 安装器与同构建扩展随本地交付提供。

## Antigravity ACP 独立预览（Abyss 2.0.2+50）

- 用户选择可选独立预览。Windows x64 的设置页默认关闭，确认说明后可安装官方固定版本、使用独立预览配置登录和在新的本地桌面聊天中选模。提示词引导只对话，不是沙箱或执行前门禁。宿主不提供 MCP、文件与终端能力或团队数据；对运行时主动发来的权限请求不予批准，但不能保证代理内部行为。团队受保护路径仍不开放，普通 CLI 默认不变。
- 相关静态分析无问题；Abyss 定向 171 项、默认 BaoCode 65 项通过（后一组跳过 1 项 Abyss 专属用例）；追加的传输/路由和设置复测通过。追加真实进程测试发现未登录的 `agy models` 也会返回公共目录，不能用它判定登录；改为只在同一预览配置完成显式官方 OAuth 后记录无秘密的状态标记，未登录拒绝展示选模。修复后运行时组 38 项通过（含官方 `agy` 1.5.20 在新预览目录中两次实进程握手并退出）；未登录、未提交模型请求。定向夹具验证提示词发送、只转发文本、精确选模、拒绝工具权限与禁止跨绑定恢复；不把夹具续聊算作真实模型续聊。
- 本地 Windows x64 候选由同次构建的独立扩展、安装说明和 SHA256SUMS 配套，已核对身份与校验值；同一 Release 载荷用独立数据目录实际打开主窗口和通用设置，正常退出（0）。未在独立 Windows 用户/VM 执行安装或卸载，未完成新预览配置的真实 OAuth、官方模型对话或重启续聊，故未提交、推送、创建标签或公开预发行。现有安装、原版 BaoCode 和旧包未改动。

## ACP 可发布版本：产品接线及上游阻塞（2026-11-30）

- **未发版。** 再查官方 Windows x64 稳定清单，仍为 `agy` 1.5.20，没有可以让 Abyss 验证原生派工一律在执行前受控的策略。标准 ACP 的权限请求并不覆盖所有代理内部操作；[官方 #1510](https://github.com/google-antigravity/antigravity-cli/issues/1510) 仍开放。发布许可列表为空，不使用开发 hook 替代门禁。
- 已接入正式桌面工厂、模型设置入口和受控宿主的接线。用合成的已审阅运行时与登录状态验证显式选择、精确选模确认、既有审批入口、一个活动会话的租约、排空失败后禁止再次启动。真实产品无合格运行时则只显示不可用原因，不启动 ACP，也不会把已有 ACP 会话改用 CLI。项目复用原账本和 CLI 成员执行器，SSH、临时聊天和全自动批准不开放 ACP。
- 本轮相关静态分析无问题；Abyss 139 项与默认 BaoCode 65 项通过，后者另有 1 项 Abyss 专属用例跳过。另两项实进程测试通过：官方 ACP 隔离启动/恢复（无模型流量）、真实 Claude Code CLI 成员续接（本地合成端点）。产品生产 OAuth/配置适配器需依据合格上游版本实现和复核；没有通过官方开放、安装版 GUI、安装升级/卸载或远端发布门槛，未构建新的关闭包、未提交或推送。上游出现合格版本后，用确切构建验证门禁、实际安装版登录/审批/续聊，再生成安装器与扩展四件套。

## 选配内置内核、SSH 隔离代理、手机控屏与 ACP 门禁审计（Abyss 2.0.1+49，2026-11-29）

- **执行内核策略调整：** 外部 Claude Code CLI 保持默认；用户可在设置 → 通用显式选择「内置内核（`bao_agent`）」，并通过设置 → 内置内核配置默认/追加/替换系统提示词（使用 `AppEdition.name` 身份）。Abyss 使用独立设置键 `abyss.claudeCode.core`，避免静默迁移旧版被忽略的 `claudeCode.core: builtin`；已有会话未保存内核标记时保持 CLI，新会话在首次启动后锁定执行内核并在界面标明，不随全局切换默默替换。
- **内置内核统一审批：** `bao_agent` 引擎在应用宿主 hooks 后返回 `hooks_applied: true`；Abyss 在内置内核上通过 `can_use_agent`（`agent_approval_v1`）处理 `Agent`/`Task` 审批、自动派工模型池校验与并发预约，并仅对 `SendMessage` 挂 `PreToolUse` hook，避免双弹窗同时保留成员删除/禁用/已停止/运行中门禁与账本取消同步；临时聊天保留禁工具与全拒 hook。
- **Antigravity ACP（按「统一审批后开放」门禁保持关闭）：** 现有 `AgyTransportCore` 与协议夹具不提供 `hooks_applied: true`、派工前的 `PreToolUse`、权限回复中的模型改写，亦不向 `session/new` 转发工具禁用列表；文件编辑追踪与单向 `session/update` 不能作为审批门禁。官方 `agy` 1.5.20 隔离实测确认默认会话能在没有 `session/request_permission` 的情况下启动并完成原生子代理；续接、群组及消息路径没有独立实测结论。Abyss 跳过 `adoptLegacyAgyRoot`，不读取或搬迁 `.baocode-server`。本版保持 `ProviderProtocol.agy` 关闭，不伪造 `hooks_applied`，也不提供绕过审批的独立 ACP 模式。
- **官方预声明 MCP 复测（2026-11-30）：** 在已授权隔离环境，用官方 `agy` 1.5.20、插件 `mcp_config.json` 与 `--process-per-session --agent` 启动自定义主代理，`session/new` 不注入 MCP。默认模式分别发出一次合成请求：宿主拒绝时 MCP 服务收到 **0 次**调用；宿主一次性批准时收到 **1 次**调用、返回 **1 个**合成结果；此前独立测试也确认 ACP 许可后，MCP 服务仍可独立拒绝且不生成结果。未启动真实子代理进程作为 MCP 任务。针对原生 `invoke_subagent` 的单独探测，模型表示不可用，ACP 事件和本地对话记录均未见调用；未收到运行时拒绝或有效工具清单，因此不是强制禁用证明。另在未发送模型提示的会话里收到 ACP 命令目录，其中没有 `/swarm`、`/resume`、`/switch` 或 `/conversation`；目录缺项不等于运行时拒绝。官方 [ACP 文档](https://antigravity.google/docs/cli/acp) 与 [自定义子代理文档](https://antigravity.google/docs/subagents) 也未承诺自定义主代理名单能在 ACP 中穷尽并封锁原生派工入口。原生续接、消息、Swarm、临时聊天与正式账本/模型绑定仍未验收，不开放产品入口。复现脚本见 [verify_agy_acp_mcp.py](../tool/verify_agy_acp_mcp.py)，脱敏结果见 [agy-acp-mcp-1.5.20.jsonl](agy-acp-mcp-1.5.20.jsonl)。用 Python 3.11+（`py -3 -I`）明确传入官方可执行文件、官方 manifest 和已授权的专用测试 home，仅在指定 `--live` 时发起一次真实会话测试；不要指向正常用户目录。
- **内置子代理正反对照：** 同一 `agy` 1.5.20、隔离配置、插件、默认模式及合成任务，普通主代理实际调用了一次内置 `research`（ACP 显示 `in_progress` → `completed`，本地对话记录确认 `TypeName: research`，无宿主审批；不以回显文本作证），且命令目录有 `/swarm`。切换到使用预声明 MCP 的白名单主代理后，未见原生调用或审批，模型报告不可用，命令目录也不再列出 `/swarm`。这支持白名单改变了该场景的工具可见性，不证明运行时能阻止所有调用；未执行 `/swarm`、消息唤醒或续接。结论为“原型可行、正式开关保持关闭”。
- **建议的接入顺序：** 先把 ACP 的 `request_dispatch` 作为任务提案入口，绑定 Abyss 的会话和项目，由宿主审批（含任务描述、模型下拉）、执行器、本地账本与结果返回负责真实派工。只在隔离开发环境集成，拒绝、取消或状态丢失均不得启动；在官方运行时能可靠阻断未接入的原生新建、续接、消息唤醒与 Swarm，并通过实际进程及临时聊天验证前，不允许产品会话选择 ACP。
- **原生派工运行时拦截补测（Windows 官方 `agy` 1.5.20）：** 普通 ACP 主代理加载工作区 `.agents/hooks.json` 后，`PreToolUse` 对 `invoke_subagent` 返回官方 `decision: deny`，内置 `research` 调用实际变为 `failed`，ACP 工具结果带拒绝原因，本地记录未出现子会话结果或子代理完成事件。让同一 hook 退出码为 1 时，此调用亦失败，记录为 hook 进程错误；结论只覆盖该 Windows 版本和本次故障模式。作为对照，把 hook 放进插件，并使用 `inheritCustomizations: false` 的自定义主代理显式暴露该工具：模型实际调用 `invoke_subagent`，但 hook 没有执行，工具失败是 `research` 类型未注册，不是 hook 拒绝。不可把这个插件组合当作安全门禁。官方 [hooks 文档](https://antigravity.google/docs/hooks) 说明按工具名执行前拦截；[单代理模式请求 #241](https://github.com/google-antigravity/antigravity-cli/issues/241) 和 [ACP 禁内置工具请求 #1510](https://github.com/google-antigravity/antigravity-cli/issues/1510) 仍开放。工作区 hook 能挡住已验证的入口，但不是关掉所有原生子代理的开关。组合测试还在同一 ACP 回合确认：原生 `invoke_subagent` 被工作区 hook 拒绝，预声明 MCP 经宿主批准正常收到一次调用并返回合成结果；该回合的命令目录仍有 `/swarm`，未执行它。正式启用还需由宿主控制规则与失败行为，并覆盖原生续接、消息唤醒和命令型入口。
- **Swarm、消息与直接恢复的边界复测（Windows 官方 `agy` 1.5.20）：** 隔离工作区 hook 实际拒绝了模型调用 `swarm` 的 `add` 动作，也拒绝了用 `/swarm` 发起后触发的 `add`；两例的工具结果都带拒绝原因，该会话均未生成成员表。`~/.gemini/config/hooks.json` 放在宿主专用测试 home（不使用项目 hook）也拒绝了原生 `invoke_subagent`，重启 ACP 后恢复主会话仍有效；主会话对已有合成子代理的 `send_message` 同样收到运行时拒绝。**反例：** 以实际创建的原生子会话 ID 直接调用 `session/resume`，官方 ACP 接受了它；对该子会话发送合成提示后，ACP 与本地记录均显示 `send_message` 完成，宿主 home 的 deny hook 未运行，也没有宿主审批。仅靠 hook 不是安全边界。本版继续关闭 ACP；任何后续试验应只允许 Abyss 在受控进程中通过 `session/new` 创建并记录的主会话 ID，首版禁用 `session/resume` / `session/load` 和原生团队斜杠入口，使用专用配置与新会话隔离，且必须重新验收，不接受凭历史或任意 ID 附着会话。未接入真实派工、未构建或发布新包。
- **ACP + 常驻团队开发候选（尚未开放）：** 复用上游会话/历史；宿主独立登记 `session/new` 返回的主会话 ID，恢复时同时验证归属、项目、运行时和分支，不认单独的聊天同步标记，不把无效恢复静默替换成新会话。候选复用预声明的本地 MCP、结构化任务审批和成员账本；按会话限制为一个活动任务，成员持有独立的外部 CLI 会话 ID，不出现在普通会话历史中。用 ACP 协议夹具和真实 loopback MCP 验证 `/swarm` 未发送、拒绝零执行、批准一次执行、重连原主会话；用真实外部 CLI 2.1.326 + 本地合成模型端点验证分进程续接同一成员和上下文。用官方 `agy` 1.5.20 在新隔离目录实测插件校验/安装、PowerShell 拒绝预检、ACP 握手与 `session/new`；只建立会话，不调用模型。后续官方 `agy` 无模型流量复测：同一隔离根目录关闭并重新启动官方进程后，`session/resume` 接受原会话，真实回环服务在新建和恢复时都收到 `tools/list`；PowerShell 预检同时核验原生拒绝与指定 MCP 放行。重启只允许官方生成的已知配置结构，额外 MCP/插件仍拒绝。此测试没有对话历史，不等于真实模型原样续聊；随后在专用 OAuth 测试配置完成真实链路：官方 `agy` 实际调用预声明 MCP 并到达桌面内核审批；拒绝零启动，批准只启动一次真实外部 CLI 成员（使用合成本地端点），主 ACP 回传成员结果；关闭并重建桌面内核和 ACP 进程后，原主会话回忆未重述的标记，并按原成员、原 CLI 会话 ID 和原模型续接。`ChatScreen` 组件测试实际打开现有弹窗并选择下拉模型，未验安装版 GUI。普通设置/模型入口尚未接通；仍需对最终配置证明原生派工入口及账户隔离、常规用户项目和模型路由的交付行为。保持选择器和 ACP 产品运行时关闭，不发包。
- **产品接入与发包验收进展：** 外部 CLI 成员的模型请求已接入现有本地代理，按获批模型发放单次可撤销授权，不向 ACP 或成员传通用代理令牌、上游密钥。真实 CLI 用本地合成上游验证了按同一模型和会话续接；官方 ACP 关闭默认定制后复跑已授权隔离测试，确认 MCP 提案、审批、结果回传、主会话恢复与原成员续接仍通过。此轮 122 项定向测试和相关静态分析通过。Windows x64 Release 构建及独立身份/随包载荷检查通过，用新数据目录启动并观察到 Abyss 首帧窗口；未验安装包交互，正常退出未观察到（只结束本轮启动的测试进程）。正式 ACP 门禁仍关闭：官方原生派工不存在已证实覆盖全部入口的运行时禁用机制，启动前的 hook 自检和关闭默认定制不能替代该证明；已知生成状态检查也不能证明所有定制与登录来源一致隔离。未生成或发布新的 ACP 安装器，未改已安装实例。
- **派工来源与上游禁用复核：** 预声明 MCP 除认证端点和当前回合外，校验官方请求元数据的 ACP conversation ID 必须与当前宿主登记的主会话一致；无来源、外会话、离线调用均不进入审批。保持 `session/resume` 的独立归属验证。官方 1.5.20 在合成隔离目录复核：`agy plugin disable swarm` 返回未找到内置插件；即使测试配置中登记 `enabled:false` 且关闭默认定制，目录仍展示 `/swarm`。该事实不证明命令能执行，也不构成受支持的关闭机制。收紧 HOME/CLI 定制目录的已知布局，不读账号令牌；普通产品入口仍关闭。新版启动配置的 49 项守卫/候选用例与 4 项真实 ACP/产品门禁组通过（含现有官方登录沙盒的派工、恢复和续接）。
- **ACP 工具一次性许可：** 宿主在官方 ACP 权限请求中只给当前主会话、当前提示、精确工具名与参数建立一次性入口许可。回环 MCP 收到调用时必须匹配并消费它，参数变化、来源不符、跨提示及同一提示重放均拒绝。该许可不等于派工审批，仍必须经过桌面任务审批。真实官方 ACP 复测了这条链路及主/子会话续接；随后补测同回合重复权限请求拒绝，35 项定向测试与相关静态分析通过。上游 [1.5.20](https://github.com/google-antigravity/antigravity-cli/releases/tag/1.5.20) 仍无覆盖全部原生派工的可验证开关；[单代理模式 #241](https://github.com/google-antigravity/antigravity-cli/issues/241)、[ACP 禁内置工具 #1510](https://github.com/google-antigravity/antigravity-cli/issues/1510) 仍开放。一次性许可只解决宿主 MCP 路径，不作为原生工具门禁证据；正式入口仍关闭，未新建或发布安装器。
- **最终 ACP 开放判定：不开放（2026-11-30）。** 在同一官方 1.5.20 受保护配置中，真实签入测试再次通过主会话审批（拒绝零执行、批准一次执行）、重启后原主上下文及同一外部 CLI 成员/模型续接；续接后的 `/swarm` 由宿主拦截，后续合成 `invoke_subagent` 请求确实到达官方运行时，工具错误带守卫的明确拒绝原因，未收到子代理启动事件，未增加宿主审批或 CLI 执行。单次原生调用和特定斜杠命令的拒绝不等于所有新建、唤醒、消息和群组入口均可强制统一审批；直接恢复原生子会话的隔离对照仍表明 hook 不是安全边界。产品不开放 ACP provider、会话选模或远程执行；保留外部 CLI 默认体验。开放前仍需官方支持的原生派工禁用机制或同等可验证的执行前约束，并在实际产品配置、安装版 GUI 重验。定向复核：Abyss 191 项通过（含真实 CLI loopback），另两项官方 live 各自通过；默认 BaoCode 89 项通过。旧直连 ACP Plan 测试在 Abyss 门禁下有六项失败，原样在默认 BaoCode 下通过，不计入 Abyss 通过数。相关静态分析无问题。
- **本地 Windows 候选（ACP 关闭）：** 用最新源代码构建 x64 Release，另编四个远端平台（`2.0.1.49-3e44f5497186`），在新交付目录编译 Inno Setup 安装器并校验安装器、独立扩展及说明 SHA-256；安装载荷核对了 Abyss 桌面、浏览器 host/扩展与远端服务端的独立身份。实际用同一 Windows 载荷和新数据目录打开人工项目，按快捷键进入通用设置，已查看两张截图；随包 Windows 服务端实际完成独立配置目录握手。补充定向测试：相邻功能 52 项、远端隔离 13 项、扩展 4 项通过。首轮托盘关闭时，候选与 v2.0.10 底座对照均以 `0xC000041D` 异常退出；候选崩溃栈定位到屏幕插件析构期间向已销毁的 Flutter messenger 注销消息处理器。移除析构中的注销、保留本地资源清理后，新载荷实际启动，同一托盘关闭路径正常退出（退出码 0），手机设置与控屏定向复测 24 项通过。设置操作与截图来自修复前同源 Dart 载荷；修复后实际复验主窗口与退出。未运行安装器或验证实际安装、升级、卸载、真实 SSH 主机和手机。最终四件套在 `dist/Abyss-2.0.1-closed-acp-verified-delivery`；未覆盖用户安装或旧包，未提交、推送或公开发版。
- **SSH 隔离代理与远端历史：** `bao_remote` 增加编译期 `RemoteEdition`（`-DAPP_EDITION=Abyss`），使用独立部署目录 `.abyss-server`、可执行名 `abyss-server` / `abyss-server.exe`、运行/套接字目录、ControlMaster `/tmp/abyss-ssh-$uid`、数据目录 `ABYSS_SERVER_DATA` / `.abyss-server/data`、CLI 配置 `<dataDir>/claude`（与 `<dataDir>/claude-runtime` 分离）及技能/自定义配置隔离。`RemoteHello` 返回 `edition` 与 `claudeConfigDir`，`RemoteClient.initialize` 强制核验并拒收旧版/不匹配/无隔离目录服务端；`claude/read` 校验规范路径及符号链接/联接归属；`claude/goal`、`claude/fork`、`claude/delete` 与 `DeletesScopedSessions` 按主机和项目路径绑定，不靠全局 ID 猜测删除目标。基础交付为远程外部 CLI 与独立远端历史；远程内置内核与 ACP 保持拒绝；离线随包携带同源编译的 `abyss-server-*`，不从 `dl.baocode.dev` 下载。
- **手机预览与控屏（Windows Abyss）：** 打开 `LinkHost.supportsRemoteScreen`，复用已配对设备与端到端加密，预览与控屏默认关闭且独立授权。Abyss 本轮默认关闭独立剪贴板读写 RPC（`allowScreenClipboard: false`）；同时修复控屏撤权/停止/本机输入优先/远端解绑时的按住键鼠释放，以及 Windows `updateCapture` 重启时保留本机输入优先窗口。
- **验证证据与未验证项：** 17 个修改目录/文件静态分析 0 问题；浏览器扩展测试 4/4 通过；定向回归在默认 BaoCode（137 通过 / 0 失败）与 Abyss（132 通过，另 5 项为既有的 `attention_service_test` mock 预期差异）下通过。同源编译 `abyss-server` 4 个平台（`linux-x64`、`linux-arm64`、`linux-riscv64`、`windows-x64`，版本 `2.0.1.49-7449973dafd7`；未构建 macOS 与 Windows ARM64）并实测 Windows 产物 JSON-RPC 握手隔离与拒绝 `builtin`/`agy`/越界读；真实 `claude-2.1.326.exe` loopback 探针（allow/deny 均退出 0）与真实 `bao_agent` 内置内核 loopback 探针（`coreSystemPrompt` 替换 + 单次 `can_use_agent` 拒绝）通过；Windows Release 打包、`bao_screen` C++ 编译、全产物独立身份检查与 Inno Setup 安装器通过；隔离启动新包验证窗口身份（`Abyss.OpenRequests=1`、`BaoCode.OpenRequests=0`）与首帧绘制正常。因当前桌面会话无可用交互截屏句柄（`CopyFromScreen`/`ImageGrab` 失败），交互截图与界面点击、真实 SSH 远端主机连通、真实手机配对控屏、覆盖升级安装/卸载均标为**未验证**。本地四件套交付于 `dist/Abyss-2.0.1-builtin-ssh-mobile-delivery`，未提交、推送或公开发版。
