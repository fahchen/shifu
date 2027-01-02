# 进程

每个 Session 有自己的一棵监督树。`Thread` 协调一条线，`Run` 编排一次模型请求和它要的工具，后台的由常驻的 background Run 管，`Plugin` 管每一次执行，`Task` 真正干活。主线和 fork 用同一套结构。

## 监督树

```text
Shifu.Supervisor                rest_for_one
├─ Shifu.Registry
└─ Shifu.Sessions               DynamicSupervisor
    └─ SessionSupervisor        rest_for_one，主线
        ├─ Thread               协调这条线，写它的 Tape
        ├─ Plugins              DynamicSupervisor
        │   ├─ Plugin           每个插件一个
        │   └─ PluginChildren   每个带进程的插件一个，里面是插件自带的进程
        ├─ Workers              DynamicSupervisor
        │   ├─ Run              前台的，同时最多一个
        │   ├─ Run              background Run，常驻，只有一个
        │   └─ Task             一次执行一个
        └─ Forks                DynamicSupervisor
            └─ SessionSupervisor   每个开起来的 fork 一个，里面和主线一样
```

`Plugins`、`Workers` 和 `Forks` 里的都是 `temporary`，坏了由监视它的进程处理，见[谁坏了会怎样](#谁坏了会怎样)。（已定，[TDR-0026](../tdr/architecture/TDR-0026-one-thread-per-line.md)）

- **按 Session 组织。** 外面只放所有 Session 共用的：`Registry`，和装 Session 的 `Shifu.Sessions`。关掉一个 Session，它的 Run、Task、插件和 fork 都跟着停。（已定）
- **一条线一个 `SessionSupervisor`。** 主线的直接放在 `Shifu.Sessions` 下，fork 的放在开它的那条线的 `Forks` 下，所以停一条线只停一棵子树。（已定）
- **Run 和 Task 放在一起。** 对 supervisor 来说都一样：坏了不自动重启，由监视它的进程处理。（已定）background Run 虽然常驻，也放在这里，由 `Thread` 在插件都试过一次以后开。（提案）
- **名字。** 只装一堆同类进程的，用复数。管一套不同的进程，才叫 Supervisor。（已定）

## 谁做什么

| 进程 | 负责 | 不做 |
| --- | --- | --- |
| `Thread` | 对外的接口，保存这条线的 Session，写这条线的 Tape，启动和重启插件，排队，开 Run，把写下的调用交给 `Plugin` | 不跑插件的代码 |
| `Run` | 编排一次模型请求和它要的工具，决定下一步交给谁，等结果 | 不管超时和重试 |
| background Run | 拥有这条线上所有后台调用的 Task，把它们的结果过一遍插件，变成结局 | 不问下一步，不请求模型 |
| `Plugin` | 开 Task，记下每次执行的状态，管超时、重试和放弃，换它属于哪个 Run，那个 Run 没了就结束它 | 不在自己的进程里跑慢的代码 |
| `Task` | 真正干活：一次工具调用，或一次回调 | 不记状态，干完就没 |

（已定，[TDR-0027](../tdr/plugins/TDR-0027-the-plugin-runs-every-execution.md)）

- **`Plugin` 进程由 Shifu 自带。** 计时、重试和放弃统一在里面做，写插件的人只写回调和配置。（已定）
- **一次执行。** 一次工具调用，或一次回调，比如 `check_entry` 看一条 Entry。它归带来这个工具或这个回调的插件管。（已定）
- **每个 `Thread` 只写自己的线。** 不同的线不用互相等，见 [Tape](tape.md#几条线)。（已定）
- **Entry、通知和流式输出都从 `Thread` 发给订阅的人。** 分开发的话，可能先看到结局，后看到输出。（已定）
- **Session 在进程之间复制。** `Run` 把它交给 `Plugin`，`Plugin` 再交给 `Task`。长的文字不复制，只传引用。（已定）

## 走一遍

用户说“修好登录测试”：

```text
应用 → Thread   push，回答“已排队”
Thread          没有 Run，写 run_started，开 Run 1
  Run 1         让各个插件过一遍这条输入，交给 Thread 写进 Tape，通知发送的人
  Run 1         问插件下一步，Loop 提议请求模型
  Run 1 → Shifu.Plugins.Model 的 Plugin → Task   请求模型 → 要读文件
  Run 1 → Files 的 Plugin → Task         读文件 → 内容
  Run 1         没有下一步了
Thread          写 run_finished。Loop 说还有模型没看过的结果，开 Run 2
  Run 2         请求模型 → “修好了”
Thread          写 run_finished。没有别的了，通知“空闲”
```

Run 怎样开始和结束、消息怎样排队，见 [Run 和输入](runs.md)。一条 Entry 怎样经过插件再写进 Tape，见[内核](kernel.md#写一组-entry)。

## 控制一次执行

```text
登记     Run 让 Thread 写 call_requested，Thread 记下调用 ID → 插件
调用     写好以后 Thread → Plugin → Task，有时限就开 timer
归谁     Plugin 记着每个 Task 属于哪个 Run，监视那个 Run，它没了就结束它的 Task
改时限   应用 → Thread → Plugin，换 timer
转后台   应用 → Thread → Plugin，改成属于 background Run → 告诉前台的 Run：不用等了
转前台   应用 → Thread → Plugin，改成属于前台的 Run → 告诉它：等它。没有就开一个
结果     Plugin → Thread → 它属于的那个 Run，过一遍插件 → Thread 写下结局
```

（已定）`Thread` 直接找 `Plugin`，不经过 Run，因为转到后台以后，原来的 Run 可能已经结束了。

- **从里面发起的调用。** 工具或插件的进程在跑的过程中又要的调用，比如取密钥，不排队，马上跑，和要它的那个调用属于同一个 Run，那个调用转到后台，它也跟着转。不然 Run 等工具，工具等排队，谁也动不了。插件自带的进程要的，属于前台的 Run。（提案）怎样写，见[工具](tools.md#在工具里再调用工具)。

## 失败和重试

一次执行抛异常、退出、返回错误或超过时限，都算失败。由它的 `Plugin` 决定要不要再试。（已定）

| 执行 | 默认 | 试完还不行 |
| --- | --- | --- |
| 工具 | 不重试，因为可能有副作用。工具可以写 `max_retries` | 错误就是结局，交给模型 |
| 回调 | 再试 5 次，隔 0.2、0.4、0.8、1.6、3.2 秒 | 跳过这个插件，标了 `:fail_run` 的让 Run 失败，见[插件坏了](plugins.md#插件坏了) |
| 请求模型 | 它也是工具，由 `Shifu.Plugins.Model` 写次数，见[模型](../../../shifu_plugins/docs/architecture/model.md#失败和重试) | 这次请求失败，Run 记 `:failed` |

（已定，[TDR-0031](../tdr/calls/TDR-0031-retry-by-kind.md)）

- **一次执行重试几次，Tape 上都只有一个调用和一个结局。** 每次重试前，订阅的人收到 `{:retrying, call_id, reason}`。（提案）
- **时限按每一次尝试算。** 超时也算一次失败。（已定）
- **能停。** 等着重试的，和正在跑的一样，停止时马上结束。（已定）

## 启动

1. `Thread` 启动，读这条线的 Tape，得到[插件列表](plugin-list.md)和状态。（已定）
2. 按列表的顺序，让 `Plugins` 逐个开 `Plugin`。（已定）
3. 每个 `Plugin` 在 Task 里跑自己的 `init`，需要的话再开 `PluginChildren`。（已定）
4. 都试过一次，`Thread` 开 background Run（提案），从 `:starting` 变成 `:ready`，开始处理排队的消息。（已定）

- **就绪之前。** 发来的输入先排队，`status` 和停止一直能用。（已定）
- **`start_session` 等到问完所有的 `init`。** 有一个失败，就返回那个错误，Session 不启动。不等插件自带的进程。（已定）等的是调用它的进程，不是监督树，所以慢的插件挡不住别的 Session。同一个 ID 的上一个被强行杀掉时，留下的进程也由它来等，每个最多等 `leftover_timeout`，默认 5 秒，见 [TDR-0035](../tdr/architecture/TDR-0035-isolate-by-session-id.md)。（已定）
- **插件自带的进程起不来，** 只停这个插件的进程，记 `:stopped`，通知应用，不挡住别的。它们一共最多用 `init_timeout`，默认 30 秒。（已定）
- **自带的进程在启动时不能等 Session 的回答，** 两边会互相等。放到它的 `handle_continue` 里。（已定）
- **运行时加、改、去掉插件，也由 `Thread` 来做，** 见[运行时改](plugin-list.md#运行时改)。（已定）

`status` 的 `plugins` 里看得到每个插件的进程怎样了：

| 状态 | 意思 |
| --- | --- |
| `:no_processes` | 它不带进程 |
| `:starting` | 正在启动 |
| `:running` | 都在跑 |
| `:stopped` | 起不来，或反复崩溃被放弃了。改它的选项，或 Session 重开时再启动 |

## 关闭

监督树按启动的反序停：fork → Run 和 Task → 插件和它们的进程 → `Thread`。先停的总是没人再用的。（已定）

- **关闭不是停止。** 重开时从 Tape 恢复，没结束的 Run 接着跑，见[恢复](kernel.md#恢复)。（已定）
- **正常关闭要在 Tape 上记一笔，** 重开后才知道不是崩溃，不算进[连续崩溃的次数](runs.md#崩溃以后接着跑)。（已定）
  - 每条线的 `Thread` 最后停，停之前写一条 `session_closed`。同一组里，被打断又不再跑的调用也写下结局。只在有没结束的 Run 或调用时才写，所以空闲的 Session 反复开关，Tape 不会变长。（提案）
  - 重开后的 `run_restarted`，`reason` 是 `:session_closed`。（提案）
  - 存储坏了写不进去，或系统没等它关完就杀掉，就按崩溃算。supervisor 等 `Thread` 的时间要比适配器的时限长。（提案）
  - 开 fork 的那条线崩溃时，fork 跟着被关掉，它自己没有坏，所以也写 `session_closed`。（提案）
  - [放弃 Session](#放弃-session) 不是正常关闭，不写。（提案）
- **`Thread` 先分清是关闭还是坏了。** Run、Task 或插件没了，光看退出原因分不出来。所以先发消息问 `SessionSupervisor`：它照常回答，就是坏了。它正在关闭，就不会回答，那就什么都不记。（已定）
- **插件开始停了，就不再写 Entry，** 只有 `session_closed` 和同一组里的结局例外，因为它们没有内容。不然去密钥的插件已经不在，密钥会写进 Tape。所以插件的进程在退出时发的，发送的人会收到错误。（已定）
- **由调用 `close_session` 的进程自己做，** 慢的不拖住别的 Session。同一个 ID 马上再启动，会等旧的完全停下。放在应用自己的 supervisor 下的，回 `{:error, :not_found}`。（已定）

## 谁坏了会怎样

| 什么坏了 | 结果 |
| --- | --- |
| `Task` | `Plugin` 收到 `:DOWN`，按[失败和重试](#失败和重试)再试或放弃（已定） |
| `Plugin` | `Thread` 重启它，最多再试 5 次，每次隔一样久，由 `:plugin_restart_delay` 定，默认 1 秒（已定）。它启动的 Task 全部结束，前台和后台的都一样，只限这条线上的这个插件（已定）。自带的进程一起停，等着的 Run 收到失败（提案） |
| 插件自带的一个进程 | 按它自己写的方式重启。5 秒内超过 3 次就放弃，记 `:stopped`，通知应用（已定） |
| 前台的 `Run` | 各个 `Plugin` 结束属于它的 Task，后台的不受影响。`Thread` 写 `run_restarted`，让同一个 Run [接着跑](runs.md#崩溃以后接着跑)（已定） |
| background Run | 各个 `Plugin` 结束属于它的 Task，也就是所有后台的，前台的不受影响（已定）。`Thread` 马上重新开一个（提案） |
| `Thread` | 后面的全部停掉，再从 Tape [恢复](kernel.md#恢复)。没结束的 Run 接着跑，开起来的 fork 接着做（已定）。正在跑的调用见[没有结局的](calls.md#没有结局的) |
| `Plugins` | `Workers` 和 `Forks` 一起重来。`Thread` 还在，像每个 `Plugin` 都崩溃了一样：正在跑的调用记 `error`，重新启动插件，Run 接着跑，fork 开回来（提案） |
| `Workers` | `Forks` 一起重来。`Plugin` 还在，像两个 Run 都崩溃了一样（提案） |
| `Forks` | 有事在做的 fork 开回来接着做，空闲的用到时再开，别的不受影响（提案） |
| 写不进 Tape | `Thread` 隔一会儿再试，满 1 分钟放弃整个 Session，见[写入失败](kernel.md#写入失败)（已定） |
| `Registry` | 这个节点上的 Session 全停，由应用重新启动（已定） |

- **插件不交给 `Plugins` 自动重启。** `DynamicSupervisor` 的重启次数是合着算的，一个插件一直崩，会把别的插件也带走。（已定）
- **`Thread` 反复崩溃，** 这条线就放弃。主线就是[放弃 Session](#放弃-session)，fork 是在等它的调用记 `error`，不能再接着做。（已定）由开它的那条线写 `fork_closed`，[它下面的先写](forks.md#接着做)。（提案）次数要比 [Run 的上限](runs.md#崩溃以后接着跑)多，不然 Run 还没到上限，整个 Session 先被放弃了。默认 5 秒内超过 10 次；应用把 Run 的上限调大，它跟着变成两倍。（提案）
- **反复恢复。** `Thread` 每次恢复都要重放 Tape，正在跑的长任务会被打断。它只协调和写 Tape，不跑别人的代码，很少会崩溃。（已定）
- **内核发错了消息，收到的进程就崩溃，** 日志里看得到，不悄悄丢掉。晚到的回答和工具、插件留下的消息不算，照样丢掉。（提案）

### 重试的上限

每一种重试都有上限，到了就往上交：监视它的进程决定重启、放弃，还是不要它了接着跑。（已定，[TDR-0024](../tdr/architecture/TDR-0024-every-retry-has-a-limit.md)）

| 什么坏了 | 谁来再试 | 上限 | 然后 |
| --- | --- | --- | --- |
| 读写不了 Tape | `Thread` | 连续坏满 1 分钟 | 放弃整个 Session |
| 回调 | 它的 `Plugin` | 再试 5 次，约 6 秒 | 跳过插件，或让 Run 失败 |
| 工具 | 它的 `Plugin` | 工具写的 `max_retries`，默认 0 | 错误就是结局 |
| `Plugin` 崩溃，或启动以后 `init` 出错 | `Thread` | 再试 5 次，每次隔 `:plugin_restart_delay`，默认共约 5 秒 | 照插件的标记：不带它接着跑，或放弃这条线 |
| 插件自带的进程 | 它的 `PluginChildren` | 5 秒内超过 3 次 | 记 `:stopped`，通知应用 |
| fork 开不起来 | 不再试 | | 开它的调用记 `error` 和原因 |
| 前台的 Run 崩溃，或被 `Thread` 的崩溃打断 | `Thread`，马上 | 连续 5 次，跑完一个 Run，或被停止，才清零 | Run 记 `:crashed`，空闲，等新的输入 |
| background Run | `Thread`，马上 | 5 秒内超过 5 次 | 放弃这条线（提案） |
| `Thread` | `SessionSupervisor` | 5 秒内超过 10 次，或 `:max_run_restarts` 的两倍，取大的 | 放弃这条线 |

- **为什么不全交给 supervisor。** 它立刻重启，几毫秒就用完次数。所以由监视的进程隔一会儿再试。Run 例外，马上重启（已定）。
- **存储怎样算连续坏。** 从第一次出错算起，写成一组就清零。15 秒没有再出错，也重新算。只在又出错时才看满没满。（提案）
- **每次都通知。** 应用收到 `{:plugin_crashed, crash}`，试完还坏再收到 `{:plugin_failed, plugin}`。（已定）
- **1 分钟不能改。** 应用要早一点放弃，就自己 `close_session`。（已定）

### 放弃 Session

放弃就是整个 Session 停下，别的 Session 不受影响。Tape 还在。

- **由应用再启动。** 用同一个 ID 再 `start_session`，就从 Tape 接着跑。存储还没好时马上返回错误，应用过一会儿再试。（已定，[TDR-0025](../tdr/architecture/TDR-0025-give-up-the-session-and-tell.md)）
- **放弃之前先通知。** 订阅的人收到 `{:session_failed, reason}`，比如 `{:session_failed, {:storage, :down}}`。（已定）因为插件放弃时，是 `{:session_failed, {:plugin_crashed, plugin}}`。（提案）
- **fork 里存储坏满 1 分钟，也放弃整个 Session，** 因为它们用同一份 Tape。（提案）
- **也能从外面监视。** `Shifu.monitor_session/1` 监视整个 Session，不管它怎么停的都收到 `:DOWN`。没有这个 Session 时回 `{:error, :not_found}`。（已定）

  ```elixir
  {:ok, ref} = Shifu.monitor_session("s_1")

  receive do
    {:DOWN, ^ref, :process, _pid, _reason} -> ...  # 过一会儿再 start_session
  end
  ```

- **放在应用自己的 supervisor 下时要小心。** 存储还没好的话，每次重启都马上失败，那个 supervisor 当场用完次数，旁边的进程也一起停。这样的应用，要在自己的进程里监视它，隔一会儿再启动。

## 代价

- **`Thread` 崩溃会打断正在跑的工具。** 跑几个小时的事不要放在调用里，见[外面的工作](tools.md#外面的工作)。
- **写 Tape 时 `Thread` 停着等。** 存储卡住时，`status` 和停止要等到适配器超时才有回应，见[存储](tape.md#存储)。
- **每次执行开一个 Task，多复制两次 Session。** 复制一千条消息约 0.5 毫秒。Shifu 不以性能为先。
