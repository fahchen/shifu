# 事件溯源框架设计

Shifu 是一个基础框架，开发者在上面做自己的 Agent 应用。它只提供应用自己很难做对的能力：写进 Tape 的数据都正确，崩溃后能接着跑。暂停、审批、排队这类功能由应用实现。

每条规则带一个标记。（已定）是讨论里已经确认的，（提案）是建议，还没有确认。没有标记的句子只是解释。代码先按提案写，确认时可能会改。

## 框架保证什么

- **没有错误的数据。** 一轮处理产生的 Entries 要么全部写入，要么都不写。（已定）
- **崩溃后能恢复。** 状态都从 Tape 重建，没跑完的 Run 接着跑。（已定）
- **不擅自重试。** 结果说不准时，只标成“结果不明”并通知应用。（已定）
- **能停止。** 用户或应用发的停止，任何插件都拦不住。（已定）
- **不保证记录每个输入。** 写进 Tape 才算收到，在那之前崩溃，由发送方重发。（已定）
- **不保证外部副作用只发生一次。** 这取决于工具和应用。（已定）

## 三层

| 层 | 负责什么 | 能否替换 |
| --- | --- | --- |
| 内核 | 整组写入 Tape，重建状态，调用的启动、取消、结果和崩溃恢复，停止一个 Run 或一个调用 | 不能 |
| 默认 Loop 插件 | 什么时候请求模型，什么时候结束 Run，失败重试几次 | 能 |
| 应用 | 暂停、审批、权限、新消息插队还是排队，以及结果不明时怎么办 | 由应用自己写 |

这个分层已定。内核里没有“暂停”，也不区分模型和工具，它们都是调用。默认 Loop 是内核之外的独立实现（已定），它只用公开接口，内核不引用它，也不认识模型和 Turn（提案）。

没有 Loop 时，内核照样接收输入、写 Tape、停止和恢复。只是没有人提议新的调用，输入开始的 Run 会一直开着，直到停止。

调用真正运行的代码叫工具，由插件带来，在 Agent 之外运行。

### 概念

| 概念 | 是什么 | 标记 |
| --- | --- | --- |
| Tape | 只追加的事实日志。每个 Session 一条，只有它的 Agent 能写 | 已定 |
| Entry | 一条记录，写进 Tape 才是事实。位置从 1 递增，写入前是 `nil` | 已定 |
| Session | 从 Tape 算出来的当前状态。相同的 Tape、代码和插件配置得到相同的 Session | 已定 |
| Agent | 持有 Session 的 GenServer，一次处理一条消息 | 已定 |
| 调用 | 运行一次工具，请求模型也是。前台的属于当前 Run，转到后台的属于 Session | 提案 |
| Run | 从第一条输入或调用意图到 `run_finished`。一个 Session 同时只有一个 Run | 提案 |
| Turn | 一次模型请求加上它触发的工具调用。只是 Loop 插件的说法，内核不认识 | 提案 |
| 插件 | 决定下一步，改写、放行或否决，并带来工具。状态放在 Session 上，回调都在 Task 里跑 | 回调已定，细节是提案 |
| 工具 | 插件带来的 `%Shifu.Tool{}`，每次运行都在自己的 Task 里 | 已定 |

Run 和 Turn 的说法沿用 [Pi](../research/pi-state-hooks-lifecycle.md)。

## Tape 和一轮处理

Tape 只记录发生过的事实，没有消费进度，也没有 Ack。（已定）Session 总是对应整条 Tape。

- **收到。** `input_received` 只表示收到了，不表示处理完了。检查后马上写入，然后回复。（已定）
- **是否处理过。** 从状态推导，重启后也一样。（已定）怎样算处理过由 Loop 定义，内核不判断。
- **撤回。** 写入后不能悄悄撤回，要撤回得再写一条 Entry。

### 七种 Entry

