# 调用

模型请求和工具都是调用，都在 Agent 之外异步执行，都能跨 Turn。（已定）同一 Turn 内完成有 2 条 Entry，转到后台有 3 条。（已定）

`call_id` 是 `call_requested` 在它那条线上的编号，没有分支时就是它在 Tape 上的位置，见[几条线](tape.md#几条线)。再试一次是新的调用，有新的 `call_id`。它只在一个 Session 的一条线内唯一，交给外部服务时用 `Shifu.Tool.Context.idempotency_key/1`：主线是 `session_id:call_id`，分支是 `session_id:call_id@分支名`。（已定，[TDR-0009](../tdr/calls/TDR-0009-tape-position-as-call-id.md)）

rewind 回到调用还没结束的地方，这条路径上记 `cancelled`，内容是 `:branched`：只是这条线不要它了，不是要停掉它在外面做的事。同一个调用在原来那段路径上的结局不变。见 [rewind](branches.md#rewind)。

## 前台和后台

调用默认在前台，属于当前 Run。写入 `call_deferred` 后转到后台，属于 Session，任务本身不重启。（已定，[TDR-0011](../tdr/calls/TDR-0011-foreground-and-background.md)）

| 发生什么 | 前台调用 | 后台调用 |
| --- | --- | --- |
| 停止 Run | 取消 | 继续跑（已定） |
| 单独停这个调用 | 可以，Run 继续 | 可以，没有 Run 时也行 |
| Run 要结束 | 等它有了结局 | 不等它 |
| 跑完 | 结果进入当前 Run | 结果写进 Tape，没有 Run 时也写。要不要开始新的 Run，由 Loop 决定 |

- **谁能转。** 插件在 `propose` 里提议，或应用调用 `Shifu.background`。（已定）
- **一启动就在后台。** 工具写 `background: true`，内核把 `call_deferred` 和意图一起写。代价是停止 Run 停不掉它，要单独停。（已定）单个调用也能这样写，盖过工具的默认。（已定）
- **单个调用怎样写。** 同一个工具可以这次在后台，下次在前台：（已定，[TDR-0030](../tdr/calls/TDR-0030-background-of-a-single-call.md)）
  - 插件写 `call("run_tests", %{}, background: true)`，应用写 `Shifu.call(agent, "run_tests", %{}, id: id, background: true)`。写 `false` 就在前台，工具的默认是后台也一样。
  - 模型只会填参数。想让它选，工具就多带一个参数，由带来工具的插件在 `prepare_entry` 里改 `data.background`，见[工具](tools.md)。
  - 插件看到的 `data.background` 总是 `true` 或 `false`，能改，也能拒绝。默认 Loop 拒绝在后台的模型请求。
  - 时限、停止、关闭 Session 和崩溃，都和别的后台调用一样。
- **同时发生。** 以 Tape 上先写的为准。先转后停 Run，它继续跑。先停 Run，它留在前台被取消。（已定）
- **跑完不叫模型。** 任何调用都可以注明 `wake: false`，转到后台也保留。没注明就默认叫。（已定）不是模型要求的调用注明了它，转到后台时的那条说明也不叫模型。（已定）内核不解释它，由 Loop 处理。

## 每个调用只有一个结局

写下 `call_finished` 后不再改。内核在单独的进程里跑调用，监视它，写下它怎样结束：（已定，[TDR-0008](../tdr/calls/TDR-0008-one-outcome-per-call.md)）

| 发生什么 | 结局 | 内容 |
| --- | --- | --- |
| 返回 `{:ok, value}`，符合 `output_schema` | `ok` | `value` |
| 返回 `:ok` | `ok` | `nil` |
| 返回 `{:error, reason}` | `error` | `reason` |
| 返回的值不符合 `output_schema` | `error` | `{:invalid_output, errors, value}`，保留原来的值 |
| 返回不认识的东西 | `error` | `{:invalid_output, errors, returned}`，保留原来的返回值 |
| 崩溃 | `error` | `{:exit, text}` |
| 超过 `timeout`，被结束 | `error` | `:timeout` |
| 返回 `{:unknown, reason}` | `unknown` | `reason` |
| 返回 `{:unknown, reason}`，但插件拒绝它 | `unknown` | `{:denied, reason}`，是插件的原因 |
| 返回 `{:unknown, reason}`，但插件检查它时坏了，然后被停止 | `unknown` | `{:plugin_crashed, plugin}` |
| 节点重启，进程没了，也没人看到它怎样结束 | `unknown` | `:lost` |
| 停止，进程被结束 | `cancelled` | 无 |
| 插件提议的调用参数不对，没有这个工具，或别的插件拒绝启动 | `denied` | 原因 |
| 插件拒绝结果 | `result_denied` | `%{was: :ok \| :error, reason: reason}`，不含结果本身 |

`unknown` 只用于真的说不清的时候。（已定）`error` 和 `cancelled` 不等于什么都没发生，都可能已经做了一部分。

内核写下结局就继续问插件，不等人，也不重试。所以没有 `Shifu.finish` 和 `Shifu.retry`：调用随进程一起结束，没有要从外面报告的结果，也没有停在那里等的调用。外面来的消息，写成输入或 `custom`，带着 ID，只算一次。（已定）

## 停止

停止 Run 时，取消并标记没结束的前台调用，后台调用不受影响。（已定，[TDR-0012](../tdr/calls/TDR-0012-stop.md)）

停止不问插件，也不等插件。这时正在问插件的话，那一轮马上结束，什么都不写。停止写进 Tape 后，插件在新的 Task 里应用它，再从头处理被打断的那条消息，所以消息不会丢，但插件可能被多问一次。（已定）

步骤：（已定）

1. 写入 `stop_requested`，把当前 Run 的前台调用都标成正在停止，回复发送方。从这里开始不再启动任何调用。
2. 还没启动的调用，直接记 `cancelled`。
3. 正在跑的，马上结束它的进程，记 `cancelled`。结果已经到了的，按结果记。它在外面启动的东西可能还在跑。
4. 前台调用都有了结局后，内核写入 `run_finished`，原因是 `stopped`。

几种情况：

- **停止带 ID。** 同一个停止只算一次，不然回复丢了再重发，会误停后来的消息。应用要生成并保存这个 ID。（已定）
- **期间来的输入。** 马上写入并回复。从 Entry 就能推断：停止之后又有了输入，就是重新开始。所以当前 Run 写入 `run_finished` 后，自动从这条输入开始下一个 Run。（已定）
- **再按一次停止。** 停止对 Tape 上它之前的输入都生效，包括归到下一个 Run 的。它们留在 Tape 上，下次有 Run 时模型会看到。（已定）
- **结果比停止先到。** 按真实结果记，比如 `ok`。（已定）
- **模型的回答比停止先到。** 也照样记 `ok`，留在对话里，但它要求的工具不再启动。（已定）
- **结果到了，但插件检查它时坏了，这时停止。** 记 `result_denied`，写明原来是 `ok` 还是 `error`、哪个插件坏了，不写内容，因为没人检查过。内容放在一条 `{:unchecked_result, call_id, result}` 通知里，只发给应用一次。原来是 `unknown` 的，仍记 `unknown`，内容换成 `{:plugin_crashed, plugin}`。（已定）工具要写的 `assigns` 丢掉。（已定）
- **后台调用在停止之后才跑完。** 默认 Loop 会为它开始新的 Run。不想这样，就单独停掉它。
- **没有 Run 时停止。** 也写进 Tape。默认 Loop 看到它，就不再为它之前的后台结果开始新的 Run。（已定）
- **插件提议停一个调用。** 可以，别的插件能否决它。插件不能提议停整个 Run。它不用带 ID，因为它和状态一起写入，不会重发。已经在停的调用不能再停一次。（已定）
- **存储坏了时停止。** 照样有效，见[写入失败](kernel.md#写入失败)。（已定）
