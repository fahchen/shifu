# rewind 和分支

一个 Session 只有一个 Agent 和一份 Tape，但能从更早的地方接着写，也能同时跑几条分支。**写好了一部分：** `branched` 这种 Entry、路径、位置和编号、按路径找 Snapshot，见 [tape.md](tape.md#几条线)；`Shifu.rewind`、看整条 Tape 的插件、分支的进程、`Shifu.fork` 和 merge。给模型用的 `mark` 和 `rewind` 在 `Shifu.Branching` 里。分支换一套插件和给模型用的 `fork` 还没有。见[实现的顺序](#实现的顺序)。

- **rewind。** 一条线从更早的位置接着写，整个状态都退。
- **fork。** 开一条分支去做一件事。对开它的那条线来说，它就是一个调用。
- **merge。** 分支的结论，就是这个调用的结局。

思路来自 [tape.systems](https://tape.systems)。分支的用法像常见的 subagent，但它不是另一个 Agent，所以叫分支（`branch`）。（已定）

## 一份 Tape，几条线

所有线都写在同一份 Tape 上，用关系区分。（已定，[TDR-0032](../tdr/tape/TDR-0032-branches-on-one-tape.md)）

- **每条 Entry 带 `branch`。** 没写的是主线，所以旧的 Tape 照样能读。（已定）
- **`branched`。** 新加的一种 Entry，只写关系：哪条线，从哪个位置接着写。写在一条新的线上就是 fork，写在已有的线上就是 rewind。只有内核能写。（已定）
- **路径。** 从 `branched` 往回接起来的那些 Entry。一条线的 Session 从它的路径算出来，路径以外的不算。（已定）
- **位置和编号。** Tape 上的位置只有一个序列，所有线一起往后排。每条线另外各编各的号，从分开的地方接着数，能从 Tape 算出来，不用存。（已定，[TDR-0033](../tdr/calls/TDR-0033-number-in-the-line-as-call-id.md)）
- **调用 ID 是线上的编号。** Session 里原来放位置的地方，比如 `run.started_at` 和 `source` 的 `{3, 1}`，也都是编号。没有开过分支时，两个数一样。（已定）
- **用过的编号不再用。** rewind 之后，从这条线用过的最大编号接着往上数。采用了别的分支，就从两边最大的接着数。（提案）
- **分支的名字。** 用开它的调用 ID：主线上 21 号调用开的是 `"21"`，它里面 25 号调用开的是 `"21/25"`。（已定）
- **对外要带上分支。** 跑调用的进程的名字和幂等键用 Session、分支和编号合成，主线的和现在一样。（已定）

主线同时开两条分支，并且写明要等它们：

| 位置 | 线 | 编号 | 写入 |
| --- | --- | --- | --- |
| 20 | 主线 | 20 | 模型的回答：同时查两件事 |
| 21、22 | 主线 | 21、22 | 两条 `call_requested` |
| 23 到 27 | 分支 21 | 23 到 27 | `branched`、`stop_requested`，21 和 22 记 `cancelled`，`run_finished`，同一组 |
| 28 到 32 | 分支 22 | 23 到 27 | 同上 |
| 33、34 | 分支 21、22 | 都是 28 | 各一条 `input_received`，交代的事 |
| 35 到 49 | 两条分支 | 各编各的 | 交替往后写 |
| 50 | 分支 21 | | `run_finished`，结论在它前面 |
| 51 | 主线 | 23 | `call_finished` 21，带着结论 |

## `branched` 后面写什么

从中间接着写，要先放下没做完的，不然同一件事会再做一遍。用复制的办法试过 1,856 个分叉点：不加停止，1,476 个一启动就重做旧的事，加了剩 23 个。

| 谁写的 | 同一组里接着写 | 然后 |
| --- | --- | --- |
| 应用的 rewind | 停止，没结束的调用记 `cancelled`，有 Run 就结束它 | 等新的输入（已定） |
| fork | 同上 | 分支收到交代的话，当作一条 `input_received`（提案） |
| 模型的 rewind | 没结束的调用记 `cancelled`，再写模型留的话，当作一条 `input_received` | Run 接着跑（已定） |

- **这时的 `cancelled`，内容写 `:branched`。** 说明只是这条线不要了，原来那条线照跑，插件不要去停外面的东西。（已定）
- **交代的话和留的话是普通的输入。** 照样问插件。所以换掉的 Loop 不用认识 `branched`，也能用 fork 和 rewind。（提案）
- **崩在中间也不会漏。** 交代的话在开分支的调用的参数里。重启后看到 `branched` 而没有这条输入，就补写。（提案）

## rewind

rewind 退整个状态：对话、每个插件的状态、[插件列表](plugin-list.md)，都是那一刻的。只有这一种，应用和模型用的是同一个。（已定，[TDR-0035](../tdr/tape/TDR-0035-rewind-takes-back-the-whole-state.md)）

```elixir
:ok = Shifu.rewind(agent, "r_1", 12)                # 主线退到 Tape 位置 12
:ok = Shifu.rewind(agent, "r_2", 40, branch: "21")  # 分支 21 退到位置 40
```

1. 从那个位置往回找最近的一份 Snapshot。它要在这条线的路径上，不在就从两条路径分开的地方往回找，都没有就从头算。
2. 从它重放到那个位置。只更新状态，不请求模型，也不跑工具。
3. 写 `branched`，从这里接着往后走。

- **摘要之前、之后都能退。** 原来的消息一直在 Tape 上。退到摘要之前，对话又变长，可能会再写一次摘要。（已定）
- **还有事在跑，就拒绝。** 这条线上有 Run、后台调用或分支没结束，应用收到 `{:error, :busy}`，什么都不写。（已定）
- **收过的 ID 不退。** 重说一句话要用新的 ID。各条线共用一份 `ids`，由 Agent 管。（提案）
- **退不了的。** 文件、已经发出的消息、花掉的钱。
- **采用一条分支。** 把主线 rewind 到那条分支最后的位置，对话、状态和插件列表就都是它的。主线在分开之后写的不算了。（已定）

`Shifu.Tape` 的 `load_snapshot` 多一个参数，返回某个位置之前最近的一份。JSONL 已经把旧的留在文件里，内存适配器要改成留几份。第一版只给主线存 Snapshot。

分支不能 rewind：没做完的分支总有 Run 或调用，做完的不再收东西，所以带 `branch:` 只会回 `{:error, :busy}`，写过的 ID 回 `:ok`。（提案）

写好的主线 rewind 是这样：

- **回答。** `:ok`、`{:error, :busy}`、`{:error, {:no_such_position, position}}`，或插件起不来等原因。出错时什么都不写。同一个 ID 再发是 `:ok`，只写一次。
- **能退到哪里。** 0，主线到过的位置（包括 rewind 丢开的），或一条做完的分支最后的位置。
- **同一组。** `branched`；有 Run 或没结束的调用时接着 `stop_requested`、各个调用的 `cancelled`（内容 `:branched`）；有 Run 时再写 `run_finished`；路径上的插件列表和要用的不一样时，最后写一条 `configured`。
- **这个停止怎么认。** 它的 `data` 里有 `all: true`，连后台调用也算停止，所以默认 Loop 不会因为它们的结果去问模型。只有内核这样写。（提案）
- **插件列表。** 经过 [PluginManager 的队列](plugin-list.md#运行时改)，加回来的先问 `init`。问的时候 Session 照常工作，到写的时候又有东西在跑，就回 `:busy`。
- **路径上没有列表。** 用现在的，并写进新的路径，重开时才找得到。（提案）

## fork

```elixir
:ok = Shifu.fork(agent, "用方案 B 试一遍", id: "f_1")              # 带着之前的对话，继承插件
:ok = Shifu.fork(agent, "查一下这个库", id: "f_2", from: 0)        # 从空白开始
:ok = Shifu.fork(agent, "查一下这个库", id: "f_3", config: "research")  # 用起过名字的插件列表
:ok = Shifu.fork(agent, "查一下这个库", id: "f_4", plugins: [WebSearch, DefaultLoop])
:ok = Shifu.fork(agent, "再试一种写法", id: "f_5", branch: "21")   # 在分支 21 下面再开一条
```

它写的是一条 `call_requested`，回答和 `Shifu.call` 一样。去重、批准、时限和停止，都是调用本来就有的。

- **默认带着之前的对话，** 也能从空白开始。（已定）
- **默认和开它的那条线并行。** 结论回来时再告诉模型。单次调用写 `background: false`，那条线就等它。（已定）
- **数量不限，分支里能再开分支。** 想限制，就写插件在 `check_entry` 里拒绝。（已定）
- **分支里和一个 Session 一样。** 有自己的 Run、前台和后台、停止、审批和输入。`send_input`、`append`、`assign`、`call`、`stop`、`background`、`rewind`、`fork` 都能带 `branch`，不带就是主线。（已定）
- **`from:`** 要在被 fork 的那条线的路径上，不然回 `{:error, {:no_such_position, from}}`。（提案）
- **有分支没做完时，插件列表不能改，** 回 `{:error, :busy}`：分支用的就是主线的插件和进程。（提案）
- **能给在跑的分支发消息。** 它做完以后再发，就拒绝。（已定）
- **插件。** 继承、用名字，或直接传一份列表，见[每条线各有一份](plugin-list.md#每条线各有一份)。（已定）
- **共用文件。** 几条分支改同一个目录会互相盖掉。要不要分开、怎样合回来，由模型自己决定，Shifu 不管。（已定）

## merge

| 什么 | 怎样回到开它的那条线 |
| --- | --- |
| 结论 | 就是调用的结局。由 Loop 给出，默认是分支最后一条回答（已定） |
| 过程 | 留在 Tape 上，不进对话（已定） |
| 插件的状态 | 不带回来。要算总量的插件[看整条 Tape](#看整条-tape-的插件)（提案） |

- **什么时候算做完。** 它的 Run 结束了，后台调用和它开的分支也都有了结局。（已定）
- **Loop 怎样给结论。** 在它写的 `run_finished` 的 `meta` 里放 `:conclusion`，放 `:error` 就记 `error`。什么都不放，值是 `nil`。停掉的 Run 记 `cancelled`。默认 Loop 放分支最后一条回答，模型一直失败时放原因。（提案）
- **先写分支的 `run_finished`，再写 `call_finished`。** 崩在中间，重启后补写第二条。一个调用只能有一个结局，所以不会合两次。（已定）

| 发生什么 | 开它的那条线得到 |
| --- | --- |
| 模型一直请求失败 | `error` 和原因 |
| 超过时限 | `error`，`:timeout`。它在跑的都停掉。时限从写下 `branched` 算起，重启后接着算 |
| 单独停掉它 | `cancelled`。它开的分支也全停，后台的也一样，因为结论没有地方放了（已定） |
| 开它的那条线停 Run | 前台的一起停，后台的接着跑，和别的调用一样 |
| 节点重启 | 不算丢，不记 `unknown`。从 Tape 恢复，接着做（已定） |

## 看整条 Tape 的插件

有的插件记的是确实发生过的事：用掉的量、改过的文件、审计。rewind 以后它们也不该变少。插件在 `init` 里注明，自己就看整条 Tape：（已定）

| | 看自己的线，默认 | 看整条 Tape |
| --- | --- | --- |
| 看到哪些 Entry | 这条线的路径 | 所有线的，包括 rewind 丢开的 |
| rewind 以后 | 一起退 | 先退，再把丢开的那些补看一遍，等于没退 |
| 适合 | 对话、摘要 | `Budget`、`AutoLint`、审计 |

- **只有 `apply_entry` 会看到别的线的 Entry。** 传进来的 Session 仍是自己这条线的，所以别的线的调用要用 `{entry.branch, call_id}` 自己记。（提案）
- **结果不能依赖不同的线谁先谁后。** 别的线的 Entry 会晚一点才到，重放时的先后可能不同。所以 `Budget` 也可能多用几次才拦住。（提案）
- **它自己也会被退掉。** 退到加它之前，它就不在列表里了，之后不再记。

要改的例子：`SlackBridge` 只在主线上发回答。`Budget` 和 `AutoLint` 看整条 Tape。`Builds` 看到 `:branched` 不去停构建。

## 让模型自己用

一个插件带三个工具，应用不加它，模型就没有：（已定）

- **`fork`。** 开一条或几条分支。换插件时只能选应用起过的名字。
- **`mark`。** 做一个记号。
- **`rewind`。** 写一段话，说明做了什么、得出什么，然后退回去。默认退到最近一次用户输入之后，也能退到记号。

规则：

- **不设限制。** 能退过用户说的话，也能退掉后来加的插件，包括审批。不想这样的应用，写插件在 `check_entry` 里拒绝这个调用。（已定）
- **同一个回答里别的前台调用先跑完。** 还有后台调用或分支在跑，就告诉模型 `:busy`，由它自己停掉或等。（已定）
- **一次写入三条。** 这个调用的结局、`branched`，和模型留的话。前一条留在丢开的那段里。（提案）
- **提醒文件没有退。** 插件在那段话后面，附上丢开的这段里跑过哪些工具。（提案）
- **挑一个或合起来。** 只有结论和文件的改动留下。整条采用只由应用来做。（已定）

留下的对话一个字没变，所以服务端的缓存和之前的推理签名还能用。Claude 要在请求里加缓存标记才会缓存，现在没有加，另外做。

工具的 `run` 仍是普通函数，返回 `{:fork, 交代的话, 选项}` 或 `{:rewind, 退到哪里, 留的话}`，由内核接着做。（提案）

`mark` 和 `rewind` 写好了，在 `Shifu.Branching` 里。具体是这样：（提案）

- **退到哪里。** Tape 位置，或 `:last_input`：最后一条 `input_received` 之后。模型的 rewind 留下的话不算，应用和插件送来的输入都算。位置要在这条线现在的路径上。
- **记号。** 在做记号的那个回答的调用全部结束处，所以退到记号不会丢它们的结果。名字放在 `assigns.marks`，和别的状态一起从 Tape 算出来。
- **什么时候退。** 同一个 Run 的其他前台调用结束后。同一个回答里有两个 rewind，只做前一个，后一个记 `error`，`:busy`。
- **一组里写什么。** 这个调用的 `call_finished`（`ok`，值是 `%{rewound_to: 位置}`）、`branched`、那个位置没结束的调用的 `cancelled`（`:branched`）、路径上的插件列表和要用的不一样时的 `configured`，最后是留的话。没有 `stop_requested`，Run 接着跑。
- **留的话。** 一条 `input_received`，`input_id` 是 `{:rewind, 分支, 调用 ID}`，`meta` 是 `%{rewound_to: 位置}`。`branched` 的 `meta` 一样，`branch_id` 是 `nil`。
- **问插件。** 问这个结局和这句话，看到的是退之前的 Session，这样读过的密钥还能遮掉。
- **不做的时候。** 什么都不退，这个调用记 `error`：`:busy`（有后台调用），`:in_background`（它自己在后台），`{:no_such_position, 位置}`，`:no_input`，`:stopped`，`:new_input`，插件拒绝这句话的原因，或插件起不来的原因。插件拒绝结果时记 `result_denied`，也不退。
- **没看过的输入不丢。** 模型被问到带这个 rewind 的回答之后，又来了输入（rewind 留下的话不算），这个调用记 `error`，`:new_input`，什么都不退。模型下一次就能看到它，可以再退。开始时查 Tape，问插件期间写下的也算。写这一组时还在排队的输入收到 `{:error, :rebuilding}`。
- **默认 Loop。** 看到带 `rewound_to` 的 `branched`，还没创建的调用不再创建。内容是 `:branched` 的 `cancelled` 不算模型请求失败。

## 进程

每条分支一个独立的进程，由 Agent 调度。只有 Agent 排写入的顺序。（已定）主线也是一条分支，每条线自带一整套进程。（已定，[TDR-0039](../tdr/architecture/TDR-0039-a-supervisor-per-line.md)）整棵树和每个进程做什么，见[进程](processes.md)。

```text
SessionSupervisor
├─ Agent
├─ TapeWriter
└─ BranchSupervisor             主线
    ├─ Branch
    ├─ EntryPipelines           问插件，每条线一次一轮，几条线可以同时问
    ├─ Plugins                  主线的插件，继承的分支也用这一份
    ├─ ToolRunners              主线的调用
    └─ Branches
        ├─ BranchSupervisor 21
        │   ├─ Branch
        │   ├─ EntryPipelines
        │   ├─ Plugins          只有分支 21 自己换的插件
        │   ├─ ToolRunners
        │   └─ Branches
        │       └─ BranchSupervisor 21/25
        └─ BranchSupervisor 22
```

- **开。** 轮到开分支的调用时，开它的那条线的 `Branch` 在自己的 `Branches` 下面启动一个 `BranchSupervisor`，和启动工具一样。新的 `Branch` 自己写 `branched` 和交代的话，所以一条线只有一个进程在写。
- **写。** 分支算好一组，交给 Agent，写成了才生效。主线正在问插件时也马上写。
- **停和合并。** 对开它的那条线来说，分支像一个 `ToolRunner`：做完报告结论，等结论写进那条线，才结束它。停掉它时，先写停止，等它自己写完没结束的调用和 Run，没有反应才直接结束。结束的是整个 `BranchSupervisor`，它的工具、插件和再开的分支一起停，由一个临时的 Task 来做，Agent 不等。（提案）
- **插件的进程。** 继承的插件用开它的那条线的，分支的 `Plugins` 只放它自己换的。（提案）
- **对外。** 应用仍然只和 Agent 打交道。`status` 注明是哪条分支，订阅收到的 Entry 同时带位置、分支和编号。

| 什么坏了 | 影响到 | 怎样恢复 |
| --- | --- | --- |
| 问插件时崩溃或超时 | 那条线 | 过一会儿再问，和现在一样 |
| `Branch` | 那条线。它的工具和它开的分支照跑 | 自己重启，从 Tape 恢复。连续坏几次就放弃这条分支，它开的分支一起停，开它的调用记 `error` |
| Agent | 所有线停一下，工具照跑 | 分支不用停，等 Agent 回来，各自从 Tape 重建 |
| 写不进 Tape | 所有线停一下，工具照跑 | 各自重建 |

节点重启后，每条线恢复时看到没做完的分支，就自己开回来。（提案）

代价：每条分支有自己的一份对话和几个空闲的进程，多占内存。插件会被几条线同时问，回调里用到共用的进程或文件，要自己处理好。

## 改掉的现有规则

实现之后，这些要跟着改：

| 现在 | 以后 |
| --- | --- |
| Session 总是对应整条 Tape（[tape.md](tape.md)） | 每条线对应自己的路径 |
| 八种 Entry | 加 `branched` 和 `configured` |
| `call_id` 是 Tape 上的位置（[calls.md](calls.md)） | 是线上的编号 |
| 每个调用只有一条 `call_finished` | 每条线上只有一条 |
| 一个 Session 同时只有一个 Run（[README](README.md#概念)） | 每条线一个 |
| 只用最新的 Snapshot | 能按位置找 |
| 一个 Session 一次只问一轮插件（[kernel.md](kernel.md)） | 每条线一次一轮 |

## 实现的顺序

等[新的进程结构](processes.md#实现的顺序)第 3 步合并后再开始，每一步一个 PR：

1. [插件列表](plugin-list.md)存进 Tape，运行时能改。它不靠分支。已经写好。
2. `branch`、`branched`、线上的编号、按路径重建、按位置找 Snapshot。已经写好。
3. `Shifu.rewind`，连同看整条 Tape 的插件。已经写好。
4. `Branches`，开、停、合并分支。没有分支时，行为不变。已经写好。
5. `Shifu.fork` 和 merge，继承插件，能再开分支。已经写好。
6. 每条分支换一套插件。
7. 给模型用的 `fork`、`mark` 和 `rewind`，连同一个同时查几件事的例子。