| Entry | 记录什么 | 谁写 |
| --- | --- | --- |
| `input_received` | 输入 ID、内容。没有 Run 时开始一个，有就加入当前 Run | 应用发来，或插件提议 |
| `call_requested` | 工具的名字、参数、来源、附加信息。没有 Run 时开始一个 | 插件提议 |
| `call_deferred` | 调用 ID、可恢复的引用、附加信息。从这里起归 Session | 工具、插件或应用 |
| `call_finished` | 调用 ID、结局、内容。结局是 `ok`、`error`、`cancelled` 或 `unknown` | 工具、应用或内核 |
| `stop_requested` | 停当前 Run 还是只停一个调用。应用发来的带停止 ID | 应用发来，或插件提议。插件只能提议停一个调用 |
| `run_finished` | 结束原因 | 插件提议，停止时由内核写 |
| `custom` | 谁写的、名称、数据 | 插件提议或附加，或应用发来 |

只有一个词，Entry，写入前后是同一个结构。`position` 在写入前是 `nil`，只有内核能填。（已定）其余字段是提案：

```elixir
%Shifu.Entry{
  position: 4,
  at: ~U[2026-12-23 12:30:00Z],
  type: :call_requested,
  version: 1,
  data: %{
    tool: "edit_file",
    args: %{"path" => "lib/a.ex", "old" => "1", "new" => "2"},
    source: {3, 1},
    meta: %{}
  }
}
```

- **`source`。** 谁要求了这个调用。`{3, 1}` 是位置 3 的模型响应里的第 1 个工具。插件自己提议的，由内核填插件的模块名。（提案）
- **`meta`。** 附加信息，内核只保存，不解释。转到后台时带的附加信息会合并进来。（提案）
- **`version`。** `data` 的格式版本。`custom` 的归写它的人管。读取旧格式时要先转换。现在只有版本 1，还没有写转换。（提案）
- **`error` 的含义。** 只表示这次调用没有返回可用的结果，不表示它没有副作用。

### 写入前的检查

违反下面任何一条，整组都不写：（除注明的以外是提案）

- 每个调用只有一条 `call_finished`，以 Tape 上的第一条为准。（已定）
- 前台调用没结束时，不能写 `run_finished`。后台调用不影响。
- 停止之后，这个 Run 不能再有新的调用，也不能再把调用转到后台。
- 同一个输入 ID、停止 ID 只写一次。（已定）应用发来的 `custom` 也一样。

收过的 ID 全部留在 Session 的 `ids` 里，不丢旧的，所以多久以后重发都认得出。输入、停止和 `custom` 各算各的，模型和工具的结果不算在内。代价是 Session 会一直变大，但涨得慢。（已定）

### 一轮处理

```text
Mailbox 里的一条消息（输入、应用的 Entry、调用结果、:advance）
  → 检查，变成一组 Entries
  → 在一个 Task 里，每条依次：
       prepare_entry    所有插件按顺序改写，或附加 custom
       检查参数          内核对照工具的 schema 检查一次
       check_entry      所有插件检查将要写入的内容，包括附加的 custom
       apply_entry      在草稿 Session 上更新，所以后一条看得到前一条
  → 整组追加到 Tape
  → 换上新的 Session，回复发送方
  → 给自己发一条 :advance，排到 Mailbox 末尾

轮到 :advance
  → 启动已写入意图的调用，取消该取消的调用
  → 问插件的 propose
  → 有提议，就同样问一遍，再整组写入
  → 没有可写的，就等下一条消息
```

一轮从一条消息开始，到一次追加结束，中间没有任何外部动作。（已定）`:advance` 排在 Mailbox 末尾，所以已经到达的停止和消息会先处理，轮到调用意图时再启动。（已定）

`apply_entry` 先在草稿上算，用的是将要得到的位置。整组写成了，草稿才生效。没写成就整个丢掉，外面看不到。（提案）

### 存储

存储只需要按期望位置追加、从某个位置读取、存取 Snapshot。（提案）

- **追加。** 末尾不在期望的位置，说明有别人在写，什么都不写。超时或出错时，不知道写没写成，以 Tape 上实际有的为准。
- **写入失败。** Agent 不退出，丢掉内存里的状态，从 Tape 原地重建，间隔越来越长。如果每次都退出，存储停几秒就会用完 Supervisor 的重启次数，连正在跑的后台任务一起停掉。代价是存储恢复之前，输入和停止都收不了。两个节点误开同一个 Session 时，两边会一直抢写。（提案）
- **Snapshot。** 存整个 Session，只留最新的一份。它只对同样的插件、顺序、参数和代码有效，对不上就从头重建。插件的版本用模块的 md5 加上参数的哈希，插件调用的别的模块改了看不出来。（提案）

