# 内核

内核是每个 Session 的两个 GenServer。`Agent` 管整个 Session：对外的接口、订阅、写入的顺序和存储的时限。`Branch` 管一条线：Session 和插件的状态、轮次、工具和停止。两个都一次处理一条消息，自己不跑模型、工具和插件的代码，也不读写存储，彼此只发消息。插件问完 `init`、进程都启动过之后 `Branch` 才开始处理，之前要问插件的消息先放着，见[进程](processes.md#就绪以后才开始服务)。每条线一个 `Branch`，主线和分支一样。每条线一次问一轮插件，几条线可以同时问，见[分支的进程](branches.md#进程)。

## 一轮处理

```text
Mailbox 里的一条消息（输入、应用的 Entry 和调用、调用结果、:advance）
  → 检查，变成一组 Entries
  → 在一个 Task 里，每条依次：
       prepare_entry    所有插件按顺序改写，或附加 custom 和 assigned。
                        附加的也从第一个插件开始走一遍
       revise_entry     写了它的插件倒着再改一次，不能附加
       检查参数          内核对照工具的 schema 检查一次
       check_entry      所有插件检查将要写入的内容，包括附加的
       apply_entry      在草稿 Session 上更新，所以后一条看得到前一条
  → 整组交给 Agent，带上算的时候那条线写到哪里
  → Agent 交给 TapeWriter 追加到 Tape，写成了先通知订阅的人，再告诉 Branch
  → Branch 这时才换上新的 Session，回复发送方
  → 给自己发一条 :advance，排到 Mailbox 末尾

轮到 :advance
  → 启动已写入意图的调用，取消该取消的调用
  → 问插件的 propose
  → 有提议，就同样问一遍，再整组写入
  → 没有可写的，就等下一条消息

问插件时 Branch 不停下来等：
  → 记住这一轮和之后要做的事，回到 Mailbox
  → 状态、停止和超时的工具马上处理，其他消息先放着
  → 插件答完，接着做完这一轮，再按到达顺序处理放着的消息

读写存储时 Branch 也不停下来等：
  → 发一条消息给 Agent 或 TapeWriter，记住有回答以后要做的事
  → 同样只处理状态、停止和超时的工具，其他消息先放着
  → 一次只有一个在等。存 Snapshot 不用等

停止不走这条路：
  → 正在问插件的那一轮马上结束，什么都不写
  → 停止写入 Tape，回复发送方，不问插件
  → 插件在新的 Task 里应用这条停止，再从头处理被打断的那条消息

停止来时正在读写存储：
  → 它盖住的进程马上结束，先到的结果照样留着
  → 等那一次有了结果，停止最先写，排在放着的消息前面
  → 那一次失败了，发送方收到错误，停止在重建后最先写
```

- **Agent 和 Branch 是普通的 GenServer，没有手写的 `receive`。** 插件的 Task 答完、崩溃、超时，都是它收到的一条消息。放着的消息和留在 Mailbox 里的顺序一样。（已定，[TDR-0017](../tdr/plugins/TDR-0017-plugins-run-in-tasks.md)）
- **一条消息，一组写入。** 一轮从一条消息开始，到一次追加结束，中间没有任何外部动作。（已定，[TDR-0003](../tdr/tape/TDR-0003-log-of-facts-without-cursor.md)）
- **轮到时才启动。** `:advance` 排在 Mailbox 末尾，所以已经到达的停止和消息会先处理，轮到调用意图时再启动。（已定，[TDR-0010](../tdr/calls/TDR-0010-ask-before-writing-the-intent.md)）
- **先在草稿上算。** `apply_entry` 用的是将要得到的位置。整组写成了，草稿才生效。没写成就整个丢掉，外面看不到。所以调用 ID 在追加之前就算得出来，写成后不会变。没写成的话，这个位置以后会给别的 Entry。不会弄混，因为调用在写入之后才启动，外面没人见过这个 ID。（已定）

进程退出时，Mailbox 里丢掉的消息都有办法补回来：

| 丢掉的消息 | 怎么补 |
| --- | --- |
| 输入、应用的 Entry 和调用、停止 | 没收到回复，发送方用同一个 ID 重发 |
| 调用结果 | 跑它的进程先留着结果，Branch 重启后再拿。节点重启的话，记 `unknown` |
| `:advance`、定时再问 | 重启后重新发 `:advance`，插件重新决定等多久 |

只有 Branch 崩溃时，交给它还没回答的请求由 Agent 马上回 `{:error, reason}`。（已定）

## rewind 怎样处理

```text
Branch 收到 rewind
  → ID 在 Tape 上就回 :ok；有 Run 或调用没结束回 :busy；位置没到过回 :no_such_position
  → TapeWriter 读出那个位置上没结束的调用、有没有 Run、插件列表
  → PluginManager 把要用的列表排进改动的队列，问加回来的插件的 init
  → Branch 再看一次能不能写，整组写入
  → 丢掉内存里的状态，从 Tape 重建，换上新的插件列表，回 :ok
```

写成没写成都从 Tape 重建，以 Tape 上有没有这个 ID 为准。Branch 中途重启的话，发送方收到错误，这次 rewind 不会再写。

## 写入失败

- **原地重建。** Branch 不退出，丢掉内存里的状态，从 Tape 重建，间隔越来越长。Agent 忘掉它记的位置和 ID，下次被问时从 Tape 重读。如果每次都退出，存储停几秒就会用完 Supervisor 的重启次数，连正在跑的后台任务一起停掉。（已定，[TDR-0026](../tdr/tape/TDR-0026-rebuild-when-the-tape-cannot-be-written.md)）
- **满 1 分钟就放弃。** 存储连续坏满 1 分钟，Agent 通知应用，结束整个 Session，由应用再启动，见[重试的上限](processes.md#重试的上限)。（已定，[TDR-0042](../tdr/architecture/TDR-0042-give-up-the-session-and-tell.md)）
- **存储恢复之前，不收新的输入。** 发送方收到错误，要重发。已经在跑的任务照跑。内核自己得出的结果，比如超时，留在内存里，恢复后再写。（已定）
- **两个节点误开同一个 Session。** 会一直抢写，写成过就重新算那 1 分钟，所以两边多半都不会退出。Tape 不会乱，但两边都做不成事。同一个节点上不会发生，因为名字只能登记一次。（已定）
- **存储卡住也算。** 一次追加、读取或存 Snapshot 超过 `:storage_timeout`（默认 5 秒），Agent 结束 TapeWriter，由 supervisor 换一个，按写入出错处理，发送方收到 `{:error, :storage_timeout}`。时限和重启次数见[进程](processes.md#谁坏了会怎样)。（已定）
- **停止仍然有效。** 它盖住的进程马上结束。停止先记在内存里，存储恢复后最先写。应用这时收到的是错误，因为 Tape 上还没有，要用同一个 ID 再发，直到收到 `:ok`。（已定，[TDR-0012](../tdr/calls/TDR-0012-stop.md)）Agent 或 Branch 在写下之前崩溃的话，停止就丢了：进程已经结束，调用记 `unknown`，内容是 `:lost`，Run 却接着跑。
- **两种前台调用等停止写下后才结束。** Branch 刚启动、还没读过 Tape，不知道哪些属于这个 Run；或者转到后台时出了错，不知道转成了没有。（已定）

## 崩溃恢复

1. 从 Snapshot 或开头应用全部 Entries，得到 Session。
2. 逐个处理没结束的调用，前台后台一样，没有 Run 时也做。本地任务还在跑的，直接接回来。（已定，[TDR-0013](../tdr/calls/TDR-0013-local-tasks-survive-the-agent.md)）它这期间的结果和崩溃都不会丢。
3. 没有进程的，写下结局：`unknown`，内容是 `:lost`。正在停止的记 `cancelled`。（已定）
4. 之后和正常运行走同一套规则，由 Loop 决定下一步。

关闭 Session 时被结束的调用当时不写结局，重开后走第 3 步。（已定）

写下意图之后、启动之前，Branch 或 Agent 恰好崩溃的话，分不清这个调用启动过没有，也记 `:lost`，不自动启动。（已定）

## 进程结构

```text
SessionSupervisor            one_for_one
├─ Agent                     协调整个 Session
├─ TapeWriter                读写 Tape 和 Snapshot
└─ BranchSupervisor          主线，one_for_one
    ├─ Branch                协调这条线
    ├─ EntryPipelines        问插件的 Task，问 init 的也在这里
    ├─ Plugins               one_for_one
    │   ├─ PluginManager     问 init，启动和停止插件的进程
    │   ├─ PluginChildren A  temporary
    │   │   └─ 插件 A 的进程
    │   └─ PluginChildren B  temporary
    │       └─ 插件 B 的进程
    ├─ ToolRunners
    │   └─ ToolRunner        temporary，一个调用一个
    └─ Branches              装分支，每条里面和主线一样
```

每个进程做什么、怎样就绪、怎样关闭，见[进程](processes.md)。

- **Agent 或 Branch 崩溃时本地任务接着跑。** Branch 按调用 ID 找回它们，不会有两份同时跑。任务先留着结果，等结果写进 Tape 才退出。（已定）调用活不过它的节点，见[外面的工作](tools.md#外面的工作)。
- **一个本地调用是一个 GenServer。** 工具的 `run` 就在它里面跑，不另开 Task，所以停止时只有一个进程要结束，工具捕获退出信号也拦不住。`run` 可以自己收消息，这期间内核不给它发。（已定，[TDR-0013](../tdr/calls/TDR-0013-local-tasks-survive-the-agent.md)）
- **插件自带的进程放在单独的 Supervisor 下。** 反复崩溃也不影响 Session，内核通知应用。（已定，[TDR-0014](../tdr/plugins/TDR-0014-no-lifecycle-hooks.md)）
- **Agent 重启时，插件的进程继续活着。** 所以它要监视 Agent，等 Agent 回来后从上次的位置重新订阅。
- **旁边的进程也可能单独重启。** `ToolRunners` 不在时，什么都不写，新的调用等它回来；`EntryPipelines` 不在时，这一轮等它回来。`Branch` 不因此崩溃。（已定）
- **工具和插件的进程没了，先问再写。** 退出原因分不清关闭和放弃，`Branch` 发消息问 `BranchSupervisor`，它正在关闭就不会回答。（已定）
- **空闲的 Session 少占内存。** Agent、Branch、`TapeWriter` 和 `ToolRunners` 15 秒没有消息就休眠，清掉之前的消息留下的垃圾。1,000 条输入后，两个进程的堆从 3.1 MB 降到 0.14 MB。
- **所有 Session 共用一个 `Registry`。** 它的名字必须是 atom，每个 Session 建一个，这些 atom 永远不会释放。代价是它一崩溃，这个节点上的 Session 和本地任务全停，要由应用重新启动。（已定）
- **反复崩溃的 Session 会被放弃。** 免得拖垮别的 Session。应用用 `Shifu.monitor_session/1` 知道它停了，决定什么时候再启动，见[放弃 Session](processes.md#放弃-session)。也可以放在自己的 Supervisor 下自动重启。（已定）这时每放弃一次，都算那个 Supervisor 重启了一次。启动时要问插件的 `init`，那个 Supervisor 也会等它答完，才启动排在后面的进程。
