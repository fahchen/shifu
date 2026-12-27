# 进程

每个 Session 有自己的一棵监督树。协调的进程和干活的进程分开，主线和分支用同一套结构。**设计已定，还没有实现。** 现在的代码见[内核](kernel.md#进程结构)，会被这里改掉的，列在[改掉的现有规则](#改掉的现有规则)。

## 监督树

```text
Shifu.Supervisor                rest_for_one
├─ Shifu.Registry
└─ Shifu.Sessions               DynamicSupervisor
    └─ SessionSupervisor        one_for_one，temporary
        ├─ Agent                协调整个 Session
        ├─ TapeWriter           读写 Tape
        └─ BranchSupervisor     主线，one_for_one
            ├─ Branch           协调这条线
            ├─ EntryPipelines
            │   └─ EntryPipeline        temporary，带着 Entry 问一轮插件
            ├─ Plugins                  one_for_one
            │   ├─ PluginManager        问 init，启动和停止插件的进程
            │   └─ PluginChildren       temporary，每个带进程的插件一个
            │       └─ 插件自带的进程
            ├─ ToolRunners
            │   └─ ToolRunner           temporary，一个调用一个
            └─ Branches                 有了 fork 才加
                └─ BranchSupervisor     temporary，每条分支一个，里面和主线一样
```

没有写重启方式的都是 `permanent`。（提案）

- **按 Session 组织。** 外面只放所有 Session 共用的：`Registry`，和装 Session 的 `Shifu.Sessions`。`Shifu.Setups` 去掉，插件的 `init` 在 Session 里问。（已定，[TDR-0038](../tdr/architecture/TDR-0038-coordinate-or-work.md)）
- **主线也是一条分支。** 每条线自带一整套，分支里的 `Branches` 装它再开的分支。（已定，[TDR-0039](../tdr/architecture/TDR-0039-a-supervisor-per-line.md)）
- **名字。** 只装一堆同类进程的，用复数，和 `Shifu.Sessions` 一样。管一套不同的进程，才叫 Supervisor。干活的进程按“对象加动作”取名。（已定）

## 谁做什么

按处理的对象和处理的方式来分，不按插件分。（已定）

- **协调的进程** 保存状态、排先后、决定交给谁。它不跑可能慢或会崩溃的代码，所以一直能响应停止和 `status`。
- **干活的进程** 只处理一种对象，把结果交回去。坏了就丢掉或重启。

| 进程 | 怎样处理 | 负责 |
| --- | --- | --- |
| `Agent` | 协调整个 Session | 对外的接口，分派给各条线，排写入的顺序，通知订阅的人，开、停和合并分支 |
| `Branch` | 协调一条线 | 这条线的 Session 和插件的状态，什么时候问插件，启动和停止工具，执行停止，插件是否就绪 |
| `TapeWriter` | 一直活着 | 追加一组 Entries，读 Tape，存取 Snapshot |
| `EntryPipeline` | 问完一轮就结束 | 让 Entry 依次经过每个插件，提出下一条，恢复时补看旧的。只算出要写什么，自己不写 |
| `ToolRunner` | 一个调用一个 | 跑工具，留着结果，等写进 Tape 才退出 |
| `PluginManager` | 协调插件 | 问 `init`，留着结果，启动和停止插件的进程，告诉 `Branch` 它们怎样了 |

- **写入的顺序只由 `Agent` 排。** 两个进程同时编位置，就会写乱。（已定）
- **Entry、通知和流式输出都从 `Agent` 发给订阅的人。** 分开发的话，可能先看到结局，后看到输出。（已定）
- **过一条 Entry 和提出下一条，在同一个 `EntryPipeline` 里。** 插件提出来的，马上要在同一轮里再过一遍别的插件。（已定）
- **`init` 归 `PluginManager`。** 每个插件开一个临时的 Task 来问，卡住或崩溃也不影响它自己。（已定）`Branch` 重启时直接向它要结果，不用再问。两边只发消息，不互相等，因为启动插件的进程可能很慢。（提案）

## 一条输入怎样走

1. `Agent` 收到输入，交给它要去的那条线的 `Branch`。
2. `Branch` 开一个 `EntryPipeline`，问插件能不能收、要怎么改。
3. `Branch` 把算好的一组交给 `Agent`。`Agent` 排好顺序，编上位置，交给 `TapeWriter`。
4. 写成了，`Agent` 回复发送的人，通知订阅的人和 `Branch`。`Branch` 这时才换上新的状态。
5. `Branch` 再开一个 `EntryPipeline`，问下一步。有新的调用，也是先写进 Tape，再启动 `ToolRunner`。
6. 结果回来，从第 2 步再来，直到没有下一步。

规则：

- **一次只写一组。** 前一组有了结果，才交下一组。（已定）
- **算好之后那条线又写了别的，就重算。** 比如中间来了停止。`Agent` 拒绝过期的那组，`Branch` 从头处理那条消息。（提案）
- **停止不排队。** `Agent` 直接交给 `Branch`，正在问的那一轮马上结束，不问插件。它排在其他还没写的组前面，正在写的那一组先写完。（提案）
- **`Agent` 自己只留四样：** 最后的位置、收过的 ID、还没有结局的调用、订阅的人。前三样重启后从 Tape 得出。（提案）
- **`Branch` 恢复时，先向 `Agent` 登记。** `Agent` 丢掉上一个 `Branch` 还没写的组，等正在写的写完，再告诉它最后的位置。它读到这个位置为止，直接向 `TapeWriter` 要。不然刚好晚一步写成的那组，它会看不到。上一个留下的 `EntryPipeline` 也先结束。（提案）

## 就绪以后才开始服务

都准备好，这条线才开始处理：（已定）

1. `Agent` 先启动，等着。
2. `PluginManager` 向 `Agent` 要插件列表，问完所有插件的 `init`。这时 `start_session` 返回。有一个失败，就返回那个错误，Session 结束。以后列表[存进 Tape](plugin-list.md)了，`Agent` 要先读到它。
3. `Branch` 恢复这条线的状态。
4. 每个插件的进程都启动过一遍。起不来的记成 `:stopped`，通知应用，不挡住别的。（提案）
5. `Branch` 从 `:starting` 变成 `:ready`，开始处理。

- **之前发来的输入先排队，** 就绪了再按顺序处理。`status` 和停止一直能用。（已定）状态还没恢复时，停止先记在内存里，恢复后最先写，和存储坏了时一样。（提案）
- **只在启动时排队。** 启动时读不了 Tape，或就绪以后存储坏了，照旧回错误，见[写入失败](kernel.md#写入失败)。（提案）
- **等 `init` 的是启动 Session 的进程，不是监督树。** 整棵树马上启动完，之后才开始问，所以一个慢的插件不会挡住别的 Session。放在应用自己的 Supervisor 下时，排在后面的进程仍然等它问完。（提案）
- **`Branch` 记着每个插件的进程怎样了，** `status` 的 `plugins` 里看得到。不带进程的单独标出来。（已定）

  | 状态 | 意思 | 之后 |
  | --- | --- | --- |
  | `:no_processes` | 它不带进程 | 不变 |
  | `:starting` | 正在启动 | 都起来了是 `:running`，有一个起不来是 `:stopped` |
  | `:running` | 都在跑 | 反复崩溃，被放弃了是 `:stopped` |
  | `:stopped` | 停了 | `Plugins` 重启时，或 Session 重开时，回到 `:starting` |

- **一个插件的进程，有一个起不来就全停。** 其余的也不留。（提案）
- **`Plugins` 重启时，这条线回到 `:starting`。** 正在跑的工具不停，新的先不开始。（提案）
- **自己的进程里不能等就绪。** 插件的进程在启动时等 Session 的回答，两边就会互相等。这样的事放到它的 `handle_continue` 里。（提案）

## 关闭

按启动的反序，先停的总是没人再用的，不需要另外一个进程来安排：（已定）

分支 → 正在跑的工具 → 插件的进程 → `EntryPipeline` 和 `Branch` → `TapeWriter` → `Agent`

- **`Branch` 先分清是关闭还是坏了。** 工具、分支或插件的进程没了，光看退出原因分不出来。所以先不写，发消息问一下装它的那个 supervisor：它照常回答，就是坏了，按下面的表处理；它正在关闭，就不会回答，那就什么都不记，也不再开始新的工作。（提案）
- **被关掉的工具不记成 `error`。** 重开后和节点重启一样记 `unknown`，内容是 `:lost`。正好在那一刻写下、还没启动的调用也是。被关掉的分支，重开后接着跑。（提案）
- **插件的进程开始停了，就不再写任何 Entry。** 正在问的那一轮，交出去之前再看一次它们是不是都还在，不在就丢掉。不然去密钥的插件已经没有了自己的进程，密钥会写进 Tape。所以插件在退出时写的，不保证写得进去，发送的人会收到错误。（提案）
- **关闭由调用 `close_session` 的进程自己做，** 慢的不拖住别的 Session。放在应用自己的 Supervisor 下的，仍然回 `{:error, :not_found}`。同一个 ID 马上再启动，会等旧的完全停下，再开新的。（提案）

## 谁坏了会怎样

里面都是 `one_for_one`，谁崩溃就只重启谁。（已定）

| 什么坏了 | 影响到 | 怎样恢复 |
| --- | --- | --- |
| `ToolRunner` | 那个调用 | 记 `error`，不自动再跑 |
| `EntryPipeline` 崩溃或超时 | 那一轮 | 什么都不写。之后怎样处理，见[插件出错时](plugins.md#插件出错时) |
| `Branch` | 那条线停一下。工具、插件的进程和它开的分支照跑 | 从 Tape 恢复，按调用 ID 接回工具 |
| `Agent` | 所有线停一下，工具照跑 | 从 Tape 得出位置和 ID。各条线当作写入失败，各自重建。订阅的人要重新订阅 |
| `TapeWriter` 崩溃或卡住 | 写入 | 见下面 |
| `PluginManager` | 插件的启动和停止 | 停掉留下的 `PluginChildren`，重新问 `init`，这条线回到 `:starting`。问不出来就过一会儿再问，不结束 Session（提案） |
| 插件的一个进程 | 那个进程 | 按它自己写的方式重启 |
| 插件的进程反复崩溃 | 那个插件 | 放弃它的 `PluginChildren`，记 `:stopped`，通知应用。Session 照常 |
| `Branch` 反复崩溃 | 那条线，连同它的工具 | 主线整套重启，还不行就放弃 Session。分支直接放弃，开它的调用记 `error`（提案） |
| `Registry` | 这个节点上所有 Session | 由应用重新启动 |

**重启次数合在一起算。** `Agent`、`TapeWriter` 和主线的 `BranchSupervisor` 在同一层，5 秒内一共超过 3 次，就放弃这个 Session。

**存储卡住时，** `Agent` 到时限就结束 `TapeWriter`，和写入出错一样处理：各条线从 Tape 重建，不收新的输入，停止仍然有效，见[写入失败](kernel.md#写入失败)。（提案）

- **时限从开始处理那一次算起，** 排队的时间不算，不然读一条很长的 Tape 会让后面的写入超时。读按段来，每段各算。（提案）
- **默认 5 秒，可以在启动时改，不能太短。** 每次结束 `TapeWriter` 都算重启一次，5 秒内超过 3 次，Session 就没了。（提案）
- **被结束的那次写入，可能晚一点才写成。** 不会乱，因为下一次追加的位置对不上，会再重建一次。

## 发输入

`send_input` 发出去就返回，真正写进 Tape 以后，再告诉发送的人。（已定，[TDR-0040](../tdr/calls/TDR-0040-send-first-learn-later.md)）

```elixir
{:ok, ref} = Shifu.send_input(agent, "m_1", "你好")

# 在 GenServer 里
def handle_info(message, state) do
  case Shifu.check_reply(message, state.ref) do
    {:reply, :ok} -> ...                  # 已经写进 Tape
    {:reply, {:rejected, reason}} -> ...  # 被插件拒绝，重发也没用
    {:reply, {:error, reason}} -> ...     # 说不准写没写，用同一个 ID 重发
    :no_reply -> ...                      # 是别的消息
  end
end

# 在脚本和测试里，等结果
:ok = Shifu.await_reply(ref)
```

- **`{:ok, ref}` 只表示发出去了。** 写进 Tape 才算收到，这一条没有变。所以发送的人要留着这条输入，直到收到结果。比如 Slack 的消息，收到 `:ok` 再告诉 Slack 已经处理。（已定）
- **每次都恰好有一个结果。** `Agent` 不在，或在写入前崩溃，也会收到 `{:error, reason}`。（已定）发送的人只监视 `Agent`，所以 `Branch` 崩溃或被放弃时，由 `Agent` 替它回答。（提案）
- **用 OTP 现成的 `:gen_server.send_request`。** `check_reply/2` 和 `await_reply/2` 只是包一层，名字是提案。（提案）
- **只改 `send_input`。** `append`、`assign`、`call` 和 `background` 照旧等到写进 Tape 才返回，就绪之前会一直等，默认 5 秒超时。`stop` 不等就绪。（提案）

## 代价

- **一组 Entry 要多过两个进程。** 从 `Branch` 到 `Agent`，再到 `TapeWriter`，每次复制一份。长的文字不复制，只传引用。和写存储、请求模型比很小。
- **每条线多几个空闲的进程。**
- **内核的核心要重写一遍。** `Agent` 现在的代码大部分搬到 `Branch`。

这份设计来自读代码和讨论，没有试跑过。

## 改掉的现有规则

实现之后，这些要跟着改：

| 现在 | 以后 |
| --- | --- |
| 内核是一个 Session 一个的 GenServer（[kernel.md](kernel.md)） | `Agent` 管整个 Session，`Branch` 管一条线 |
| `Agent` 自己读写存储，存储慢时它也停下 | `TapeWriter` 读写，`Agent` 有时限 |
| `CoreSupervisor`，本地调用排在 `Agent` 前面，`rest_for_one`（[kernel.md](kernel.md#进程结构)） | 一层，`Agent` 最先启动，`one_for_one` |
| `Agent` 5 秒内崩溃几次，先重启里面一层，再放弃 Session | `Agent` 崩溃超过 3 次就放弃 Session，和 `TapeWriter`、主线合在一起算 |
| 关闭时先停插件的进程，再停 `Agent`，最后停工具 | 先停工具，再停插件的进程，`Agent` 最后停 |
| `init` 由启动 Session 的进程来问（[plugins.md](plugins.md#在-task-里跑)，[TDR-0017](../tdr/plugins/TDR-0017-plugins-run-in-tasks.md)） | 由 `PluginManager` 来问，启动的人等结果 |
| 插件的进程紧跟在 `Agent` 后面启动，慢了会拖住 `start_session` | 在 `start_session` 返回之后启动，都启动过才就绪 |
| 跳过的插件一直不调用，直到 `Agent` 重启（[plugins.md](plugins.md#插件出错时)） | 直到那条线的 `Branch` 重启 |
| 只有 `Agent` 能写 Tape，`Agent` 持有 Session（[概念](README.md#概念)） | 只有 `Agent` 排写入的顺序，`TapeWriter` 来写，每条线的 `Branch` 持有自己的 Session |
| `send_input` 写进 Tape 才返回 `:ok`（[application.md](application.md)） | 先返回 `{:ok, ref}`，写进 Tape 再告诉发送的人 |

## 实现的顺序

每一步一个 PR，都能单独合并。前一步合并了，再开始下一步：（提案）

1. **换成新的树和名字，`Agent` 还管着主线。** 去掉 `Shifu.Setups` 和 `CoreSupervisor`，加 `PluginManager`、`Plugins`、`EntryPipelines` 和 `ToolRunners`，先就绪再处理，关闭按反序。
2. **`TapeWriter`。** 读写存储搬出 `Agent`，加时限。
3. **`Branch`。** 一条线的状态和决定搬出 `Agent`，加主线的 `BranchSupervisor`。从外面看，行为不变。
4. **`send_input` 先返回。** 连同 README 和例子。

rewind 和 fork 接在第 3 步后面，见[那里的顺序](branches.md#实现的顺序)。[密钥](secrets.md)接在第 1 步后面就行。

开着的两个 PR：（提案）

- **#54** 只改三处小错，和这棵树无关，先合并。
- **#49** 是按旧的树写的，不合并。里面还能用的搬进第 1 步：插件进程的状态、启动和通知，和它们的测试。