## 调用

模型请求和工具都是调用，都在 Agent 之外异步执行，都能跨 Turn。（已定）同一 Turn 内完成有 2 条 Entry，转到后台有 3 条。（已定）

`call_id` 就是 `call_requested` 在 Tape 上的位置，重试时也不变。它只在一个 Session 内唯一，交给外部服务时要带上 Session ID。（已定）

### 前台和后台

调用默认在前台，属于当前 Run。写入 `call_deferred` 后转到后台，属于 Session，任务本身不重启。（已定）

| 发生什么 | 前台调用 | 后台调用 |
| --- | --- | --- |
| 停止 Run | 取消 | 继续跑（已定） |
| 单独停这个调用 | 可以，Run 继续（提案） | 可以，没有 Run 时也行（已定） |
| Run 要结束 | 等它有了结局 | 不等它（提案） |
| 跑完 | 结果进入当前 Run | 结果写进 Tape，没有 Run 时也写。要不要开始新的 Run，由 Loop 决定 |

- **谁能转。** 工具自己用 `Shifu.background` 或返回 `{:background, ref, meta}`，插件在 `propose` 里提议，或应用调用 `background`。（已定）
- **同时发生。** 以 Tape 上先写的为准。先转后停 Run，它继续跑。先停 Run，它留在前台被取消。（已定）
- **跑完不叫模型。** 任何调用都可以注明 `wake: false`，转到后台也保留。没注明就默认叫。（已定）内核不解释它，由 Loop 处理。

### 每个调用只有一个结局

写下 `call_finished` 后不再改。（已定）调用有了结局之后，真实结果才到，这条迟到的结果不写进 Tape，只通知应用。应用想留下来，就自己写一条 `custom`。通知会丢，要可靠的结果就去外部系统查。（已定）

调用没有返回结果时，`call_finished` 里的原因能分清它跑过没有：（提案）

| 内容 | 含义 |
| --- | --- |
| `{:denied, reason}` | 插件拒绝，没有启动 |
| `{:result_denied, reason}` | 已经跑过，插件拒绝了结果 |
| `:not_registered` | 执行器没有登记，没有启动 |

### 停止

停止 Run 时，取消并标记没结束的前台调用，后台调用不受影响。（已定）步骤是提案：

1. 写入 `stop_requested`，把当前 Run 的前台调用都标成正在停止，回复发送方。从这里开始不再启动任何调用。工具写了 `drop_on_stop: true` 的调用，比如模型请求，在同一组里直接记 `cancelled`。
2. 还没启动的调用，直接记 `cancelled`。
3. 其余正在跑的逐个取消。工具确认取消了记 `cancelled`，说不准或到时限记 `unknown`。（两种结局已定）
4. 前台调用都有了结局后，内核写入 `run_finished`，原因是 `stopped`。

几种情况：

- **停止带 ID。** 同一个停止只算一次，不然回复丢了再重发，会误停后来的消息。代价是应用要生成并保存这个 ID。（已定）
- **期间来的输入。** 马上写入并回复。从 Entry 就能推断：停止之后又有了输入，就是重新开始。所以当前 Run 写入 `run_finished` 后，自动从这条输入开始下一个 Run，不另外记位置，也不另写 Entry。代价是按了停止，Agent 可能又接着跑。（已定）
- **再按一次停止。** 停止对 Tape 上它之前的输入都生效，包括归到下一个 Run 的。它们留在 Tape 上，下次有 Run 时模型会看到。（已定）
- **取消还没确认，任务的真实结果先到了。** 调用还没有结局，所以按真实结果记，比如 `ok`。工具做成了什么是事实，记下来，模型才不会再做一遍。（已定）
- **停止之后才到的模型回答。** 不写进 Tape，只通知应用，因为停止时这个请求已经记成 `cancelled`。代价是用户可能已经看到半段回答，但模型下次不记得自己说过。应用想留，就自己写一条 `custom`。工具用 `drop_on_stop: true` 说明结果可以丢，默认不丢。（已定）单独停掉模型请求时也一样。（提案）
- **没有 Run 时停止。** 也写进 Tape。（提案）
- **插件提议停一个调用。** 可以，别的插件能否决它。（已定）

