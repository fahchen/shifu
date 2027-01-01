# 调用

模型请求和工具都是调用，都在 `Task` 里跑，由带来这个工具的插件的 `Plugin` 管。（已定）在 Run 里跑完的有 2 条 Entry，转到后台的多一条 `call_deferred`。（已定）

调用 ID 就是 `call_requested` 的[位置](tape.md#几条线)，比如 `{"main", 14}`。（提案）再试一次是新的调用，有新的 ID。`Plugin` 自己的[重试](processes.md#失败和重试)不算，还是同一个调用。（已定）交给外部服务时用 `Shifu.Tool.Context.idempotency_key/1`，见[幂等键](tools.md#幂等键)。

fork 或 rewind 从调用还没结束的地方接着写时，新的路径上记 `cancelled`，内容是 `:forked` 或 `:rewound`：只是这条路径不要它了，不是要停掉它在外面做的事。见 [fork 和 rewind](forks.md#先放下没做完的)。

## 前台和后台

调用默认在前台，属于当前的 Run，由它等着。写入 `call_deferred` 后转到后台，交给常驻的 [background Run](runs.md#background-run)，原来的 Run 不再等，任务本身不重启。（已定，[TDR-0011](../tdr/calls/TDR-0011-foreground-and-background.md)，[TDR-0052](../tdr/calls/TDR-0052-every-task-belongs-to-a-run.md)）

| 发生什么 | 前台调用 | 后台调用 |
| --- | --- | --- |
| 停止 Run | 取消 | 继续跑（已定） |
| 前台的 Run 崩溃 | 停掉，见[没有结局的](#没有结局的)（已定） | 继续跑（已定） |
| background Run 崩溃 | 继续跑 | 停掉，同左（已定） |
| 它的插件崩溃 | 停掉，记 `error`（已定） | 同左（已定） |
| 单独停这个调用 | 可以，Run 继续 | 可以，没有 Run 时也行 |
| Run 要结束 | 等它有了结局 | 不等它 |
| 跑完 | Run 接着走 | 结局一到就写进 Tape，见[谁要的结果就告诉谁](runs.md#谁要的结果就告诉谁) |

- **谁能转。** 插件在 `propose` 里提议，或应用调用 `Shifu.background`。应用也能用 `Shifu.foreground` 转回前台，见[转到前台](runs.md#转到前台)。（已定）
- **一启动就在后台。** 工具写 `background: true`，内核把 `call_deferred` 和意图一起写。单个调用也能这样写，盖过工具的默认。（已定）
- **单个调用怎样写。** 同一个工具可以这次在后台，下次在前台：（已定，[TDR-0030](../tdr/calls/TDR-0030-background-of-a-single-call.md)）
  - 插件写 `call("run_tests", %{}, background: true)`，应用写 `Shifu.push(session, {:call, "run_tests", %{}}, id: id, background: true)`。写 `false` 就在前台，工具的默认是后台也一样。
  - 模型只会填参数。想让它选，工具就多带一个参数，由带来工具的插件在 `prepare_entry` 里改 `data.background`，见[工具](tools.md)。
  - 插件看到的 `data.background` 总是 `true` 或 `false`，能改，也能拒绝。默认 Loop 拒绝在后台的模型请求。
- **同时发生。** 以 Tape 上先写的为准。先转后停 Run，它继续跑。先停 Run，它留在前台被取消。（已定）
- **不请求模型。** 调用可以在 `meta` 里注明 `wake: false`，转到后台也保留。不是模型要的调用注明了它，转到后台时的那条说明也不请求模型。（已定）内核不解释它，由 Loop 处理。

## 改时限

`Shifu.set_timeout(session, call_id, milliseconds)` 改一个正在跑的调用的时限，前台后台都行。`Plugin` 只换 timer，任务不重启。（已定）函数的名字，和下面两条，是（提案）：

- **从这一次尝试开始时算起。** 新的时限已经过了，就马上算超时。
- **不写进 Tape。** 重启以后调用已经没了，留着也用不上。

## 每个调用只有一个结局

写下 `call_finished` 后不再改。（已定，[TDR-0008](../tdr/calls/TDR-0008-one-outcome-per-call.md)）

| 发生什么 | 结局 | 内容 |
| --- | --- | --- |
| 返回 `{:ok, value}`，符合 `output_schema` | `ok` | `value` |
| 返回 `:ok` | `ok` | `nil` |
| 返回 `{:error, reason}` | `error` | `reason` |
| 返回的值不符合 `output_schema` | `error` | `{:invalid_output, errors, value}`，保留原来的值 |
| 返回不认识的东西 | `error` | `{:invalid_output, errors, returned}`，保留原来的返回值 |
| 崩溃 | `error` | `{:exit, text}` |
| 超过 `timeout`，被结束 | `error` | `:timeout` |
| 管它的 `Plugin` 崩溃了，它跟着被结束 | `error` | `{:plugin_crashed, plugin}`（提案） |
| 它的 Run 崩溃了，它跟着被结束，不再跑 | `unknown` | `:lost`（提案） |
| 返回 `{:unknown, reason}` | `unknown` | `reason` |
| 返回 `{:unknown, reason}`，但插件拒绝它 | `unknown` | `{:denied, reason}`，是插件的原因 |
| 停止，进程被结束 | `cancelled` | 无 |
| 模型或插件要的调用，参数不对，没有这个工具，或别的插件拒绝启动 | `denied` | 原因 |
| 插件拒绝结果 | `result_denied` | `%{was: :ok \| :error, reason: reason}`，不含结果本身 |
| 标了 `:fail_run` 的插件检查结果时坏了 | `result_denied` | 同上，`reason` 是 `{:plugin_crashed, plugin}`（提案） |

- **重试时，只有最后一次的结果算。** 前几次失败不写进 Tape。（提案）
- **`unknown` 只用于真的说不清的时候。**（已定）`error` 和 `cancelled` 不等于什么都没发生，都可能已经做了一部分。
- **没有从外面报告结果的办法。** 调用随进程一起结束。外面来的消息，写成输入或 `custom_recorded`，带着 ID，只算一次。（已定）

### 没有结局的

`call_finished` 只在当时写：Task、`Plugin` 或 Run 崩溃时，`Thread` 还在，就尽量写下来。正常关闭时也写。`Thread` 自己崩溃或节点没了，就没有人写。重启以后，前台的不补，因为它的 Run 会接着跑；后台的补一条，因为没有别的地方说明它断了，不补的话每次重启都会再提一遍。（已定）

所以 Tape 上可能有前台调用一直没有结局。调用被打断时，这样处理：（提案）

| 哪种调用 | 打断以后 |
| --- | --- |
| 请求模型 | 重新发，还是同一个调用，不算进它的 `max_retries` |
| 写了 `max_retries` 的工具 | 这次中断算一次失败，没用完就再跑，还是同一个调用。正常关闭的不算。后台的断在关闭或重启时，不重跑，照下一行（已定） |
| 别的工具 | 不重跑，算 `unknown`，内容是 `:lost`；后台的断在关闭或重启时，是 `:restarted` |
| 正在停止的 | 算 `cancelled` |
| fork | 不停，也不算丢，[接着做](forks.md#带回结论)。还没开起来的，现在开 |

- **当场写的。** 只有 Run 崩溃时，不再跑的写下 `unknown` 或 `cancelled`。正常关闭时也写，和 [`session_closed`](processes.md#关闭) 一组。这样的结局没有内容，不问插件。
- **后台的，重启后补一次。** `Thread` 重启后先找没有结局、也没有进程的后台调用，写下 `call_finished`，通知应用。以后重启看到它已经有结局，就不再提。写了 `max_retries` 的也不重跑，要不要再来由模型决定。不然一个每次都弄垮节点的工具会一直重跑，次数又没有地方记。（已定）为它不开新的 Run，见[谁要的结果就告诉谁](runs.md#谁要的结果就告诉谁)。
- **前台的，重启后由内核算出来。** 和当场写的结果一样。
- **算出来的不写进 Tape。** `session.calls` 里照样有 `outcome`，插件和模型看到的和写下来的一样。
- **要不要再跑，只决定一次。** 写 `run_restarted` 时，看当时的工具决定，把要再跑的写在它的 `again` 里。以后换了插件、改了 `max_retries`，也不重新决定。（已定）
- **怎么算，只看 Tape。** `run_restarted` 之前要的前台调用，到那里还没有结局，又不在它的 `kept` 和 `again` 里，就断在那里，算 `unknown`。它的 Run 已经结束，它还没有结局，也算 `unknown`。后来写下了结局，以写下的为准。
- **打断前试过几次，** 只有 Run 崩溃时，`Plugin` 还记得，接着数。`Thread` 崩溃就没了，Tape 上也没有，所以不算在内。
- **请求模型怎样认。** 内核不认识模型，看工具上的 `resend: true`，`Shifu.Plugins.Model` 的工具写了它。
- **应用不要自己从 Tape 上猜。** 用 `Shifu.call_state(session, call_id)` 问，回答是 `{:ok, :running}`、`{:ok, {:ok, value}}`、`{:ok, {:unknown, :lost}}` 这样的。
- **写下意图之后、启动之前崩溃，** 分不清启动过没有，也这样算。

## 停止

停止 Run 时，结束它的前台调用，后台调用不受影响。停止不问插件，也不排队。（已定，[TDR-0012](../tdr/calls/TDR-0012-stop.md)）

1. `Thread` 写入 `stop_requested`，回复发送方。正在过插件的那一组马上丢掉，什么都不写。
2. 结束 Run 的进程，让各个 `Plugin` 结束前台的 Task。还没启动的调用直接记 `cancelled`。
3. 正在跑的记 `cancelled`。结果已经到了的，照样过一遍插件，按结果记。它在外面启动的东西可能还在跑。
4. 前台调用都有了结局后，写 `run_finished`，`status` 是 `:cancelled`。

（已定）几种情况：

- **停止带 ID。** 同一个停止只算一次，不然回复丢了再重发，会误停后来的 Run。应用要生成并保存这个 ID。（已定）
- **只停当前这个 Run。** 停之前和停的过程中来的输入都留着，它一结束就开下一个 Run。没有排队的，就空闲，见[什么时候开](runs.md#什么时候开)。（已定）
- **模型的回答比停止先到。** 照样记 `ok`，留在对话里，但它要的工具不再启动。（已定）
- **没有 Run 时停止。** 也写进 Tape。之前的后台结局不再开新的 Run。（已定）
- **后台调用在停止之后才跑完。** 模型要的，会为它开新的 Run。不想这样，就单独停掉它。
- **插件提议停一个调用。** 可以，别的插件能否决它。插件不能提议停整个 Run。它不用带 ID，因为不会重发。已经在停的调用不能再停一次。（已定）
- **存储坏了时停止。** 照样有效，见[写入失败](kernel.md#写入失败)。（已定）
