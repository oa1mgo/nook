# Peek Agent 实时状态 — 实施 Plan

> 上游 spec：[`2026-12-01-peek-agent-live-status.md`](2026-12-01-peek-agent-live-status.md)（v4，agent-ex 终审 APPROVE）
> 基线：连体 peek / 完成 peek（会话标题 + 绿勾）/ 单行音乐 peek / permission debounce 已实现并在 main 工作区（未提交）
> 本 plan 只覆盖 spec 尚未落地的部分：Agent live 状态 + 多 Agent 轮换

## 0. 产物清单

| # | 文件 | 动作 |
|---|---|---|
| 1 | `Nook/Core/PeekStatusResolver.swift` | 新增 |
| 2 | `NookTests/PeekStatusResolverTests.swift` | 新增 |
| 3 | `Nook/Core/NotchActivityCoordinator.swift` | 加 `updateLiveAgentPeek(message:provider:)` |
| 4 | `Nook/UI/Views/NotchView.swift` | cursor、onChange 接线、⌃⌘K 轮换、`+N` 渲染、抑制临时 peek、面板打开清理 |

不需要改 pbxproj（`Nook/`、`NookTests/` 都是 PBXFileSystemSynchronizedRootGroup）。

## 1. 步骤

### Step 1 — `PeekStatusResolver`（纯函数 + 单测先行）

新增 `Nook/Core/PeekStatusResolver.swift`：

- `describe(_ session:) -> String`
  - approval 两态 → `"Waiting for approval"`（用 `phase.isWaitingForApproval || phase.isWaitingForTerminalApproval`，禁止 `==`）
  - `.compacting` → `"Compacting…"`
  - `.processing` + `toolTracker.inProgress` 非空 → 取 `startTime` 最新的 tool，按动词表映射（Bash→`Running command`、Edit/Write/MultiEdit/NotebookEdit→`Editing file`、Read→`Reading files`、Grep/Glob→`Searching`、Task→`Delegating`、WebFetch/WebSearch→`Browsing`、其他→`Running <name>`，name 截断 12）
  - `.processing` 无 tool → `"Thinking…"`
  - 其余 phase 不覆盖（不可达）
- `activeSessions(in:) -> [SessionState]`
  - 过滤 `processing / compacting / 两个 approval 态`
  - **approval 置顶**；组内 `lastActivity` 倒序；tie-break：provider 优先级 → `stableId`
- `current(in:cursor:) -> Target?`：空→nil；cursor 命中→该会话；否则第一个
- `next(in:cursor:) -> Target?`：cursor 命中→下一个；**已在队尾→nil**；cursor nil/失效→第一个
- `struct Target { let session: SessionState }`（不要 activeCount）
- 全部 internal，禁止 private/fileprivate

同时写 `NookTests/PeekStatusResolverTests.swift`（spec §5 的 5 组用例：describe 可达态、tool 映射、排序/过滤、current、next）。

**验证**：`xcodebuild test ... -only-testing:NookTests/PeekStatusResolverTests`

### Step 2 — Coordinator 增量更新 API

`NotchActivityCoordinator.swift`：

```swift
/// 仅用于 live peek：就地更新文案与 provider，不重放出现动画，
/// 也不重置自动收回计时（保留原始 3s 截止时间）。
func updateLiveAgentPeek(message: String, provider: SessionProvider?)
```

- 只改 `message` / `provider`，保留 `show / type / icon("cpu") / duration`
- 写入时用内部标志跳过 `didSet → schedulePeekHide()`，避免文案刷新把收回时间往后推
- 不新增 `PeekNotification` 字段

### Step 3 — NotchView 接线

3.1 新增 `@State private var livePeekCursor: String?`

3.2 判定：

```swift
private var isLiveAgentPeek: Bool {
    let peek = activityCoordinator.peekNotification
    return peek.show && peek.type == .agentStatus && livePeekCursor != nil
}
```

3.3 抑制临时 peek（spec §4.3）：