### 崩溃恢复

1. 从 Snapshot 或开头应用全部 Entries，得到 Session。
2. 逐个处理没结束的调用，前台后台一样，没有 Run 时也做。本地任务还在跑的，直接接回来。其余的可能启动过，问工具的 `recover`。
3. 之后和正常运行走同一套规则。

`recover` 说不准时，内核把调用标成“结果不明”，通知应用，然后等着。Tape 上什么都不写，这个调用还算没结束，所以 Run 也等着。应用用 `finish` 给出结果，用 `retry` 允许重试，或者停止。代价是应用不处理的话，Run 会一直停在这里。（已定）

等的时候，新的输入照常收下。应用也可以只停这一个调用，这时记 `unknown`，Run 继续。重启后会再问一次 `recover`。（提案）

### 进程结构

```text
SessionSupervisor            one_for_one
├─ CoreSupervisor            rest_for_one
│   ├─ DynamicSupervisor     本地调用
│   └─ Agent
├─ PluginSupervisor A        temporary
│   └─ 插件 A 的进程
└─ PluginSupervisor B        temporary
    └─ 插件 B 的进程
```

- **Agent 崩溃时本地任务接着跑。** 重启后按调用 ID 找回，不会有两份同时跑。任务先留着结果，等 Agent 写进 Tape 才退出。（已定）节点重启后还要继续的任务，交给外部系统，用 `recover` 接回来。（提案）
- **插件自带的进程放在单独的 Supervisor 下。** 反复崩溃也不影响 Session。（已定）上面的具体结构是提案。
- **所有 Session 共用一个 `Registry`。** 它的名字必须是 atom，每个 Session 建一个，这些 atom 永远不会释放。代价是它一崩溃，这个节点上的 Session 和本地任务全停，要由应用重新启动。（提案）
- **反复崩溃的 Session 会被放弃。** 免得拖垮别的 Session。应用想让它自动重启，就放在自己的 Supervisor 下。（提案）

## 插件

没有按 Turn 或 Run 触发的 Hook。插件看 Session 上的状态来决定，状态像 Plug 那样分 `assigns` 和 `private`。（已定）5 个回调的名字、参数和返回值都已定，都有默认实现：

```elixir
# 启动时问一次：带来哪些工具、自己的初始状态和自带的进程
@callback init(Shifu.agent(), opts :: keyword()) ::
            %{
              optional(:tools) => [Shifu.Tool.t()],
              optional(:private) => map(),
              optional(:children) => [Supervisor.child_spec()]
            }

# 下一步做什么：只提议，不改状态。带 after 时，到时会再问
@callback propose(Session.t()) ::
            :pass
            | {:ok, [Entry.t(), ...]}
            | {:wait, reason :: term()}
            | {:wait, reason :: term(), after: pos_integer()}

# 写入前，先改：可以改内容，也可以在前后附加 custom
@callback prepare_entry(Session.t(), Entry.t()) :: Entry.t() | [Entry.t(), ...]

# 写入前，再查：看到的就是将要写入的
@callback check_entry(Session.t(), Entry.t()) ::
            :ok
            | {:hold, reason :: term()}
            | {:deny, reason :: term()}

# 更新 assigns 和自己的 private，重建时也走这里
@callback apply_entry(Session.t(), Entry.t()) :: Session.t()
```

各个回调问插件的办法不同：（已定）

- **`propose`。** 按配置的顺序问，第一个不是 `:pass` 的回答生效，后面的不问。没有 Run 时也问，正在停止时不问。提议被别的插件拒绝、什么都没写时，接着问下一个。（最后一句是提案）
- **`prepare_entry`。** 按配置的顺序，每个都跑一次，后一个拿到的是前一个改完的 Entry。
- **`check_entry`。** 每个都问，看到的内容一样，最严的回答生效：拒绝、等、放行。所以把关的插件谁先谁后没有影响。
- **`apply_entry`。** 每条写入的 Entry，每个插件都执行，包括停止。

### 在 Task 里跑

插件可能出错，不能当成纯函数。每一轮用一个 Task 跑完所有插件的回调，工具的每次运行另有自己的 Task。每个回调默认最多 5 秒，可以按插件改，超时就算坏了。（已定）代价是每一轮都要把 Session 复制过去，实测一千条消息约 0.5 毫秒，一万条约 4.4 毫秒。

