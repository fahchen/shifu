# Pi 的状态、Hook 与生命周期

以 Pi `v1.6.0`（`faac585884ae`）的 TypeScript 为实现依据，并以官方扩展文档核对公开契约。Pi 将实时 Agent 状态、会话历史和一次交互的调度分给不同组件。对 Shifu 最有参考价值的是开始和结束边界的职责，以及 Hook 如何表达观察、变换和续跑。[Pi 扩展文档 · Lifecycle Overview](https://docs.pi.dev/latest/extensions#lifecycle-overview)

## 状态归属

| 所有者 | 状态 | 关键行为 |
| --- | --- | --- |
| `Agent` | 公开 `AgentState` 包含 transcript、模型、推理级别、工具、流式消息、执行中的工具 ID 及错误。私有 `activeRun` 持有 Promise 和 AbortController | 处理事件时先更新状态，再依订阅顺序等待监听器。底层 Run 自己负责互斥、取消和清理 |
| `runLoop` | 当前请求上下文、待注入消息、上一个完成 Turn、是否自然或显式继续 | 通过函数局部变量和 `await` 推进模型与工具阶段。源码把控制状态分散在调用栈和运行期字段中 |
| `AgentSession` | 外层活动、取消、重试、压缩、结束 Hook 调度、等待 idle 的 Promise，以及用于 UI 的排队状态 | 一次外层活动可驱动多次底层 `Agent.prompt` / `Agent.continue`。扩展收到的 `turnIndex` 在每次底层 `agent_start` 归零 |
| `SessionManager` | JSONL Session Entries 及其内存索引。Entry 以 `id` / `parentId` 形成历史树，leaf 标识当前分支头 | 追加记录后推进 leaf。从分支历史构建当前上下文，纳入压缩及上下文编辑 |
| 扩展实例 | 工厂闭包里的缓存、连接和临时状态。需恢复的扩展数据可用 `pi.appendEntry` 明确写入 Session | `session_start` 可读取当前分支 Entries 恢复；`session_shutdown` 用来释放实例持有的资源 |

[AgentState](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/types.ts#L382-L420) · [Agent 运行期状态](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent.ts#L182-L224) · [Agent Loop 局部状态](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent-loop.ts#L179-L193) · [AgentSession 状态](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L409-L467) · [Turn 索引](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L1372-L1389) · [Pi 扩展文档 · State Management](https://docs.pi.dev/latest/extensions#state-management)

### 内存、持久化与恢复

- 普通消息路径在 `message_end` 时先进入 `Agent.state.messages`。Session 层处理扩展对消息的同角色改写，通知订阅者，随后追加 Session Entry。扩展的 `turn_end` 边界发生得更晚，可以引用已经追加的模型及工具结果 Entry IDs。Shifu 的顺序相反：Entry 先写进 Tape，新的 Session 才生效。[Agent 状态更新](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent.ts#L575-L621) · [Session 消息追加](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L1211-L1237) · [Turn 结束边界](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L911-L959)
- Session 文件按需创建，后续逐条追加。写入抛错时，`SessionManager` 回退该条的内存索引和 leaf。重开时 SDK 从当前分支投影构建新 Agent 的上下文，并据设置与可用性恢复模型等配置。运行期 Promise、取消句柄、流式缓冲和待处理队列由新实例重新建立。leaf 是分支头。Shifu 的 Tape 上可以有几条线，每条线有自己的 Session，见 [fork 和 rewind](../architecture/forks.md)。[文件追加与内存回退](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/session-manager.ts#L1180-L1213) · [分支投影](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/session-manager.ts#L1488-L1517) · [SDK 恢复](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/sdk.ts#L209-L228)
- `pendingToolCalls` 在 `tool_execution_start` 加入 ID，在 `tool_execution_end` 删除。后者先于对应工具结果的 `message_end`，因此集合归零早于工具结果的持久化。Shifu 以 `call_finished` 写进 Tape 为准，之前调用都算没结束。[工具执行状态](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent.ts#L590-L601) · [工具结果事件顺序](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent-loop.ts#L924-L951)

## Hook 契约

`pi.on(event, handler)` 将处理器挂到扩展实例并返回取消注册函数。派发使用当前处理器列表的快照，按扩展加载顺序、再按扩展内注册顺序等待执行。结果及异常语义由各事件决定。[注册](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/extensions/loader.ts#L281-L297) · [通用派发](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/extensions/runner.ts#L1107-L1135) · [Pi 扩展文档 · Handler Composition](https://docs.pi.dev/latest/extensions#handler-composition)

| 行为 | 代表 Hook | 语义 |
| --- | --- | --- |
| 通知 | `agent_start`、`agent_end`、`tool_execution_end` | 观察已发生的阶段。普通派发报告单个 handler 的异常后继续 |
| 链式变换 | `context`、`context_with_system`、`message_end`、`tool_result`、`before_provider_request` | 后一个 handler 看到前面的变更。请求上下文变换作用于本次请求，最终消息改写则参与 transcript 写入 |
| 拦截 | `input`、`session_before_switch`、`tool_call` | 已处理、取消或阻止可以短路。`tool_call` 在参数验证之后运行，处理器抛错会阻止执行并形成错误工具结果 |
| 提议后续动作 | `turn_end`、`agent_before_settle` | 后一个 handler 看到当前 Entries 草稿、重建后的上下文预览及续跑决定，可返回替换后的草稿或决定 |

[消息与工具结果变换](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/extensions/runner.ts#L1162-L1257) · [工具调用拦截](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/extensions/runner.ts#L1260-L1277) · [请求上下文与 payload 变换](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/extensions/runner.ts#L1312-L1407) · [工具调用异常收敛](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent-loop.ts#L734-L778)

### 续跑 Hook 的草稿边界

`turn_end` 与 `agent_before_settle` 共用 `emitBoundary`。每个 handler 可返回 Entries 与 `continue`，runner 用当前草稿重算上下文。中间草稿无效时会报告错误，后续 handler 仍可修正。最终草稿无效时丢弃草稿和续跑决定。草稿类型包括扩展记录、自定义消息、上下文编辑和压缩。[草稿类型](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/extensions/types.ts#L1022-L1058) · [草稿派发](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/extensions/runner.ts#L1047-L1095)

校验过的草稿由 Session 层逐条追加，随后刷新上下文，再发出 Entry 通知。续跑还要检查下一次请求是否有可用上下文。逐条追加保留各次写入的边界。Shifu 把一条消息产生的 Entries 整组写入，要么全有，要么全无。[上下文校验与追加](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L1052-L1093) · [Pi 扩展文档 · Agent Events](https://docs.pi.dev/latest/extensions#agent-events)

## 生命周期

### 一次用户交互与底层 Run

1. 用户输入先经过命令分流与 `input`，再展开适用的技能及模板，随后进入 `before_agent_start`。Session 从准备阶段就算忙碌，期间的用户消息可进入本次活动的队列。
2. `Agent.prompt` 启动底层 Run，发出 `agent_start`，进入一个或多个 Turn。模型调用和工具批次位于 Turn 内。底层 Run 终止时发出 `agent_end`。
3. Session 层检查重试、压缩、最终尝试恢复及新增消息。若有后续工作，可用 `Agent.continue` 再开底层 Run。
4. 当 Session 原本准备停止时，执行 `agent_before_settle`。它可产生新上下文和续跑请求，所以一次外层活动可能多次经过这个边界。已请求取消时跳过该边界；若在 handler 执行期间取消，有效草稿仍可写入，但取消续跑。
5. 外层活动结束时发出 `agent_settled`。该事件的 handler 发起的受支持的新工作延后至所有 settled handlers 结束。此时 `isIdle` 可能已为真，先前挂起的 idle 等待仍由收尾流程统一检查并唤醒。

若开始前的 `_prepareRun` 已抛错，Session 会直接清理忙碌标记并返回错误，这条路径在发出 `agent_settled` 的 `finally` 之前退出。

[Pi 扩展文档 · Lifecycle Overview](https://docs.pi.dev/latest/extensions#lifecycle-overview) · [Session Run 启动与结束循环](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L1952-L2001) · [结束前续跑](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L2064-L2123) · [最终收尾与延后工作](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L1143-L1165)

### Turn 内的顺序

| 阶段 | 关键顺序 |
| --- | --- |
| 请求前 | `turn_start` → 准备请求与注入待处理消息。请求上的扩展顺序为 `context` → `context_with_system` → provider headers → provider payload → 响应及流事件。provider Hook 是否触发取决于 transport |
| 工具执行 | `tool_execution_start` → 参数验证 → `tool_call` → 执行与增量更新 → `tool_result` → `tool_execution_end` → 工具结果消息。未知工具和无效参数提前结束，阻止或取消也可跳过执行 |
| 收尾与下一轮 | 正常路径等工具批次返回后执行 `finishTurn`，随后发出底层 `turn_end`。编码 Agent 把扩展的 `turn_end` 接在 `finishTurn` 中。底层循环再根据工具、`steering`、`followUp` 和显式继续决定下一步 |

`steering` 用于下一次模型响应前的消息注入，`followUp` 在底层循环原本要停止时才读取。两条队列默认每次取一条，也可配置批量读取。它们表达用户消息的调度时点。Shifu 只有一条队列，下一个 Run 开始时全部拿走，要不要打断由应用决定，见 [Run 和输入](../architecture/runs.md)。[队列默认值](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent.ts#L149-L179) · [队列初始化](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent.ts#L249-L256) · [Turn 与队列检查](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent-loop.ts#L184-L329) · [Pi 扩展文档 · 请求与工具 Hook](https://docs.pi.dev/latest/extensions#lifecycle-overview)

### Session 与扩展实例

启动时加载扩展实例，随后发出 `session_start` 并发现扩展资源。切换或 fork 可在 `session_before_switch` / `session_before_fork` 取消。成功更换 Session 时，旧实例先收到 `session_shutdown`，新实例再收到 `session_start`。`reload` 也重建扩展运行时。压缩和树导航在现有 Session 生命周期内各有前置及结果事件。扩展资源的生命周期因此覆盖多次用户交互。 [Pi 扩展文档 · Session Events](https://docs.pi.dev/latest/extensions#session-events) · [Session 切换与 fork](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session-runtime.ts#L150-L246) · [扩展重新加载](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L3833-L3876)

## 对 Shifu 的参考

研究时留下的问题，现在的答案是：

- **Run。** Shifu 的 Run 是一次模型请求加上它要的工具，相当于 Pi 的一个 Turn。Tape 上有开始和结束两条记录。整件事没有名字，对应 Pi 的 `agent_settled` 的是空闲通知。见 [Run](../architecture/runs.md#run)。
- **Hook。** Shifu 没有按开始或结束触发的 Hook。提出后续动作用 `propose`，变换用 `prepare_entry`，拦截用 `check_entry`，通知由应用用 `subscribe` 接收。`agent_before_settle` 由 `propose` 代替。
- **执行意图。** 模型请求和工具的意图都先写进 Tape，再执行。

对照 [Shifu 设计总览](../architecture/README.md)。本研究依据静态源码与公开文档，复核了 [Pi 边界测试](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/test/suite/agent-session-boundaries.test.ts#L269-L438) 中的续跑及收尾用例。
