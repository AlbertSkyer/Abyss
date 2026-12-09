# 工单调度布局预设设计文档（Dispatch Hub Layout Preset）

## 1. 背景与目标

为了在 Abyss 中快速验证“**1 个轻量总控入口（Router）+ 后台异步工单/Worker 执行 + 集中验收 + 缓存/费用可观测**”的工作流，本文档定义一个新的**内置 Dock 布局预设**（暂定名：**工单调度** / `Dispatch hub`）。

本次改动聚焦于**固定窗口组合与可验证闭环**，不推倒重写底层会话或代理引擎，完成后可直接通过协作会话（GPT / DeepSeek）实现并投入真机验证。

---

## 2. 推荐的固定窗口组合（三栏居中版）

> **设计更新（2026-12-09）**：原两栏方案（`main-chat` 偏左）长时间注视左侧不够符合人体工学；现升级为 **「左输入 → 中主控 → 右验收」的三栏居中布局**，主对话自然落在屏幕正中央，信息流从左到右一气呵成。

### 视觉布局草图

```text
+--------------------+----------------------------------+----------------------+
|   [任务/工单] (左)  |                                  |  [变更验收]    (右上) |
|                    |                                  |  - changes (默认激活) |
|  - dispatch (默认)  |         main-chat (中央)         |                      |
|  - stash           |                                  +----------------------+
|  - agents          |   唯一高频交互入口 (Router 总控)   |  [费用/团队]   (右下) |
|                    |   - 提新需求 / 拆工单             |  - usage (默认激活)   |
|  (上下滑动看进度)   |   - 派发协作会话 / 确认入队       |  - team              |
+--------------------+----------------------------------+----------------------+
       ~24%                         ~47%                         ~29%
```

### 各区域职责

- **左栏（约 24%，输入与进度观察）**：
  - `dispatch`（默认激活）：纵向滚动的任务卡片流水线面板，一眼扫清所有任务的研发阶段、等待原因与唯一主操作按钮（附 1 秒提交推送确认窗）。
  - `stash`：便签/工单收件箱，编辑与排序不误触发执行。
  - `agents`：实时查看后台协作会话 / 子代理的运行状态与进度。
- **中栏（约 47%，绝对视觉中心 `main-chat`）**：唯一高频入口，平视屏幕正中央。只在这里聊方案、拆工单、看汇总、派发协作会话，不亲自背大段源码和编译日志。
- **右栏（约 29%，验收与成本观察）**：
  - **右上 `changes`**（默认激活）：在左栏任务卡片点击「审 Diff 并交付」后，直接在右侧展开改动列表与 Diff 做集中验收。
  - **右下 `usage`（默认激活）+ `team`**：角落余光随时核对缓存命中率、`cache_write` 占比与费用，大任务时切换 `team` 观察多代理协同。

### 布局树结构（`buildDispatchDockPreset`）

- 顶层水平 `DockSplit(ratio: 0.24)`：
  - `first`：`DockTabs(groupId: 'dispatch-left', orderedPanelIds: ['dispatch', 'stash', 'agents'], active: 'dispatch')`
  - `second`：水平 `DockSplit(ratio: 0.62)`（约占总宽 `0.76 * 0.62 ≈ 47%` 与 `29%`）：
    - `first`：`DockTabs(groupId: 'dispatch-main', orderedPanelIds: ['main-chat'], active: 'main-chat')`
    - `second`：垂直 `DockSplit(ratio: 0.55)`：
      - `first`：`DockTabs(groupId: 'dispatch-changes', orderedPanelIds: ['changes'], active: 'changes')`
      - `second`：`DockTabs(groupId: 'dispatch-usage', orderedPanelIds: ['usage', 'team'], active: 'usage')`

---

## 3. 两个可选实现档位（待审阅选择）

### 档位 A：最小可行（推荐用于最快验证）
- **范围**：完全复用现有 `dockDefaultPanelIds` 里的内置面板，不新增 Dock 面板类型。
- **窗口组合**：
  - 左侧/主区：`main-chat`
  - 右上：`agents`（默认激活）+ `changes`
  - 右下：`usage`（默认激活）+ `team`
- **优点**：改动极小、风险低、零 UI 重构，适合最快上线跑真实验证。

### 档位 B：完整工单闭环（接入 Stash 为 Dock 面板）
- **范围**：在档位 A 基础上，将现有 `Stash` 视图作为标准面板 `'stash'` 注册进 Dock 系统。
- **窗口组合**：
  - 左侧/主区：`main-chat`
  - 右上：`stash` + `agents`（默认激活）+ `changes`
  - 右下：`usage`（默认激活）+ `team`