- **`apply_entry` 只能用传进来的 Session 和 Entry。** 重建时会再算一遍，所以不发消息，不取时间和随机数。其他回调可以查外面，但可能被多问一次，要长期留下的结论写成一条 `custom`。（已定）`propose` 只看 Session。（提案）
- **`init` 是例外。** 它在启动 Session 的进程里问，慢了只拖住启动的人。（提案）
- **回调不能留下链接的进程。** 回调返回时还在，就结束它，算这个插件坏了。否则它后来崩溃，会算到别的插件头上。（提案）
- **回调不能调用自己的 Session。** 马上报错，因为 Session 正在等这个回调。（提案）

### 状态

- **`assigns` 共享，`private` 只有自己的插件能读写。**（已定）`assigns` 谁都能写，后写的生效。（提案）
- **`init` 只给自己的 `private`，不给 `assigns`。** `assigns` 由 `apply_entry` 写，写之前是 `nil`，读的时候要想到这一点。（已定）
- **只放数据。** 进程、引用和函数在重启后没有意义。`private` 会存进 Snapshot，不要放密钥。
- **`run`、`calls` 等字段归内核。** 插件改了不会生效。`run` 只有两个位置，都从 Entry 算出来：`stopped_at` 是最近一次停止，`started_at` 是 Run 的开始，停止之后来了输入就移到那条输入。插件用 `stopping?(session)` 问是不是正在停。`calls` 里有没结束的调用，以及当前 Run 里已经结束的。（提案）
- **`tools` 列出有 schema 的工具。** 有名字、说明和 schema，来自插件的配置，不在 Tape 上。（提案）
- **自带的进程用 `Shifu.Plugin.name(agent, key)` 起名。** 工具用同一个名字找它，重启后也不变。`key` 在一个 Session 里不能重复。（提案）

### 写入之前：先改，再查

输入、应用的 Entry、调用、转到后台、结果，以及插件的提议，写入前都要经过这几步。用户或应用的停止，以及内核自己写的 Entry，只走 `apply_entry`。（已定）

1. 所有插件的 `prepare_entry` 按顺序跑完。
2. 内核检查一次调用的参数。
3. 所有插件的 `check_entry` 看到的，就是将要写入的内容。

必须在写入意图之前问。这样 Tape 上有意图就代表已经放行，没有意图就肯定没启动过。等审批的调用遇到重启，不会被当成启动过。（已定）

- **附加 `custom`。** `prepare_entry` 可以返回列表：原来那条必须在，而且只有一次，前后可以加任意多条 `custom`。不能返回空列表，要拦就用 `check_entry`。启动工具只能走 `propose`。（已定）
- **附加的也要查。** 别的插件不能再改附加的，但都会检查。拒绝附加的那条，就等于拒绝原来那条。所以放在前面还是后面都可以。（已定）
- **被拒绝时，附加的不写。** 里面可能正好有被拒绝的内容。拒绝本身和原因在 Tape 上。代价是记审计的插件要自己从 `denied` 里看。（提案）
- **只能改内容。** 参数、输入的内容、结果的内容、`custom` 的数据和附加信息可以改，其余不能改，改了算插件出错。（提案）
- **来源由内核填。** 每条 `custom` 都注明是应用还是哪个插件写的，附加的还注明跟着哪一条。插件不能冒充应用。（提案）

写插件时要记住两点：

- **`check_entry` 最后一定要写 `def check_entry(_session, _entry), do: :ok`。** 别的插件附加的 `custom` 也会来问，没有这一条就会崩溃，新的调用全停。
- **`prepare_entry` 对同一个调用，每次要给出一样的内容。** 被拦住的调用会反复提议、反复改写。每次都不一样的话，批准永远对不上，用户会一直被问。不会执行没批准的内容。

`check_entry` 的回答，后果按类型不同：（除注明的以外是提案）