- `handleTrackChange`（切歌自动音乐 peek 的入口）与 `showAgentCompletionPeek` 开头加 `guard !isLiveAgentPeek`
- `handleTogglePeek` 不加（1/2/3 分支互斥，加了就是死条件）

3.4 刷新（扩展已有 `.onChange(of: sessionMonitor.instances)`，约 265 行，不新挂）：

- 仅当 `isLiveAgentPeek` 时处理
- `current(in:cursor:)` 为 nil → `hidePeek()` + cursor = nil
- 否则 `message/provider` 任一变化 → `updateLiveAgentPeek`（不比较 sessionId/activeCount，结构体没这两个字段）
- cursor 自身变化不算变化（避免轮换瞬间被旧值覆盖）

3.5 ⌃⌘K（`handleTogglePeek`）：

1. `isLiveAgentPeek` → `next(in:cursor:)`；有值 → show（`duration: 3.0, persistent: false, icon: "cpu"`）+ 写 cursor；nil → `hidePeek()` + cursor = nil
2. 其他 peek 显示中 → `hidePeek()`
3. 未显示 → `current(in:cursor: nil)`；有值 → show + 写 cursor；否则走现有音乐 / fallback 分支

注意：`showPeek` 默认 icon 是 `checkmark.circle.fill`，live 必须显式传 `"cpu"`，否则被 §4.6 的完成态判定误画绿勾。

3.6 面板打开清理：

- `.onChange(of: viewModel.status)`：进入 `.opened` → `hidePeek()` + cursor = nil
- 理由：peek 视图 guard 是 `status == .closed`，show 状态会残留，重开时复活

### Step 4 — `+N` 渲染

`peekStatusRow` 的 provider 分支：

```
[AgentIcon 12]  +2（9pt, white 45%）   Running command
```

- `+N` 的 N = `activeSessions(in: sessionMonitor.instances).count - 1`，`> 0` 才显示
- `+N` 与图标固定宽度、不参与截断；文案 `lineLimit(1) + truncationMode(.tail)`
- 与完成 peek 的右侧绿勾互不冲突（绿勾只在 `icon == "checkmark.circle.fill"` 时出现）

### Step 5 — 验证

```bash
# 1. 构建
xcodebuild -project Nook.xcodeproj -scheme Nook -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath build/TmpDerived build

# 2. 单测
xcodebuild test -project Nook.xcodeproj -scheme Nook -configuration Debug \
  -derivedDataPath build/TestDerivedData -destination 'platform=macOS' \
  -only-testing:NookTests/PeekStatusResolverTests
```

手动项按 spec §5（单 Agent 实时切换且 3s 自动收回、双 Agent 轮换 + 队尾关闭、live 期间切歌/完成不弹临时 peek、面板打开后不残留、无 Agent 时音乐进度条、完成 peek 会话标题 + 绿勾）。

## 2. 风险 / 边界

| 风险 | 处理 |
|---|---|
| `Task`/`.onChange` 高频触发导致文字闪动 | Step 3.4 只比较 message/provider，值未变不写 |
| cursor 指向的会话结束 | `current`/`next` 失效回退到列表第一个，不崩溃 |
| opencode approval 600s 后转 idle | 上游行为，spec §4.2 已注明；peek 随活跃集合消失而隐藏 |
| 单个 Agent 按 ⌃⌘K 两次即关 | 预期行为（`next` 队尾返回 nil） |
| vibe 模式音乐卡片与 Agent 并存 | ⌃⌘K 活跃 Agent 优先（spec §4.3），属刻意变化 |

## 3. 提交策略

- 当前工作区已累积：peek 视觉/会话信息/permission debounce + 本 plan 的 4 个文件
- 普通项目：英文 commit、无 AI trailer
- 建议拆两个 commit：
  1. `feat(notch): show live agent status and session info in peek`（Resolver + Coordinator + NotchView + tests）
  2. `fix(notch): debounce permission auto-expand for instant replies`（NotchView 250ms + 权限 spec 补丁）
- 提交信息需你确认后再执行；push 另行确认