- **优点**：工单列表、后台进度、变更验收全部固定在同一套布局内，最贴合 SuperAgent + Swarm 整合形态。
- **注意**：需核对 `StashPanelView` / `StashView` 在 Dock 窄栏宽度下的自适应布局与 `PanelKind` 浮窗转移逻辑。

---

## 4. 代码改动清单（供 GPT / DeepSeek 协作会话执行）

### 必改文件（档位 A & B 通用）

1. **`lib/workbench.dart`**
   - `_dockWindowItems()`（约 L5520–L5533）：在内置布局预设菜单项（`dockFocusLayout`、`dockTeamLayout`、`dockDevelopLayout`）附近新增 `dockDispatchLayout` 入口，调用 `_applyDockPreset('dispatch')`。
   - `_applyDockPreset(String preset)`（约 L5559–L5582）：新增 `else if (preset == 'dispatch')` 分支，使用 `DockController` 构造预设布局树：
     - 打开 `agents`、`changes`（档位 B 同时打开 `stash`），保持在右侧上部同一 Tab 组，默认激活 `agents`。
     - 打开 `usage`、`team`，通过 `move(..., target: 'agents', side: DockSide.bottom)` 放至右侧下部同一 Tab 组，默认激活 `usage`。
     - 保持 `main-chat` 在主区激活。

2. **多语言文案**
   - `lib/l10n/app_zh.arb`：新增 `"dockDispatchLayout": "工单调度"`（档位 B 同步新增 `"dockStash": "暂存工单"` 或复用现有 Stash 文案）。
   - `lib/l10n/app_en.arb`：新增 `"dockDispatchLayout": "Dispatch hub"`。
   - 重新生成 `lib/l10n/app_localizations*.dart`（`flutter gen-l10n`）。

3. **定向测试**
   - 检查并更新 `test/window/dock_panels_transfer_test.dart`（若涉及 `dockDefaultPanelIds` 变更）。
   - 新增针对 `dispatch` 预设的单元测试，断言：
     - 生成的 `DockNode` 树包含预期面板 ID 与上下/左右分屏结构；
     - `toJson()` / `fromJson()` 往返无损；
     - 原有 `focus`、`team`、`development` 预设行为不受影响。

### 额外改动（仅档位 B 需要）

4. **`lib/workspace/dock_layout.dart`**
   - `dockDefaultPanelIds`（L9–L21）：新增 `'stash'`。
5. **`lib/workbench.dart`（面板注册与渲染）**
   - `_dockTitle(String id)`（约 L5632）：处理 `'stash'` 标题。
   - `_buildDockPanel(String id)`（约 L5652）：为 `'stash'` 挂载嵌入式 Stash 视图组件，并处理脱离为独立浮窗时的 `PanelKind` 映射（如有）。

---

## 5. 验收标准

### 代码与界面验收
- [ ] 布局菜单（同“专注对话 / 多代理协作 / 开发工作区”）中正常显示新预设入口（中英文均正常）。
- [ ] 点击新预设后，窗口准确切换为主区 `main-chat` + 右上（`agents` / `changes` [+/ `stash`]）+ 右下（`usage` / `team`）的固定组合。
- [ ] 不影响用户已保存的自定义布局，且支持“重置布局”和“保存当前布局”。
- [ ] 定向 `flutter test` 与 `flutter analyze` 针对改动文件全部通过。

### 模式验证剧本（上线后实测）
用该固定布局连续跑 3 个真实任务（2 个零碎独立任务 + 1 个较大多步任务），记录：
1. **缓存与费用**：在右下 `usage` 面板核对各会话缓存命中率与 `cache_write` 占比，对比之前常驻代理模式。
2. **切窗成本**：统计完成 3 个任务期间，是否几乎全程只需停留在 `main-chat` + 右上 `changes` 验收。
3. **收口体验**：任务完成后归档/关闭 Worker 会话，确认无遗留长上下文常驻消耗。

---

## 6. 待审阅确认项

1. **预设命名**：菜单中叫 `工单调度`（`Dispatch hub`）、`调度工作台` 还是其他名字？
2. **实现档位**：先做 **档位 A（最快落地验证）**，还是直接做 **档位 B（顺手把 Stash 接入 Dock）**？
3. **右下默认 Tab**：默认高亮 `usage`（盯费用和缓存）还是 `team` / `plan`？