| 哪种 Entry | `{:hold, reason}` | `{:deny, reason}` |
| --- | --- | --- |
| 新的调用 | 不写入，以后再提议时再问 | 写 `call_requested` 和结局为 `denied` 的 `call_finished`，不启动（已定） |
| 输入、应用的 Entry | 不允许 | 不写，把原因回给发送方 |
| 转到后台 | 不允许 | 不写，调用留在前台 |
| 调用结果 | 不允许 | 结局写成 `result_denied`（已定） |
| `cancelled` 和 `unknown` 的结局 | 不允许 | 拒绝不了，照样写，因为没有内容可拒绝 |
| 其他提议 | 不允许 | 这组提议都不写，接着问下一个插件 |

重启后要重试的调用，执行前会再问一次 `check_entry`，这时 `position` 是真实的。拒绝时按“结果不明”处理。（提案）

### 插件出错时

默认情况下，一个插件坏了，新的调用都不启动，新的输入也不收，内核通知应用。已经在跑的继续，停止始终可用。应用可以给插件注明 `on_crash: :skip`，坏了就跳过它。（已定）哪些插件能这样标，见[待决问题](#待决问题)。

下面的细节是提案：

| 哪里出错 | 内核怎么做 |
| --- | --- |
| 处理输入或应用的 Entry 时 | 什么都不写，把原因回给发送方 |
| 处理调用结果时 | 先不写，结果留在内存里，通知应用。这时停止它，结果就丢掉，按取消的结局记 |
| 问新的调用时 `prepare_entry` 或 `check_entry` 坏了 | 当作“等”，有别的插件拒绝时也一样。被拒绝的调用也要写进 Tape，而崩溃的可能正是去密钥的插件 |
| `propose` 坏了，或它提议的其他 Entry 让插件崩溃 | 什么都不写，通知应用。有新消息或应用调用 `ask_again` 才再问 |
| `apply_entry` 处理必须写入的 Entry 或重建时崩溃 | 标记这个插件失效，直到从头重建。这期间不存 Snapshot |
| 连续提议 100 次，中间没有新消息 | 停止追问，通知应用 |

跳过一个插件后，不再调用它的回调，它启动的调用和自带的进程继续。修好后从 Tape 开头重建，状态和没坏过一样。（提案）

## 默认 Loop

它是普通插件，应用可以换掉。每次被问到，按顺序做第一件符合的事：（提案）

1. 模型响应里有还没创建的工具调用：创建它们。
2. 还有前台调用没结束：等。
3. 有模型没看过的输入、工具结果或后台结果：请求模型。没有 Run 时，这就开始一个新的 Run。
4. 都没有：结束 Run，不等后台调用。

一次成功的模型请求，看过它的意图之前的全部内容。请求期间来的输入位置在意图之后，响应处理完会再请求一次。（已定）

- **一次一个请求。** 模型请求没结束时不会再发。（已定）所以模型请求不能转到后台。（提案）
- **请求模型是一个叫 `model` 的工具。** 它不写 schema，写 `recover: :retry` 和 `drop_on_stop: true`。（提案）
- **模型只能要求有 schema 的工具。** 默认 Loop 把 `session.tools` 里的告诉模型，要求别的就拒绝（已定），原因是 `:unknown_tool`。只有 Loop 知道哪些调用是模型要的，所以换掉它的人要自己做这个检查。（提案）
- **意图里只存模型和参数。** 不存整份内容。（已定）请求模型的工具按写下意图那一刻的 Session 生成内容，重发时内容一样。代价是改了生成内容的代码后，重发的内容可能不同。（提案）
- **后台调用跑完，没有 Run 时，自动开始新的 Run。** 被单独停掉的、注明 `wake: false` 的除外。（已定）停止 Run 时结束的前台调用也不推动模型。（提案）
- **请求失败。** 连续失败 3 次就等应用，次数可配。被停掉的不算失败。（提案）
- **崩溃后重发请求。** 代价是可能多付一次费用。（提案）
- **撤回输入。** 应用写一条 `custom`。模型还没看过的才撤得回来。（提案）
- **对话放在 `assigns.messages`。** 别的插件能读，也能压缩。工具消息存数据，由请求模型的工具写成文字。（提案）

## 工具

插件用 `init/2` 带来工具，一个工具就是一个 `%Shifu.Tool{}`。没有单独的执行器，应用也不另外登记工具。（已定）

```elixir
%Shifu.Tool{
  name: "search",                    # 必填。Tape 上只记这个名字
  description: "Searches the docs.", # 写给模型看的说明
  schema: %{},                       # 参数的 JSON Schema。不写就是内部工具，模型不能要求它
  run: fn args, context -> ... end,  # 必填
  recover: :unknown,                 # 结果说不准时：:unknown、:retry 或一个函数
  cancel: nil,                       # 停止时怎么取消：nil 或一个函数
  drop_on_stop: false,               # 停止时能不能丢掉结果
  timeout: :infinity                 # run 最多跑多久，单位毫秒
}
```

| 函数 | 返回 |
| --- | --- |
| `run.(args, context)` | `{:ok, value}`、`{:error, reason}`、`{:background, ref, meta}` 或 `:unknown` |
| `recover.(args, ref, context)` | 上面四种，以及 `{:running, ref}` 和 `:retry` |
| `cancel.(ref, context)` | `:cancelled` 或 `:unknown` |

字段和返回值已定，`recover` 和 `cancel` 收什么参数是提案。

- **检查参数。** 有 schema 的，内核在写入前用 JSV 检查，不对就记 `denied`，原因是 `{:invalid_args, errors}`。没有 schema 的不检查，模型要求它就拒绝。schema 本身写错了，Session 启动失败。（已定）
- **参数是 JSON。** 有 schema 的工具，参数的键是字符串。代价是插件自己提议时也要这样写。没有 schema 的可以用任意数据。（提案）
- **重名。** 两个插件带了同名的工具，启动就失败，除非应用用 `:tools` 选项指明用谁的。（已定）
- **启动时读一次。** 之后工具不变。（已定）Tape 上只存名字，所以换实现不影响旧记录。重启后工具没了，没结束的调用标成“结果不明”。（提案）
- **没有这个工具。** 记 `denied`，不启动。（已定）原因是 `:not_registered`，也不再问插件。（提案）
- **转到后台。** 推荐 `Shifu.background(context, meta, fun)`，`fun` 接着在原来的 Task 里跑，结果、崩溃和停止都由内核处理。也可以用插件自己的 `Task.Supervisor`，返回 `{:background, ref, meta}`，跑完再调用 `Shifu.finish`。（已定）代价是第二种要自己上报崩溃，否则调用一直开着，直到有人停止它。
- **`recover`。** 只读的工具写 `:retry`。有副作用的写一个函数去查，查不到就返回 `:unknown`。可能拖垮整个节点的工具不要用 `:retry`，否则每次重启都会再跑一遍。
- **`cancel`。** 确定没有东西还在跑，才返回 `:cancelled`。强行结束本地任务不等于没有副作用，所以默认记 `unknown`。（提案）
- **`drop_on_stop`。** 写 `true` 的调用和停止一起记成 `cancelled`，不问 `cancel`，之后到的结果只通知应用。没有副作用的才能这样。有副作用的工具写错了，做成了也会记成 `cancelled`。默认是 `false`。（已定）
- **时限。** `run` 默认不限，超过 `timeout` 就结束它，再问 `recover`。（已定）时限也算上 `Shifu.background` 跑的部分，Agent 重启后重新计时。`recover` 默认 15 秒，`cancel` 默认 5 秒，到时当作 `:unknown`。（提案）
- **幂等键。** `Context.idempotency_key/1` 由 Session ID 和 `call_id` 合成，交给外部服务，用来识别重复的请求。（已定）
- **密钥。** 放在 `run` 用到的函数里。参数会写进 Tape，`private` 会存进 Snapshot，插件的配置会出现在 OTP 的崩溃报告里，都不要直接放密钥。
- **引用不一定在 Tape 上。** 已经在后台的调用又返回引用，或 `recover` 说前台调用还在跑，引用都只留在内存里。重启后 `recover` 拿到 `nil`，要用幂等键去查。（提案）

## 应用接口

写入 Tape 之后才回复 `:ok`。`{:rejected, reason}` 表示重发也没用。`{:error, reason}` 表示不确定写没写，用同一个 ID 重发，不会写两次。应用能从外部写入自定义 Entry 这一点已定，具体接口是提案：

```elixir
Shifu.start_session(options)               # 启动，或接着 Tape 上的继续。只列插件，不登记工具
Shifu.close_session(id)                    # 结束进程，不是停止，Run 下次接着跑
Shifu.send_input(agent, input_id, content) # 发送输入
Shifu.append(agent, entry_id, custom)      # 写入自定义 Entry
Shifu.stop(agent, stop_id, :run | call_id) # 停当前 Run，或只停一个调用
Shifu.background(agent, call_id, meta)     # 把一个前台调用转到后台
Shifu.finish(agent, call_id, outcome)      # 给出一个调用的结果
Shifu.retry(agent, call_id)                # 结果不明时，允许重试
Shifu.ask_again(agent)                     # 让 Agent 再问一次插件
Shifu.status(agent)                        # 在等什么，为什么，有哪些没结束的调用
Shifu.subscribe(agent, from_position)      # 接收新 Entry 和临时通知
```

`subscribe` 收到的 Entry 带位置，断开后从上次的位置接着读，不会漏。“结果不明”、迟到的结果和流式输出是临时通知，会漏，其中“结果不明”可以用 `status` 再查。（提案）

这些能力够应用做出下面的功能：

- **暂停。** 应用写一条 `custom`，插件对新的调用返回 `{:hold, :paused}`。已有意图的照常跑完。
- **审批。** 插件返回 `{:hold, :needs_approval}`，应用从 `status` 看到它在等，批准后写一条 `custom`，注明来源和当时的参数。
- **插队和排队。** 直接 `send_input` 就加入当前 Run。要排队就先存成 `custom`，没有 Run 时由插件提议成输入。

## 待决问题

先要选的两条：

1. **内核要不要限制哪些插件能标成 `on_crash: :skip`？** 建议限制：写 `assigns` 的，或者有自己的 `before_append` 的，都不能标。否则检查代码的插件坏了，`assigns` 里还留着“通过”，之后改的代码没检查也能发布。代价是有些其实无害的插件也标不了，要拆成两个。另一种做法是只给警告，由应用负责。
2. **附加的 `custom` 要不要只允许放在原来那条后面？** 建议只允许。放在前面时，前面的插件放行原来那条的时候，还没看到附加的。代价是不能选先后。

代码先按这两条建议写。

其余标着（提案）的规则没有明显的另一种选择，打算一次确认。其中两条和已定的说法有出入，确认时要留意：

- **一个插件拒绝、另一个崩溃时当作“等”。** 已定的是拒绝比等严。
- **共用一个 `Registry`，本地调用用 `DynamicSupervisor`。** 当时说的是每个 Session 自己的 `Registry` 和 `Task.Supervisor`。任务接着跑、按调用 ID 找回没有变。

## 和最初设计的不同

| 最初 | 现在 | 代价 |
| --- | --- | --- |
| 每条未 Ack 的 Entry 走一遍完整 Loop，衍生 Events 和 Ack 一起提交 | 每条消息一轮，写入时已经应用完，没有消费进度 | 插件不能靠 Entry 一步步接力，要看状态决定 |
| Event 提交后成为 Entry | 只用 Entry 一个词 | 要看 `position` 才知道写没写入 |
| 按 Run 和 Turn 边界触发的 Hook | `propose` 和 `apply_entry` | 没有现成的 `turn_end` 可挂 |
| 用 `make_ref()` 生成调用 ID | 用 Tape 上的位置 | 交给外部服务时要带上 Session ID |
| `interrupted` 和 `aborted` 单独记录，迟到的结果仍写入 | 每个调用一个结局，迟到的结果只通知应用 | 应用不处理的话，模型只知道“结果不明” |
| 结果不明时由内核暂停 Run | 标记并通知应用，Run 等应用决定 | 应用不处理的话，Run 会一直停着 |
| 停止等待全部没结束的工具 | 只停前台调用，后台调用单独停 | 停止 Run 后可能还有任务在跑 |

## 讨论来源

- [设计事件溯源框架](chatgpt-conversation://6b015dfd-3804-83ec-83e3-832d37c18d2c)
- [Run、Turn、异步工具与 Hook 讨论](codex://threads/01a2453d-63be-73c2-b059-f1f01884ae90)
- [DeepSeek Harness Cordis 教程](https://deepseek-harness.github.io/deepseek-harness/develop/cordis-tutorial/)，最初的插件分层参考了它
- [Pi 状态、Hook 与生命周期研究](../research/pi-state-hooks-lifecycle.md)
