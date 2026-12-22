# 事件溯源框架设计

Agent 持有一等 Session，Tape 保存可恢复的历史，插件决定何时发起模型请求。本文记录运行时的所有权、提交边界、恢复语义和 Run / Turn 调度提案。

## 已确认的约束

- **Entry-first。** 每条未确认的已提交 Entry 独立运行一次完整 Agent Loop。先应用 Entry，再执行业务逻辑和插件 Hook，故本轮读取的 Session 已包含该 Entry。
- **Session 是 Agent 的一等状态。** 跨 Agent 重启需要保留的业务状态，必须能从 Tape Entries 确定性重建。任何持久化状态变更都必须留下足以恢复该变更的 Tape 记录。
- **Run 跨重启恢复。** Session、Run 和 Turn 都从 Tape 恢复到同一个持久 cursor。Agent 重启后恢复同一个未结束的 Run，从中断的 Turn 继续。一个 Turn 包含多次 Agent Loop 处理，具体接续点取决于已提交的记录和 Task 恢复规则。
- **Session 通过 Event 写入。** 插件提出业务 Event。Event 提交为 Tape Entry 后，消费该 Entry 时才更新 `session.data`。本轮后续 Hook 读取当前已应用的 Session，也可显式读取本轮拟提交的 Events。
- **衍生 Events 与消费进度原子提交。** 一轮对 Entry 的处理将衍生 Events 追加至 Tape，并在同一事务内 Ack 当前 Entry。
- **业务能力由插件提供。** LLM 插件在 Loop 完成后的阶段决定是否发起请求。调用策略由插件掌握，Loop 完成仅提供调度时机。
- **用户消息路由由应用层决定。** 新消息是作为 `steering` 注入当前 Run，还是排队等待后续处理，由应用实现决定。运行时按应用给出的操作推进。

## 运行时分层提案

| 组件 | 职责 |
| --- | --- |
| Agent GenServer | 持有 Session，串行处理 Mailbox，协调插件生命周期与提交 |
| Agent Loop 插件 | 决定如何处理 Message 或 Entry、调用哪些能力，以及何时继续 |
| 能力插件 | 通过插件 Context 提供服务并声明依赖，例如 LLM、Tool、Memory、Policy |
| Session | 提供当前业务状态与访问其 Tape 历史的入口 |
| Tape Store | 追加及按位置读取 Entries，提供消费进度与追加的原子提交，可选用 Snapshot 加速恢复 |

