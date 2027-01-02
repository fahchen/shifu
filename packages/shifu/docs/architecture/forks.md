# fork 和 rewind

一个 Session 只有一份 Tape，但能从更早的地方接着写，也能同时跑几条线。

- **fork。** 从某条线的某个位置分出一条新的线，去做一件事。对开它的那条线来说，它就是一个调用。它空闲时，结论就是这个调用的结局。它还留着，能[接着做](#接着做)。
- **rewind。** 一条线从更早的位置接着写，整个状态都退。

思路来自 [tape.systems](https://tape.systems)。分出来的叫“一个 fork”。（已定）用法像常见的 subagent，但它没有自己的 Tape。

主线和每个 fork 都是一条线（`line`）。主线叫 `"main"`，fork 用开它的那个调用起名：主线第 21 条开的是 `"21"`，它里面第 3 条开的是 `"21/3"`。（提案）位置、编号和路径见[几条线](tape.md#几条线)。

主线同时开两个 fork，并且写明要等它们：

| 线 | 编号 | 写入 |
| --- | --- | --- |
| `main` | 18 | `run_started` |
| `main` | 20 | 模型的回答：同时查两件事 |
| `main` | 21、22 | 两条 `call_requested` |
| `21` | 1 到 4 | `fork_started`，从 `{"main", 22}` 接着写；`main` 的 21、22 记 `cancelled`；18 的 Run 记 `run_finished`，同一组 |
| `22` | 1 到 4 | 同上 |
| `21` | 5、6 | `run_started`，`input_received` 交代的事 |
| `21` | 7 到 19 | 自己往后写，跑了几个 Run |
| `21` | 20 | `fork_reported`，带着结论 |
| `main` | 23 | `call_finished` 21，带着结论 |
| `main` | 30 | 看完结论，让 21 接着做：`call_requested` `continue_fork` |
| `21` | 21、22 | `run_started`，`input_received`，`source` 是 `"parent"` |
| `21` | 28 | `fork_reported`，带着新的结论 |
| `main` | 31 | `call_finished` 30，带着新的结论 |

## 先放下没做完的

从中间接着写，要先放下没做完的，不然同一件事会再做一遍。所以 `fork_started` 或 `thread_rewound` 的同一组里接着写：（已定）

1. 那个位置上没结束的调用，记 `cancelled`，内容是 `:forked` 或 `:rewound`。
2. 那时开着的 Run，写 `run_finished`，`status` 是 `:cancelled`，`reason` 同上。这样新的路径上，每个 Run 也都有开始和结束。（提案）

- **原来那条线照跑，** 插件看到这样的 `cancelled`，不要去停外面的东西。（已定）
- **崩在中间也不会漏。** 交代的话在开 fork 的调用的参数里。恢复时看到 `fork_started` 而没有这条输入，就写上。（已定）

## fork

```elixir
{:ok, ref} = Shifu.fork(session, "用方案 B 试一遍", id: "f_1")                  # 带着之前的对话，继承插件
{:ok, ref} = Shifu.fork(session, "查一下这个库", id: "f_2", from: {"main", 0})  # 从空白开始
{:ok, ref} = Shifu.fork(session, "查一下这个库", id: "f_3", config: "research") # 用起过名字的插件列表
{:ok, ref} = Shifu.fork(session, "查一下这个库", id: "f_4", plugins: [WebSearch, DefaultLoop])
{:ok, ref} = Shifu.fork(session, "再试一种写法", id: "f_5", line: "21")         # 在 fork 21 下面再开一个
```

它写的是一条 `call_requested`，排队和回答与推 `{:call, …}` 一样。（提案）去重、批准、时限和停止，都是调用本来就有的。

- **默认带着之前的对话，** 也能从空白开始。（已定）
- **默认和开它的那条线并行。** 结论回来时再告诉模型。写 `background: false`，当前的 Run 就等它。（已定）
- **数量不限，fork 里能再开 fork。** 想限制，就写插件在 `check_entry` 里拒绝。（已定）
- **设计和行为都和主线一样。** 排队、空闲、崩溃、恢复和后台调用都是同一套规则，不为 fork 另写。（已定）不同只来自一点：它是一条线开的，所以空闲时要告诉那条线。它有自己的 Run、队列、前台和后台、停止和审批。`push`、`append`、`assign`、`stop`、`background`、`foreground`、`set_timeout`、`rewind`、`fork` 都能带 `line:`，不带就是主线。（已定）
- **`from:`** 要在被 fork 的那条线的路径上，不然回 `{:error, {:no_such_position, from}}`。（已定）
- **能给 fork 推消息，** 和推给主线一样，空闲的也行。（已定）写了 `fork_closed` 以后再推，就拒绝，原因是 `:fork_closed`。（提案）
- **插件。** 继承、用名字，或直接传一份列表，见[每条线各有一份](plugin-list.md#每条线各有一份)。（已定）
- **共用文件。** 几个 fork 改同一个目录会互相盖掉。要不要分开、怎样合回来，由模型自己决定，Shifu 不管。（已定）

### 带回结论

| 什么 | 怎样回到开它的那条线 |
| --- | --- |
| 结论 | 就是调用的结局。由 Loop 给出，默认是 fork 里模型的最后一条回答（已定） |
| 过程 | 留在 Tape 上，不进对话（已定） |
| 插件的状态 | 不带回来。要算总量的插件[看整条 Tape](#看整条-tape-的插件)（已定） |

- **什么时候带回。** 每次空闲，后台调用也都有了结局的时候。（已定）还有后台调用在跑，它知道自己在等什么，先不带回。它自己开的 fork 空闲了，不算在跑。（提案）
- **两边各写一次。** 先在 fork 的线上写 `fork_reported`，再在开它的线上写 `call_finished`。崩在中间，恢复以后接着写第二条，因为结论是内容。一个调用只能有一个结局，所以不会算两次。（已定）空闲了还没写 `fork_reported` 就崩溃，也一样：它恢复后照平时看自己是不是空闲，是就写。（提案）
- **Loop 怎样给结论。** 放在 `assigns.conclusion`，空闲时内核取它。没有，或上次报告以后只跑过 `:call` 的 Run，就是 `nil`。（提案）
- **带上断掉的后台调用。** fork 把测试放到后台，说“测试在跑了”，这时断电。重启后测试补一条 `unknown`，和主线一样不开新的 Run，所以 fork 空闲，结论还是“测试在跑了”。开它的那条线要知道测试断了，才能让它重新跑。（已定）所以 `fork_reported` 和 `call_finished` 都在 `meta` 里写上 `lost: [调用 ID]`，列出最后一个 Run 开始以后断掉的。`call_finished` 的 `meta` 里还有 `fork`，是哪条线。默认 Loop 把这两样写进给模型看的说明。（提案）

| 发生什么 | 开它的那条线得到 |
| --- | --- |
| 最后一个 Run 是 `:failed` | `error` 和它的 `reason`，fork 还能接着做（已定） |
| 最后一个 Run 是 `:crashed` | `error`，`:crashed`，fork 还能接着做（已定） |
| fork 启动不了 | `error` 和原因（已定） |
| 还没写下 `fork_started` 就停掉或关掉 | `cancelled`，带 `opened: false`，不能再接着做。`fork_started` 后来才写进去也一样：存储可能已经报了超时，又把它写完（提案） |
| 它的 `Thread` 反复崩溃，被放弃 | `error` 和原因，不能再接着做（已定）。写 `fork_closed`（提案） |
| 超过时限 | `error`，`:timeout`。它在跑的都停掉。时限从写下 `fork_started`，或接着做的那个 Run 开始算起，应用让它做的也算，重启后接着算。fork 留着，还能接着做（提案） |
| 单独停掉它 | `cancelled`。它在跑的全停，后台的和它开的 fork 也一样（已定）。fork 留着，还能接着做（提案） |
| 开它的那条线停 Run | 前台的一起停，后台的接着跑，和别的调用一样 |
| 等它的 Run 崩溃 | 不停，因为它不是 Task，进度都在自己的线上。接着跑的 Run 继续等它（提案） |
| `Thread` 或节点重启 | 不算丢，不算 `unknown`。从 Tape 恢复，接着做（已定） |

### 接着做

fork 空闲以后留着，直到开它的那条线说不要了。（已定，[TDR-0034](../tdr/calls/TDR-0034-an-idle-fork-can-go-on.md)）`continue_fork` 和 `close_fork` 这两个名字也已定。下面没有标（已定）的都是（提案）：

```text
main  要一个 fork                    call 21
21    改代码，把测试放到后台，说“测试在跑了”
      （断电，重启，测试补一条 unknown）
21    空闲，fork_reported           结论“测试在跑了”，断了一个后台调用
main  call 21 有了结局，开一个 Run   模型看到测试断了
main  continue_fork 21，“重新跑一遍”   call 30
21    收到一条输入，来源是 parent，重新跑测试
21    空闲，fork_reported           结论“B 方案可行”
main  call 30 有了结局，开一个 Run
main  close_fork 21
21    fork_closed
```

- **每次让它做事，都是一次新的调用，** 结局就是它下一次空闲时的结论。所以一个调用仍然只有一个结局，前台、后台、时限和停止也照用。
- **开它的那条线说的话，走 `push` 那条路，** `source` 是 `"parent"`，输入 ID 是 `{:shifu_fork, 调用 ID}`，重启后也不变，所以不会漏，也不会写两遍。fork 正在跑，就排队，进它的下一个 Run。
- **哪条结论回答哪个调用，看话写在哪里。** `fork_reported` 之前已经写在 fork 线上的，才由它回答，并列在它的 `calls` 里。两个 `continue_fork` 进了同一个 Run，得到同一个结论，各有各的结局。停掉其中一个，只有它记 `cancelled`，fork 为另一个接着做；都停了，fork 才停。
- **停掉或超时，只停它在做的。** 话还没写进 fork 的线，就不再写。停掉以后 fork 也报告一次。没有人在等的事，比如要它的调用已经有了结局，也停掉。
- **没有调用在等时，也要让开它的那条线知道。** 比如应用直接对空闲的 fork 说了一句话，它做完又空闲。这时在开它的那条线上也写一条 `fork_reported`，下次请求模型时一起带上，不为它开 Run，因为不是模型要的。
- **谁来说。** 模型用两个工具，`continue_fork` 带着是哪个 fork 和要说的话，`close_fork` 说不要了，见 [`Shifu.Plugins.Forking`](../../../shifu_plugins/docs/architecture/forking.md)。应用用 `push` 带 `line:`，和 `Shifu.close_fork(session, line)`。
- **不要了，** 就停掉它在跑的，结束它开的 fork，再写 `fork_closed`，结束它的子树。在等它的调用，`close_fork` 的记 `ok`，别的记 `cancelled` 或 `error`，`:fork_closed`。
- **从最下面开始，每条线都写自己的 `fork_closed`。** 关 `21` 时，先是 `21/3/5`，再是 `21/3`，最后是 `21`。这样只看一条线，就知道它关了没有。（已定，[TDR-0038](../tdr/calls/TDR-0038-every-line-writes-that-it-is-closed.md)）不要了和 rewind 的原因，下面的和上面的一样。上面的是反复崩溃才关的，下面的写 `:closed`，因为崩溃的不是它们。
- **`fork_closed` 由谁写。** fork 有进程就自己写，等它开的都写了以后。没有进程，由开它的那条线的 `Thread` 写在 fork 的线上，它下面的也由这个 `Thread` 写：上面的没有进程，下面的也不会有，所以没有别人能写，也不用为了关掉它们开进程。一次写一条，中间照样回答别的消息，不然下面有几百个空闲 fork 时，这条线会停住好几秒。还没写过 `fork_started` 的，没有线可以结束，它的调用记 `cancelled` 就行。
- **关到一半断电，** 已经写了的就关了，上面的还开着。模型的 `close_fork` 和 rewind 在 Tape 上，恢复以后接着关。应用的 `Shifu.close_fork` 还没有回答，要再调一次。
- **上面的关了，下面的就算关了，** 不管有没有读到下面那条。两条线在 Tape 上没有先后，重放时可能先读到上面的。下面的也可能没有那一条：上面的崩溃时，它的第一组还在写，等上面的都关了才写进 Tape，这时没有谁再替它写。
- **空闲的 fork 不算在跑，** 所以不挡开它的那条线 rewind。退到分出它的位置之前，对话里已经没有它了，就写 `fork_closed`；退到之后，它照样留着。看的是开它的那个调用还在不在路径上。
- **重启以后还在。** 没有 `fork_closed` 的都能接着做，发新版本不会丢掉它。（已定）空闲的不马上开回来，用到时，或它开的 fork 报告了它还没抄下时，再从 Tape 恢复，不然开着几百个空闲 fork 的 Session，重启一次要重放几百条线。里面的 fork 要用，就从外到里一层层开。`status` 列出没结束的，不为它们开进程：没有进程的只有 `%{state: :idle}`。
- **数量不限，** 和开 fork 一样。不要了的没有说，就一直占着内存，应用从 `status` 看得到，可以自己关掉。

## rewind

rewind 退整个状态：对话、每个插件的状态、[插件列表](plugin-list.md)，都是那一刻的。只有这一种，应用和模型用的是同一个。（已定，[TDR-0023](../tdr/tape/TDR-0023-rewind-takes-back-the-whole-state.md)）

```elixir
:ok = Shifu.rewind(session, "r_1", {"main", 12})
```

1. 从那个位置往回找最近的一份 Snapshot，它要在这条线的路径上，都没有就从头算。
2. 从它重放到那个位置。只更新状态，不请求模型，也不跑工具。
3. 写 `thread_rewound` 和[没做完的](#先放下没做完的)，从这里接着往后走，等新的输入。

- **摘要之前、之后都能退。** 原来的消息一直在 Tape 上。退到摘要之前，对话又变长，可能会再写一次摘要。（已定）
- **还有事在跑，就拒绝。** 这条线上有 Run、后台调用或 fork 在跑，应用收到 `{:error, :busy}`，什么都不写。（已定）所以在跑的 fork，只有里面的模型能退它自己。空闲的，应用也能用 `line:` 退。（提案）
- **收过的 ID 不退。** 重说一句话要用新的 ID。（已定）
- **退不了的。** 文件、已经发出的消息、花掉的钱。
- **能退到哪里。** `{"main", 0}` 是空白，主线到过的位置（包括 rewind 丢开的），或一个 fork 最后空闲时的位置。（已定）
- **采用一个 fork。** 把主线 rewind 到那个 fork 最后的位置，对话、状态和插件列表就都是它的。主线在分开之后写的不算了。（已定）那个 fork 也就结束了，写 `fork_closed`，因为主线接着它往下写。（提案）要正好是它线上的最后一条，它空闲后应用追加的也算。
- **跟着作废。** 主线退到分出 fork 的位置之前，那个 fork 就不能再采用了。（已定）
- **回答。** `:ok`、`{:error, :busy}`、`{:error, {:no_such_position, position}}`，或插件起不来等原因。出错时什么都不写。同一个 ID 再发是 `:ok`，只写一次。（已定）
- **插件列表。** 和要用的不一样时，加回来的插件先问 `init`，同一组最后写一条 `plugins_changed`。问的时候 Session 照常工作，到写的时候又有东西在跑，就回 `:busy`。路径上没有列表，就用现在的。（已定）

## 看整条 Tape 的插件

有的插件记的是确实发生过的事：用掉的量、改过的文件、审计。rewind 以后它们也不该变少。插件的 `init` 返回 `whole_tape: true`，自己就看整条 Tape：（已定）

| | 看自己的线，默认 | 看整条 Tape |
| --- | --- | --- |
| 看到哪些 Entry | 这条线的路径 | 所有线的，包括 rewind 丢开的 |
| rewind 以后 | 一起退 | 先退，再把丢开的那些补看一遍，等于没退 |
| 适合 | 对话、摘要 | `Budget`、`AutoLint`、审计 |

- **只有 `apply_entry` 会看到别的线的 Entry。** 传进来的 Session 仍是自己这条线的，所以别的线的调用要用 `Shifu.Entry.position/1` 自己记。它在这时改的 `assigns` 算在这条线上。（已定）
- **结果不能依赖不同的线谁先谁后。** 同一条线上的按编号先后来。每条线写成以后，才把 Entry 发给别的线，重放时的先后也可能不同。所以 `Budget` 可能多用几次才拦住。（已定）
- **它自己也会被退掉。** 退到加它之前，它就不在列表里了，之后不再记。

## 工具怎样 fork 和 rewind

工具能 fork 和 rewind，用不着新的接口。给模型用的那几个由 [`Shifu.Plugins.Forking`](../../../shifu_plugins/docs/architecture/forking.md) 带来，别的插件也能自己写。

### `run: :fork`

开 fork 的工具写 `run: :fork`，不跑任何函数。（已定）

- **Tape 上只有一个调用。** 写下时就带 `fork: true`，参数照原样，所以重启后照样能接着做。插件在 `check_entry` 里能拦。（已定）
- **参数。** `task` 是交代的话。`blank: true` 从空白开始，否则接着开它的那条线现在的地方。`config` 是应用起过的名字，传列表或没起过的名字都记 `denied`。给不了位置，也拿不走整个 fork。（已定）

### `run: :continue` 和 `run: :close`

也不跑任何函数。（提案）

- **Tape 上的调用。** 写下时带 `fork: :continue` 或 `fork: :close`，不用看现在的插件列表，就知道它是什么。
- **参数。** `line` 是哪个 fork，`:continue` 还有 `task`。只能是这条线自己开的，不然记 `denied`，原因是 `{:no_such_line, line}`。已经结束的，`:continue` 记 `denied`，`:fork_closed`；`:close` 照样是 `ok`。

### 返回 `{:rewind, 退到哪里, 留的话}`

退回去的工具，`run` 仍是普通函数，返回这个，由内核接着做。（已定）

- **退到哪里。** 一个位置，或 `:last_input`：最后一条 `input_received` 之后。模型的 rewind 留下的话不算，应用和插件送来的输入都算。位置要在这条线现在的路径上。（已定）
- **什么时候退。** 同一个 Run 的其他前台调用结束后。同一个回答里有两个 rewind，只做前一个，后一个记 `error`，`:busy`。（已定）从别的调用里面发起的，不能退，记 `error`，`:busy`。（已定）
- **一组里写什么。** 这个调用的 `call_finished`（`ok`，值是 `%{rewound_to: 位置}`），这个 Run 的 `run_finished`，`thread_rewound`，那个位置上[没做完的](#先放下没做完的)，要换插件列表时的 `plugins_changed`，下一个 Run 的 `run_started`，和留的话。都在一组里，所以崩溃时要么没退，要么退了而且话还在。（提案）
- **留的话。** 一条 `input_received`，`source` 是 `"rewind"`，`meta` 是 `%{rewound_to: 位置}`。（提案）
- **问插件。** 问这个结局和这句话，看到的是退之前的 Session，这样读过的密钥还能遮掉。（已定）
- **不做的时候。** 什么都不退，这个调用记 `error`：`:busy`，`:in_background`（它自己在后台），`{:no_such_position, 位置}`，`:no_input`，`:stopped`，插件拒绝这句话的原因，或插件起不来的原因。插件拒绝结果时记 `result_denied`，也不退。（已定）
- **正在排队的输入不受影响。** 它们还没写进 Tape，和留的话一起进下一个 Run。（已定）
- **fork 里也能退。** 只退这条线，不换插件。退不到交代的话之前。（已定）

## 进程

每个 fork 是开它的那条线的 `Forks` 下面的一个 `SessionSupervisor`，里面和主线一样，见[监督树](processes.md#监督树)。（已定）

- **开。** 轮到开 fork 的调用时，开它的 `Thread` 启动这棵子树。新的 `Thread` 自己写 `fork_started` 和交代的话，所以一条线只有一个进程在写。启动不了，开它的调用记 `error` 和原因，不再试。（已定）
- **停和带回结论。** 对开它的 `Thread` 来说，fork 像一个 Task：空闲时报告结论。写了 `fork_closed`，才结束它的子树。停掉它时，先让它自己写完停止和没结束的调用，5 秒没有反应才直接结束。（已定，5 秒是提案）直接结束的也没有关掉，下次用到时从 Tape 恢复。
- **插件的进程。** 继承的插件，自带的进程和开它的那条线共用。每条线有自己的 `Plugin`，因为它要记这条线上的执行。（提案）
- **对外。** 应用只用 Session 的 ID 和 `line:`。订阅收到的 Entry 带着线和编号。（已定）
- **开它的 `Thread` 崩溃，** fork 一起停，恢复时再开回来，从 Tape 接着做。（已定）
- **被放弃的 fork，** 可能留下没有结局的调用，因为已经没有谁去写。在等它的调用记 `error`，它和它下面的 fork 就都算结束。（已定）开它的那条线先替它下面的写 `fork_closed`，再替它写，原因是 `{:failed, 原因}`。没有调用在等，就在开它的那条线上写一条 `fork_reported`。（提案）

代价：每个 fork 有自己的一份对话和几个空闲的进程，多占内存。插件会被几条线同时问，回调里用到共用的进程或文件，要自己处理好。
