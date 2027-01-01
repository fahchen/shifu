# Run 和输入

外面来的都用 `Shifu.push` 推进来，排队，下一个 Run 开始时一起拿走。一个 Run 是一次模型请求加上它要的工具，在 Tape 上有一条开始和一条结束。另有一个常驻的 [background Run](#background-run) 管后台的调用。

## Run

这里说的都是前台的 Run。没有特别说明时，Run 就是它。

从开始，到相关的工具都有了结局为止。（已定，[TDR-0029](../tdr/calls/TDR-0029-one-model-request-per-run.md)）工具跑完再请求模型，是下一个 Run：

```text
你：修好登录测试
Run 1  请求模型 → 读文件 → 拿到内容
Run 2  带着内容请求模型 → 改代码 → 改完
Run 3  带着结果请求模型 → “修好了”
空闲
```

- **每条线同时最多一个前台 Run，** 和一个 background Run。（已定）所以 Entry 不用记自己属于哪个 Run，看它在哪对开始和结束之间就行。后台调用的结局可能晚到，靠 `call_id` 对上原来的调用。（已定）
- **整件事没有名字。** 从你说话到“修好了”是几个 Run，Shifu 只在最后通知一次空闲。（已定）

### 开始和结束

每个 Run 写一条 `run_started` 和一条 `run_finished`，都由 `Thread` 写。每条线上，只有最后一个 Run 可能还没有结束：正在跑，或崩溃了还没接上。（已定）

| `kind` | 开它做什么 |
| --- | --- |
| `:model` | 请求模型 |
| `:call` | 只等工具，不请求模型。工具是应用要的，或刚转到前台的 |

| `status` | 怎样结束的 | `reason` |
| --- | --- | --- |
| `:completed` | 正常跑完 | `nil` |
| `:cancelled` | 有人要求停止 | `:stopped`。换到别的地方接着写时是 `:forked` 或 `:rewound`，见 [fork 和 rewind](forks.md) |
| `:failed` | 出错了 | 比如 `{:model_failed, reason}`，或 `{:plugin_crashed, plugin}` |
| `:crashed` | 一直崩溃，不再试了，见[崩溃以后接着跑](#崩溃以后接着跑) | 最后一次崩溃的，`:run_crashed` 或 `:thread_restarted` |

两种 `kind` 和四种 `status` 已定，`reason` 的写法是（提案）。

```text
main 12  run_started    kind: :model
main 13  input_received
main 14  call_requested ……
main 18  run_finished   run: {"main", 12}, status: :completed
main 19  run_started    kind: :model
main 20  call_requested 请求模型
         （节点重启，19 还没有结束）
main 21  run_restarted  run: {"main", 19}, reason: :thread_restarted
         （重新发 20 这次请求）
main 22  call_finished  {"main", 20} ok
main 23  run_finished   run: {"main", 19}, status: :completed
```

- **Run 的 ID 是 `run_started` 的位置，** 和调用 ID 一样。（提案）
- **`fresh`。** `run_started` 记着开它之前这条线是不是空闲。只看 Tape 就知道哪几个 Run 是连着的，“到空闲为止”的规则靠它。（提案）

### 什么时候开

`Thread` 在没有 Run 时，按顺序看：

1. 有排队的，就全部拿走，开一个 Run。前一个 Run 怎样结束的都一样，被停止的也是。（已定）里面有输入，`kind` 是 `:model`；只有 `{:call, …}`，是 `:call`。（提案）
2. 模型要的调用有了结局，模型还没看过，就开一个请求模型的 Run。（已定）由 Loop 判断：没有 Run 时问 `propose`，它回答 `:run`。（提案）
3. 没有 Run 时，插件在 `propose` 里提议了调用，就开一个 `:call` 的 Run 来跑它们。（提案）
4. 都没有，就是[空闲](#空闲)。

下面这些之后，第 2 步先不做，等有了新的结局。第 1 步照样做：

- **停止。** 只停当前这个 Run。有排队的，马上开下一个；没有，就空闲。（已定）
- **Run 失败，** `status` 是 `:failed`。（已定）
- **Run 一直崩溃，** `status` 是 `:crashed`。只看有没有输入，有了新的结局也不开。（已定）

### 里面怎样走

1. 把拿到的输入逐条过一遍插件，写进 Tape，告诉发送的人。`{:call, …}` 也一样，写成 `call_requested`。`run_started` 和第一条写在同一组，所以第一条被拒绝，这个 Run 就没有开始过。（提案）
2. 问插件的 `propose`。有提议就过一遍插件，写进 Tape，交给各自的 `Plugin` 去跑。
3. 有调用有了结局，就写下结局，回到第 2 步。
4. 前台调用都有了结局，也没有插件再提议，Run 就正常结束。

- **一个 Run 最多请求一次模型。** 由 Loop 保证，内核不认识模型。（提案）
- **`run_finished` 只由内核写，** 插件不用提议它。Loop 觉得做不下去时，回答 `{:fail, reason}`，这个 Run 就记 `:failed`。（提案）
- **被拦住的调用，Run 等着它。** 插件返回 `{:hold, reason}` 或 `{:wait, reason}` 时，Run 不结束，新的输入接着排队，等它有了结局再进下一个 Run。（已定）所以批准和恢复要用 [`Shifu.append`](#不排队的) 写，它不排队。（提案）应用想让新的话盖过等批准的，自己先拒绝它，再推这句话。
- **不要在 Run 里等用户说话。** 用户的话要等这个 Run 结束才进得来。想等用户，就在没有 Run 时回答 `{:wait, reason}`，Loop 就不开下一个。（提案）

### 崩溃以后接着跑

不管是 Run 自己的进程崩溃，还是 `Thread` 或节点重启，没结束的 Run 都接着跑，不另外开一个。（已定，[TDR-0032](../tdr/calls/TDR-0032-an-unfinished-run-goes-on.md)）

1. 它的工具都已经停了：`Thread` 崩溃时跟着停，只有 Run 崩溃时，各个 `Plugin` 发现它没了，就结束属于它的 Task。（已定，[TDR-0033](../tdr/calls/TDR-0033-every-task-belongs-to-a-run.md)）后台的属于 background Run，照跑。都停了，`Thread` 才往下做，不然同一个工具会有两份在跑。（提案）
2. `Thread` 写一条 `run_restarted`。
3. 已经有结局的调用不重跑。没有结局的，见[没有结局的](calls.md#没有结局的)。
4. 照[里面怎样走](#里面怎样走)从现在的状态继续：该请求模型就请求，模型要了还没创建的工具接着创建，等批准的接着等。

- **`run_restarted` 用来数次数。**（已定）`reason` 是 `:run_crashed`，只有 Run 的进程没了；`:thread_restarted`，`Thread` 或节点崩溃了；或 `:session_closed`，[正常关闭](processes.md#关闭)以后重开。（提案）
- **正常关闭不算一次。** 比如发新版本。Run 照样接着跑，等批准的接着等。（已定）
- **连续崩溃有上限，默认 5 次。** 数的是上一次清零以后，这条线上有几条 `run_restarted`，不数 `:session_closed` 的。有一个 Run `:completed` 或 `:crashed` 就清零，中间某个工具成功了不清零。（已定）`:cancelled` 也清零，因为用户点停止不是失败；`:failed` 不清零。（提案）选项叫 `max_run_restarts`。（提案）
- **马上重启，不等。** 和 OTP 一样。（已定）所以外面的服务断一秒，5 次也可能用完。
- **超过上限，** 写 `run_finished`，`status` 是 `:crashed`，订阅的人收到它和空闲的通知。Session 不关，也不自动开新的 Run。有了新的输入就开，从 0 数起。（已定）
- **请求模型已经记下失败的，** 不再请求，这个 Run 记 `:failed`。因为它的次数已经由 `Shifu.Plugins.Model` 用完了。（提案）
- **已经要求停止的不接着跑。** Tape 上有停这个 Run 的 `stop_requested`，就直接写 `run_finished`，`status` 是 `:cancelled`。（提案）
- **崩溃时不写 `run_finished`。** 只有正常跑完、失败、要求停止或超过上限才写。（已定）

```text
12  run_started     A
14  run_restarted   A            ← 连续 1 次
15  call_finished   ok           ← 不清零
16  run_restarted   A            ← 连续 2 次
18  run_finished    A :completed ← 清零
19  run_started     B
20  run_restarted   B            ← 又从 1 开始
```

### background Run

每条线有一个，管这条线上所有的后台调用：它们的 Task 属于它，结果由它过一遍插件，交给 `Thread` 写进 Tape。（已定，[TDR-0033](../tdr/calls/TDR-0033-every-task-belongs-to-a-run.md)）

```text
r2          请求模型 → 跑 deploy 和截图
            deploy 转到后台                → 交给 background Run
r2          崩溃                           → 截图停掉，deploy 照跑
r2          run_restarted，接着跑
background  deploy 完成，写下结局
```

- **常驻，只有一个。** 它负责调度，不会做完。（已定）和 `Thread` 一起启动，一起停。它自己不写 `run_started` 和 `run_finished`，每个后台调用有自己的 Entry。（提案）重启后，[断掉的后台调用](calls.md#没有结局的)各补一条结局。（已定）由 `Thread` 在开它之前写，不过插件，因为没有内容。（提案）
- **每次工具调用的 Task 恰好属于一个 Run。** 转到后台，就是从前台 Run 交给它；转到前台，就是交回去。Task 不重启。（提案）
- **它崩溃时，** 它的 Task 都停掉，`Thread` 重新开一个。（已定）前台的 Run 不受影响。5 秒内超过 5 次就放弃这条线。（提案）
- **停止前台的 Run，不影响它。** 后台的一个一个单独停。（已定）
- **它不问 `propose`，也不请求模型。** 要不要告诉模型，见[谁要的结果就告诉谁](#谁要的结果就告诉谁)。（提案）

### 空闲

没有前台 Run 要跑了，订阅的人收到 `{:idle, line}`。（已定）通知的写法是（提案）。

- **后台调用还在跑，也算空闲。** background Run 一直开着，不看它。不然只要有一个一直开着的服务，就永远等不到空闲。（已定）
- **重新打开时没事可做，不通知。** 不然刚订阅的人会以为自己的输入已经处理完了。进程崩溃后重启的照样通知，因为崩溃可能吞掉了那一条。（已定）
- **插件也用得上。** 比如 `Shifu.Plugins.Secrets` 靠它决定[密钥遮到什么时候](../../../shifu_plugins/docs/architecture/secrets.md#遮)。
- **fork 空闲，后台调用也都有了结局，** 就告诉开它的那条线，见[带回结论](forks.md#带回结论)。（已定）

## `Shifu.push`

外面来的只有这一个入口：用户的话、应用要跑的工具、传感器的数据。（已定，[TDR-0030](../tdr/calls/TDR-0030-one-way-in.md)）

```elixir
{:ok, ref} = Shifu.push("s_1", {:user, "修好登录测试"})             # ID 自动生成
{:ok, ref} = Shifu.push("s_1", {:user, "部署到生产"}, id: "m_42")   # 重发时用同一个
{:ok, ref} = Shifu.push("s_1", {:sensor, %{t: 62}})
{:ok, ref} = Shifu.push("s_1", {:call, "sync_calendar", %{days: 7}}, id: "c_1")
```

| 推进来的 | 写成 |
| --- | --- |
| `{来源, 内容}` | `input_received`，`source` 是来源，比如 `"user"`、`"sensor"`，`content` 是内容，可以是任何值 |
| `{:call, 工具, 参数}` | `call_requested`，`source` 是 `{:app, id}` |

- **`source`。** 来源是一个 atom，`:call` 除外，写进 Tape 时是字符串。模型看得到来源，比如“来自 sensor：温度 62 度”，`"user"` 的照原样。（提案）
- **由插件控制。** 和别的 Entry 一样走现有的回调：`prepare_entry` 把 `content` 改成给模型看的文字，`check_entry` 拒绝不要的。没有专门的回调。（已定）
- **每条 `input_received` 都会让下一个 Run 开始。** 只想记录、不想请求模型的，用 `custom_recorded`。（已定）
- **`id` 可以不写，** Shifu 自动生成一个。会重发的应用要自己带，每次用同一个。不然 Shifu 分不出是重发，同一句话会做两遍，见[去重](tape.md#去重)。（已定）
- **选项。** `meta`、`line`，`{:call, …}` 另有 `background`。（提案）

### 排队

- **Run 在跑时来的，等下一个 Run 开始才写进 Tape。** 所以 Tape 上的顺序，就是模型看到的顺序。（已定）
- **下一个 Run 全部拿走，** 不用应用再推一次。按来的先后写进 Tape。那个 Run 里还有模型没看过的工具结局，就一起给模型看。（已定）
- **`{:call, …}` 也排队，** 和别的外部输入一样。（已定）
- **要不要打断，由应用决定。** Shifu 只提供[停止](calls.md#停止)。（已定）
- **停止不清空队列。** 停的只是当前这个 Run，它一结束，就为排着的开下一个。停之前和停的过程中来的都一样。（已定）
- **排着的不能撤回。** 什么时候推过来，由应用决定。（已定）比如用户说“测试过了就部署到生产”，又改主意点了停止：已经推来的话，停止以后部署马上开始。应用怕用户反悔，就自己先留着，等这个 Run 结束再推。
- **队列只在内存里。** `Thread` 崩溃就没了，发送的人收到错误，用同一个 ID 再发。没写 ID 的，不知道写没写进去，再发就是新的一条。写的时候存储出错，也马上收到错误，不再排着。`status` 的 `queue` 里看得到有几条。（提案）

### 先回“已排队”，写进去再通知

`{:ok, ref}` 只表示已经排队。写进 Tape 以后，发送的进程再收到一个结果，每个 `ref` 恰好一个。（提案）

```elixir
def handle_info(message, state) do
  case Shifu.check_reply(message, state.ref) do
    {:reply, :ok} -> ...                  # 已经写进 Tape
    {:reply, {:rejected, reason}} -> ...  # 被插件拒绝，重发也没用
    {:reply, {:error, reason}} -> ...     # 说不准写没写，用同一个 ID 重发
    :no_reply -> ...                      # 是别的消息
  end
end

:ok = Shifu.await_reply(ref)              # 在脚本和测试里等结果
```

- **写进 Tape 才算收到。** 发送的人要留着这一条，直到收到结果。比如 Slack 的消息，收到 `:ok` 再告诉 Slack 已经处理。（已定，[TDR-0003](../tdr/tape/TDR-0003-log-of-facts-without-cursor.md)）
- **可能要等很久，** 等前一个 Run 结束。所以 `await_reply/2` 默认不限时。（提案）
- **这个 ID 已经在 Tape 上，** 马上收到 `:ok`，不再排队，也不再跑。（提案）

推 `{:call, …}` 时：

| 发生什么 | 写不写 Tape | 结果 |
| --- | --- | --- |
| 放行 | 写 | `:ok`，工具的结局从订阅里来 |
| 被插件要求等 | 不写 | `{:error, {:held, reason}}`，等原因没了，用同一个 ID 再推。所以可能被要求等的调用，ID 要自己写 |
| 插件拒绝，没有这个工具，或参数不对 | 不写 | `{:rejected, reason}` |

（已定）批准这样的调用时，插件看到的来源是 `{:app, id}`，参数的键已经转成字符串，要照这个写。

### 谁要的结果就告诉谁

结局都是一到就写进 Tape。要不要为它请求模型，看是谁要的：（已定）

| 谁要的调用 | 有了结局以后 |
| --- | --- |
| 模型 | 开下一个 Run 告诉它。正好有 Run 在跑，就等下一个。断在关闭或重启时的例外，见下 |
| 应用 | 只通知应用。下次请求模型时一起带上 |
| 插件 | 和模型要的一样，除非注明 `wake: false`（提案） |

- **断在重启时的后台调用，不为它开 Run。** 只通知应用，下一次开 Run 时模型会看到。（已定）不然每次重启都要付一次请求的钱。正常关闭断掉的也一样，结局的内容都是 `:restarted`，Loop 靠它认。（提案）
- **`wake`。** 写在调用的 `meta` 里，盖过上面的默认：应用写 `wake: true`，就为它请求模型。由 Loop 处理，内核不解释它。（提案）

### 不排队的

- **停止、改时限、转前台和后台，** 马上处理。（已定）
- **`Shifu.append` 和 `Shifu.assign`，** 过一遍插件就写，Run 在跑也写。它们不开 Run，但会让插件再被问一次。（提案）
- **[从里面发起的调用](processes.md#控制一次执行)。**（提案）

## 转到前台

后台的调用能再转到前台，意思是“等它”：（已定）

```text
deploy 在后台跑，属于 background Run，空闲
应用：把 deploy 转到前台   → Run 2 开始，kind 是 :call，deploy 交给它。只等，不请求模型
用户：部署好了吗？         → 排队
deploy 完成                → Run 2 结束
Run 3 开始                 → 模型拿到 deploy 的结果和用户的话，回答“部署好了”
```

- **有前台 Run 在跑，** 就交给那个 Run，写一条 `call_awaited`。（已定）
- **又转回后台，** 交回 background Run。前台的 Run 没有别的要等，就结束，排队的马上开始下一个。（已定）模型早就知道它在后台，不再说一遍，也不为此请求模型，除非带了新的说明。（提案）
- **在前台时，它跟着那个 Run。** 那个 Run 停止或崩溃，它也停掉。（已定）Run 正在停时不接，回 `{:error, :run_stopping}`，停完再转。（提案）所以转到前台有风险：部署在后台跑了 7 分钟，转过来只是想等它，等它的 Run 一崩溃，部署就断在一半，留在后台就没事。