该分层借鉴 Cordis 的共享 Context、服务依赖及随插件生命周期清理注册的方式。具体业务能力和存储实现可替换，顺序执行、状态所有权和提交边界由最小 OTP Kernel 协调。[DeepSeek Harness Cordis 教程](https://deepseek-harness.github.io/deepseek-harness/develop/cordis-tutorial/)

### 状态与术语

| 名称 | 语义 |
| --- | --- |
| `session.tape_id` | 当前 Session 对应的 Tape 标识 |
| `session.data` | Agent 业务逻辑读取的当前状态，可从 Tape 重建 |
| `session.position` | 当前 Session 已应用的 Entry 位置，由框架维护 |
| `assigns` / `plugin_assigns` | Agent 运行期状态和插件私有运行期状态，无跨重启恢复要求 |
| Tape head | Tape 最新已提交 Entry 的位置，可能领先于已消费位置 |
| Subscription cursor | 已持久化的消费进度，在 Ack 提交成功后推进 |

Message 是进入 Loop 的输入，例如用户输入或异步 Task 的完成通知。Event 表示要记录的事实，经提交后成为 Tape Entry。Effect 指外部操作，例如调用模型 API 或启动 Task。持久化请求意图与实际发出请求发生在各自的边界上。

## Loop 与恢复

外部 Message 进入 Loop，插件提出 Events，经 `before_commit` 后提交为 Entries。消费 Entry 时，顺序如下。

1. 检查 Session 对应当前 Entry 之前的 Tape 前缀。以位置 N 为例，应用前 `session.position` 应为 N−1。
2. 以确定性状态转移应用 Entry N。讨论用 `apply_event/2` 表示这一计算，它只返回新的 Session Data。
3. 以位置 N 的 Session 运行 Loop 策略和插件 Hook，收集衍生 Events，再运行 `before_commit`。每条 Entry 本身就有一轮 Hook。
4. 在一个事务内追加衍生 Events 并 Ack N，再继续处理下一条 Entry。讨论沿用提交失败时交由 Supervisor 重启的策略。

Entry N 应用后、事务提交前，本轮 Session 已到 N，持久 cursor 仍在 N−1。Loop 中的强一致性指业务逻辑读取的状态精确对应当前 Entry 的 Tape 前缀。Tape head 可继续领先于 cursor。

重启时，先用纯状态转移恢复至持久 cursor，再让其后的未确认 Entries 进入同一套完整 Loop。若已有位置 10 的 Snapshot、cursor 为 13、Tape head 为 14，则依次纯应用 11 至 13，再完整处理 14。已确认历史的恢复只执行状态转移。若 14 的提交失败，恢复后会再次处理 14。原子提交防止同一已确认 Entry 再次成功提交衍生 Events。

### 事务边界与恢复承诺

事务以单条 Entry 的消费为单位。Run 和 Turn 跨多个事务推进。处理未确认 Entry 的代码可能重跑，已提交的推进决定只生效一次。

- **Turn 推进。** 继续、暂停或结束的决定先提交到 Tape，再据此行动。若当前 Entry 足以做决定，就把决定作为衍生 Event 与该 Entry 的 Ack 一起提交。若还需新的输入或工具结果，等相应 Entry 到达后再判断。
- **外部调用。** 先提交请求意图和稳定的调用 ID，再发出模型或工具请求。执行请求和等待 Task 结果均在 Tape 事务之外。等待期间 Agent 继续处理 Mailbox，结果返回后由 Agent 单独提交结果 Entry。恢复时复用已提交的结果。若调用可能已发出但结果尚未提交，优先查询原调用。接口具备安全重试契约时，沿用同一调用 ID 自动重试。结果仍未知且无法安全重试时，暂停在当前 Run 和 Turn，等待结果确认或明确的处理指令。调用 ID 用于关联请求和结果，外部执行的去重保证取决于接口契约。
- **Run 结束。** 结束记录提交到 Tape 后，Agent 发出进程内 `agent_settled` 通知。需要跨重启可靠执行的收尾动作，应持久化自己的执行意图。

#### 工具调用的 Tape Entries

工具调用统一通过 Task 异步执行，所有工具都可以跨 Turn。调用方可以等待结果，依赖该结果的后续动作随之等待。Agent 在此期间继续消费 Mailbox 和 Tape。

提交调用意图前用 `make_ref()` 生成 `call_id`。同一调用的所有 Entries 复用这个 Erlang reference。Tape 序列化时使用可跨运行时读取的标准 ETF，恢复时复用 Tape 中保存的值。若独立 BEAM 实例可写入同一 Tape，由 Tape 在提交调用意图时校验该 ID 的唯一性。

Agent 通过内存中的 `Task.ref` 关联 Mailbox 消息与 `call_id`。重启后用持久化的 `call_id` 向执行器查询。若执行器需要独立的可恢复句柄，将其随跨 Turn Entry 提交。

| 记录 | 含义与提交边界 |
| --- | --- |
| 调用意图 | 记录工具与恢复所需的输入。由某条 Entry 触发时，调用意图与该 Entry 的 Ack 原子提交。提交后才启动 Task。 |
| 跨 Turn 继续 | 同一调用仍未完成，当前 Turn 可以结束，后续 Turn 可以接收结果。当前 Turn 推进前提交这条 Entry，保留原 `call_id`。 |
| 调用结果 | 记录工具返回值或已确认的失败。启动长驻服务的返回值可以是进程句柄。Agent 收到结果后，在单独的事务中提交结果 Entry。 |
| `interrupted` | 应用明确要求停止等待时，为每个受影响且仍未完成的工具调用记录停止等待，并与中断指令 Entry 的 Ack 原子提交。外部结果仍可为未知。 |
| `aborted` | 确认调用已取消时记录取消事实。取消前是否已产生外部副作用，按工具的取消契约判断。 |

同一 Turn 内完成的调用有两条 Entry，分别记录调用意图和结果。同一个调用跨 Turn 继续时有三条 Entry，依次记录调用意图、跨 Turn 继续和结果。仅等待耗时较长时，等待状态由已有记录推导。显式中断后的迟到结果仍可按原 `call_id` 写入 Tape，更新外部结果，已停止的等待状态继续保持。

重启时，若中断指令尚未 Ack，就重新处理该指令。若已 Ack，就从 Tape 恢复已确认的等待状态，再消费 cursor 之后的 Entries。应用中断记录会将对应调用移出当前 Turn 的等待集合。随后按已提交的推进决定继续。若等待集合已空且尚无决定，由插件决定下一步并提交到 Tape。

## Run / Turn 调度与生命周期

沿用 Pi 的 Run 和 Turn。一次 Run 可以包含多个 Turn。一个 Turn 从准备并发起一次模型请求开始，按下表的 `turn_end` 条件结束。它触发的工具调用可以在后续 Turn 返回。Agent Loop 的单次处理仍对应一条 Message 或一条 Tape Entry。

待处理 Entries 唤醒调度。Agent 先按 Tape 顺序应用并 Ack 当前可处理的 Entries，插件再根据更新后的 Session 和 Run 决定是否请求模型。开启下一 Turn 时，先提交该 Turn 的模型请求意图，再在事务外发出请求。当前 Turn 结束后，插件可以继续请求、等待新 Entry 或结束 Run。

| 边界 | 当前设计 |
| --- | --- |
| `turn_start` | 先按 Tape 顺序消费当前可处理的 Entries，再由插件基于更新后的 Session 开启 Turn 并发起模型请求 |
| `turn_end` | 应用模型响应，且本 Turn 的工具调用均已处理结果、记录跨 Turn 继续或明确停止等待后结束 Turn。插件可以决定继续下一 Turn |
| `agent_before_settle` | 待确认是否需要这个 Hook。提案允许插件在 Run 结束前追加 Event 或请求继续 |
| `agent_settled` | Run 结束记录提交后的进程内通知 |

调度使用 Mailbox 和 Tape。应用层选定的输入操作、模型及工具的完成通知通过 Mailbox 进入 Agent。待消费 Entries 由 Tape 和持久 cursor 确定。逐条消费期间若又追加新的 Entries，也先处理它们，再判断是否发起下一次模型请求。

例如，Turn 2 发起工具调用 B，随后提交 B 的跨 Turn Entry。若插件需要 B 的结果才能继续，Run 等待新的 Entry。B 返回后，Agent 应用并 Ack 结果 Entry，再根据更新后的 Session 决定是否开启 Turn 3。若重启时 B 的结果已提交、尚未 Ack，Agent 从 cursor 后读到它并继续处理。

[Pi v1.6.0 Agent Loop](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/agent/src/agent-loop.ts#L184-L329) · [Pi v1.6.0 Agent Session](https://github.com/earendil-works/pi/blob/faac585884ae2c013a6b1400f3e9e77f10b34bac/packages/coding-agent/src/core/agent-session.ts#L1984-L2001)

## 讨论交接

### 下次先确认 Hook 派发

待确认的规则是每条未 Ack 的 Entry 都按 Tape 顺序应用，再派发匹配的插件处理器。`before_commit` 处理本次待提交的 Events。生命周期 Hook 随对应的 Run 或 Turn 边界触发。重启时，已 Ack 的历史只用于重建状态。

例如，消费 E10 时插件生成工具调用意图，但 E11 已在 Tape 上。意图随 E10 的 Ack 提交为 E12。Agent 先处理 E11，再应用 E12 并交给匹配的处理器。讨论时用这个例子确认插件何时能看到和处理自己的衍生 Entry。

### 其余待决问题

- **业务输入先落 Tape。** 提案是用户输入、中断指令、模型响应和工具结果都在进入业务 Loop 前提交为 Entry。Tape 提交成功即表示已接收。普通 Mailbox 可承载唤醒通知和临时消息。确认后需把上文的 Message 和 Entry 两条业务入口收敛为一条。
- **中断与工具结果竞态。** 待确认的提案是按对应输入在 Tape 上的顺序决定谁解除等待。若 E31 是中断指令，E32 是结果，而衍生的中断记录追加为 E33，提案让 E31 生效时就解除等待。E32 仍可记录实际结果。
- **Task 接口契约。** 明确执行器如何声明结果查询与安全重试能力，以及暂停的 Run 如何接收结果确认或处理指令。若外部调用已发出但句柄尚未提交就崩溃，能否找回原调用取决于执行器的查询能力。

## 讨论来源

- [设计事件溯源框架](chatgpt-conversation://6b015dfd-3804-83ec-83e3-832d37c18d2c)
- [Run、Turn、异步工具与 Hook 讨论](codex://threads/01a2453d-63be-73c2-b059-f1f01884ae90)
- [Pi 状态、Hook 与生命周期研究](../research/pi-state-hooks-lifecycle.md)
