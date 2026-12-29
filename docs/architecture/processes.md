# 进程

每个 Session 有自己的一棵监督树。协调的进程和干活的进程分开，主线和分支用同一套结构。**已经实现，** `Branches` 和分支见 [branches.md](branches.md#进程)。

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
            │   ├─ PluginChildren       temporary，每个带进程的插件一个
            │   │   └─ 插件自带的进程
            │   └─ PluginStarter        temporary，正在启动一个插件的进程时才有
            ├─ ToolRunners
            │   └─ ToolRunner           temporary，一个调用一个
            └─ Branches                 装分支
                └─ BranchSupervisor     temporary，每条分支一个，里面和主线一样
```

没有写重启方式的都是 `permanent`。（已定）

- **按 Session 组织。** 外面只放所有 Session 共用的：`Registry`，和装 Session 的 `Shifu.Sessions`。插件的 `init` 在 Session 里问。（已定，[TDR-0038](../tdr/architecture/TDR-0038-coordinate-or-work.md)）
- **主线也是一条分支。** 每条线自带一整套，分支里的 `Branches` 装它再开的分支。（已定，[TDR-0039](../tdr/architecture/TDR-0039-a-supervisor-per-line.md)）
- **名字。** 只装一堆同类进程的，用复数，和 `Shifu.Sessions` 一样。管一套不同的进程，才叫 Supervisor。干活的进程按“对象加动作”取名。（已定）

## 谁做什么

按处理的对象和处理的方式来分，不按插件分。（已定）

- **协调的进程** 保存状态、排先后、决定交给谁。它不跑可能慢或会崩溃的代码，所以一直能响应停止和 `status`。
- **干活的进程** 只处理一种对象，把结果交回去。坏了就丢掉或重启。

| 进程 | 怎样处理 | 负责 |
| --- | --- | --- |
| `Agent` | 协调整个 Session | 对外的接口，分派给各条线，排写入的顺序，通知订阅的人 |
| `Branch` | 协调一条线 | 这条线的 Session 和插件的状态，什么时候问插件，启动和停止工具，执行停止，插件是否就绪 |
| `TapeWriter` | 一直活着 | 追加一组 Entries，读 Tape，存取 Snapshot |
| `EntryPipeline` | 问完一轮就结束 | 让 Entry 依次经过每个插件，提出下一条，恢复时补看旧的。只算出要写什么，自己不写 |
| `ToolRunner` | 一个调用一个 | 跑工具，留着结果，等写进 Tape 才退出 |
| `PluginManager` | 协调插件，每条线一个 | 问 `init`，留着结果，让每个插件启动和停止自己的进程，告诉 `Branch` 它们怎样了 |
| `PluginStarter` | 启动完一个插件的进程就结束 | 算 `child_spec`，先停变了的，再启动新的 |

- **写入的顺序只由 `Agent` 排。** 两个进程同时编位置，就会写乱。（已定）
- **Entry、通知和流式输出都从 `Agent` 发给订阅的人。** 分开发的话，可能先看到结局，后看到输出。（已定）
- **过一条 Entry 和提出下一条，在同一个 `EntryPipeline` 里。** 插件提出来的，马上要在同一轮里再过一遍别的插件。（已定）
- **`init` 归 `PluginManager`。** 每个插件开一个临时的 Task 来问，卡住或崩溃也不影响它自己。（已定）`Branch` 重启时直接向它要结果，不用再问。反过来，它重启时用 `Branch` 手里的结果。（已定）两边只发消息，不互相等，因为启动插件的进程可能很慢。（已定）

## 一条输入怎样走

1. `Agent` 收到输入，交给它要去的那条线的 `Branch`。
2. `Branch` 开一个 `EntryPipeline`，问插件能不能收、要怎么改。
3. `Branch` 把算好的一组交给 `Agent`。`Agent` 排好顺序，编上位置，交给 `TapeWriter`。
4. 写成了，`Agent` 回复发送的人，通知订阅的人和 `Branch`。`Branch` 这时才换上新的状态。
5. `Branch` 再开一个 `EntryPipeline`，问下一步。有新的调用，也是先写进 Tape，再启动 `ToolRunner`。
6. 结果回来，从第 2 步再来，直到没有下一步。

规则：

- **一次只写一组。** 前一组有了结果，才交下一组。（已定）
- **别的线写的不算。** `Branch` 交一组时带上它那条线最后的位置，`Agent` 只核对这个，位置由它在 Tape 末尾编。写成了，再告诉别的线。（已定）
- **算好之后那条线又写了别的，就重算。** 比如中间来了停止。`Agent` 拒绝过期的那组，`Branch` 从头处理那条消息。（已定）
- **停止不排队。** `Agent` 直接交给 `Branch`，正在问的那一轮马上结束，不问插件。它排在其他还没写的组前面，正在写的那一组先写完。（已定）
- **`Agent` 自己只留四样：** 最后的位置、收过的 ID、还没有结局的调用、订阅的人。前三样由 `TapeWriter` 从 Tape 算出来，写入出错后忘掉，下次要用时重读。调用有了结果但还没写下时，`Branch` 告诉它，之后的流式输出就丢掉。（已定）
- **`Branch` 恢复时，先向 `Agent` 登记。** `Agent` 丢掉上一个 `Branch` 还没写的组，等正在写的写完，再告诉它最后的位置。它读到这个位置为止，直接向 `TapeWriter` 要。不然刚好晚一步写成的那组，它会看不到。上一个留下的 `EntryPipeline` 也先结束。（已定）

## 就绪以后才开始服务

都准备好，这条线才开始处理：（已定）

1. `Agent` 先启动，等着。
2. `PluginManager` 让 `TapeWriter` 读出 Tape 上的[插件列表](plugin-list.md)，和应用给的比过后，问完所有插件的 `init`。这时 `start_session` 返回。读不了 Tape 或有一个插件失败，就返回那个错误，Session 结束。
3. `Branch` 恢复这条线的状态。
4. 每个插件的进程都启动过一遍。起不来的记成 `:stopped`，通知应用，不挡住别的。（已定）
5. `Branch` 从 `:starting` 变成 `:ready`，开始处理。

- **之前发来的输入先排队，** 就绪了再按顺序处理。`status` 和停止一直能用。（已定）状态还没恢复时，停止先记在内存里，恢复后最先写，和存储坏了时一样。（已定）
- **只在启动时排队。** 列表读到以后恢复状态时读不了 Tape，或就绪以后存储坏了，照旧回错误，见[写入失败](kernel.md#写入失败)。（已定）
- **等 `init` 的是启动 Session 的进程，不是监督树。** 整棵树马上启动完，之后才开始问，所以一个慢的插件不会挡住别的 Session。放在应用自己的 Supervisor 下时，排在后面的进程仍然等它问完。（已定）
- **`Branch` 记着每个插件的进程怎样了，** `status` 的 `plugins` 里看得到。不带进程的单独标出来。（已定）

  | 状态 | 意思 | 之后 |
  | --- | --- | --- |
  | `:no_processes` | 它不带进程 | 不变 |
  | `:starting` | 正在启动 | 都起来了是 `:running`，有一个起不来是 `:stopped` |
  | `:running` | 都在跑 | 反复崩溃，被放弃了是 `:stopped` |
  | `:stopped` | 停了，或 `child_spec` 写坏了 | `Plugins` 重启、改它的选项，或 Session 重开时，回到 `:starting` |

- **一个插件的进程，有一个起不来就全停。** 其余的也不留。（已定）
- **每个插件自己启动它的进程。** `PluginManager` 为每个插件开一个临时的进程，`child_spec` 在那里面算，子进程也在那里面启动，所以写坏的或卡住的只影响这一个插件，`PluginManager` 一直能响应。仍然按列表的顺序，一个好了才轮到下一个，最多等 `init_timeout`，默认 30 秒，超时就停这个插件（提案）。（已定，[TDR-0043](../tdr/plugins/TDR-0043-each-plugin-starts-its-own-processes.md)）
- **`Plugins` 重启时，这条线回到 `:starting`。** 正在跑的工具不停，新的先不开始。（已定）
- **自己的进程里不能等就绪。** 插件的进程在启动时等 Session 的回答，两边就会互相等。这样的事放到它的 `handle_continue` 里。（已定）

## 关闭

按启动的反序，先停的总是没人再用的，不需要另外一个进程来安排：（已定）

分支 → 正在跑的工具 → 插件的进程 → `EntryPipeline` 和 `Branch` → `TapeWriter` → `Agent`

- **`Branch` 先分清是关闭还是坏了。** 工具、分支或插件的进程没了，光看退出原因分不出来。所以先不写，发消息问一下装它的那个 supervisor：它照常回答，就是坏了，按下面的表处理；它正在关闭，就不会回答，那就什么都不记，也不再开始新的工作。（已定）
- **被关掉的工具不记成 `error`。** 重开后和节点重启一样记 `unknown`，内容是 `:lost`。正好在那一刻写下、还没启动的调用也是。被关掉的分支，重开后接着跑。（已定）
- **插件的进程开始停了，就不再写任何 Entry。** 正在问的那一轮，交出去之前再看一次它们是不是都还在，不在就丢掉。不然去密钥的插件已经没有了自己的进程，密钥会写进 Tape。所以插件在退出时写的，不保证写得进去，发送的人会收到错误。（已定）
- **关闭由调用 `close_session` 的进程自己做，** 慢的不拖住别的 Session。放在应用自己的 Supervisor 下的，仍然回 `{:error, :not_found}`。同一个 ID 马上再启动，会等旧的完全停下，再开新的。（已定）

## 谁坏了会怎样

里面都是 `one_for_one`，谁崩溃就只重启谁。（已定）

| 什么坏了 | 影响到 | 怎样恢复 |
| --- | --- | --- |
| `ToolRunner` | 那个调用 | 记 `error`，不自动再跑 |
| `EntryPipeline` 崩溃或超时 | 那一轮 | 什么都不写。之后怎样处理，见[插件出错时](plugins.md#插件出错时) |
| `Branch` | 那条线停一下。工具、插件的进程和它开的分支照跑 | 从 Tape 恢复，按调用 ID 接回工具 |
| `Agent` | 所有线停一下，工具照跑 | 从 Tape 得出位置和 ID。各条线当作写入失败，各自重建。订阅的人要重新订阅 |
| `TapeWriter` 崩溃或卡住 | 写入 | 见下面 |
| `PluginManager` | 插件的启动和停止 | 停掉留下的 `PluginChildren`，这条线回到 `:starting`。`init` 的结果从 `Branch` 拿，不再问。`Branch` 也不在了才重新问，最多 5 次，见[重试的上限](#重试的上限)（已定） |
| 插件的一个进程 | 那个进程 | 按它自己写的方式重启 |
| 插件的进程反复崩溃 | 那个插件 | 放弃它的 `PluginChildren`，记 `:stopped`，通知应用。Session 照常 |
| `Branch` 反复崩溃 | 那条线，连同它的工具 | 主线整套重启，还不行就[放弃 Session](#放弃-session)。分支直接放弃，开它的调用记 `error`（已定） |
| `Registry` | 这个节点上所有 Session | 由应用重新启动 |

**内核发错了消息，收到的进程就崩溃，** 由 supervisor 重启，日志里看得到，不悄悄丢掉。晚到的回答和工具、插件留下的消息不算发错，照样丢掉。（提案）

**上一批还没退完，新的等着。** `Plugins` 或 `BranchSupervisor` 被强行结束时，下面的进程还在按各自的时限退出，名字也还占着。同一个插件的两批进程不能同时在跑，所以：

- 新的 `PluginManager` 启动插件的进程前，等旧的 `PluginChildren` 退完。它不阻塞，Session 停在 `:starting`。（已定）
- `BranchSupervisor` 重启前，等旧的 `Branches`、`ToolRunners`、`Plugins`、`EntryPipelines` 和 `Branch` 退完，不然名字冲突会用完重启次数，Session 就没了。每个最多等 5 秒，超时就强行结束。（已定）

**重启次数合在一起算。** `Agent`、`TapeWriter` 和主线的 `BranchSupervisor` 在同一层，5 秒内一共超过 3 次，就[放弃这个 Session](#放弃-session)。

**存储卡住时，** `Agent` 到时限就结束 `TapeWriter`，和写入出错一样处理：各条线从 Tape 重建，不收新的输入，停止仍然有效，见[写入失败](kernel.md#写入失败)。（已定）

- **时限从开始处理那一次算起，** 排队的时间不算，不然读一条很长的 Tape 会让后面的写入超时。读按段来，每段各算。（已定）
- **默认 5 秒，可以在启动时改，不能太短。** 选项是 `:storage_timeout`，单位毫秒，`:infinity` 是不限。每次结束 `TapeWriter` 都算重启一次，5 秒内超过 3 次，Session 就没了。（已定）
- **两次结束挨得近就停 3 秒。** 和上一次相隔不到 5 秒的话，3 秒之内不再读写。supervisor 按整秒计数，两头都算，停 3 秒才保证第 4 次和第 1 次隔得够远。（已定）
- **按段读是可以不写的回调** `read_part/3`，见 [Tape](tape.md#存储)。没有它的存储，整次读算一段。读 Snapshot 和读后面的 Entries 也各算各的。（已定）
- **存 Snapshot 不让 Session 等，** 时限一样。超时了也按存储出错处理。（已定）
- **被结束的那次写入，可能晚一点才写成。** 不会乱，因为下一次追加的位置对不上，会再重建一次。

### 重试的上限

进程不在自己里面一直重试。每一种重试都有上限，到了就往上交：监视它的进程或它上面的 supervisor 收到消息，决定重启、放弃，还是不要它了接着跑。（已定，[TDR-0041](../tdr/architecture/TDR-0041-every-retry-has-a-limit.md)）

| 什么坏了 | 谁来再试 | 试到什么时候 | 然后 |
| --- | --- | --- | --- |
| 读写不了 Tape | `Agent` 看着，各条线从 Tape 重建 | 连续坏满 1 分钟 | 放弃整个 Session |
| 插件的回调 | `Branch`，隔 0.2、0.4、0.8、1.6、3.2 秒 | 第一次之后再试 5 次，约 6 秒 | 跳过它接着跑，或让这个 Run 失败，由[插件上的标记](plugins.md#坏了以后照跑还是让-run-失败)决定 |
| `init`，在 Session 启动以后 | `PluginManager`，隔 0.2、0.4、0.8、1.6 秒 | 一共 5 次，约 3 秒 | 照标记：不带它接着跑，或放弃这条线。主线就是放弃 Session，分支是开它的调用记 `error` |
| 插件自带的进程 | 它的 `PluginChildren` | 5 秒内超过 3 次 | 记 `:stopped`，通知应用 |
| 分支开不起来 | 不再试。启动时被强行结束的，马上再启动 | 再试 5 次 | 开它的调用记 `error` 和原因 |
| `Agent`、`TapeWriter`、主线 | `SessionSupervisor` | 5 秒内一共超过 3 次 | 放弃 Session |

- **只交给 supervisor 不行。** 它的次数是按崩溃算的，立刻重启，几毫秒就用完。试过：`init` 一直坏或存储断开时，14 毫秒内整个 Session 就没了。所以由监视的进程隔一会儿再试，到了上限才放弃。
- **存储怎样算连续坏。** 从第一次出错算起，写成一组就清零。15 秒没有再出错，也重新算，一次读写最多能用的时间（`:storage_timeout`）不算在这 15 秒里。只在又出错时才看满没满，所以没有事要读写的 Session 不会因为以前断过而被放弃。（提案）
- **`init` 每坏一次都通知。** 应用收到 `{:plugin_crashed, crash}`，`callback` 是 `:init`，日志里也有。5 次都坏再收到 `{:plugin_failed, plugin}`。（已定）别的插件少不了它带的工具时，不能不带它，也放弃。
- **等旁边的进程回来不算重试。** `ToolRunners`、`EntryPipelines` 或 `Agent` 不在时，`Branch` 隔 10 毫秒看一次。它们由上面的 supervisor 重启，那里有上限，到了整条线或整个 Session 就停了。
- **1 分钟不能改。** 应用要早一点放弃，就自己 `close_session`。（已定）

### 放弃 Session

放弃就是整个 Session 停下：`Agent`、所有线、插件的进程和正在跑的工具都没了，别的 Session 不受影响。Tape 还在。

- **由应用再启动。** Shifu 不自己把它启动回来。用同一个 ID 再 `start_session`，就从 Tape 接着跑，当时在跑的工具记 `unknown`，内容是 `:lost`。存储还没好时，`start_session` 马上返回错误，应用过一会儿再试。（已定，[TDR-0042](../tdr/architecture/TDR-0042-give-up-the-session-and-tell.md)）
- **放弃之前先通知。** 内核自己放弃时，订阅的人收到 `{:session_failed, reason}`，比如 `{:session_failed, {:storage, :down}}`。因为插件的 `init` 放弃时，是 `{:session_failed, {:plugin_crashed, plugin}}`（提案）。（已定）
- **也能从外面监视。** 进程反复崩溃、由 supervisor 放弃时，已经没有进程能发通知。`Shifu.monitor_session/1` 监视整个 Session，不管它怎么停的都收到 `:DOWN`，和 `Process.monitor` 一样。没有这个 Session 时回 `{:error, :not_found}`。（已定）

  ```elixir
  {:ok, ref} = Shifu.monitor_session("s_1")

  receive do
    {:DOWN, ^ref, :process, _pid, _reason} -> ...  # 过一会儿再 start_session
  end
  ```

- **放在应用自己的 supervisor 下时要小心。** 存储还没好的话，每次重启都马上失败，那个 supervisor 当场用完次数，旁边的进程也一起停。这样的应用，要在自己的进程里监视它，隔一会儿再启动。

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
- **每次都恰好有一个结果。** `Agent` 不在，或在写入前崩溃，也会收到 `{:error, reason}`。（已定）发送的人只监视 `Agent`，所以 `Branch` 崩溃或被放弃时，由 `Agent` 替它回答。（已定）
- **用 OTP 现成的 `:gen_server.send_request`。** `check_reply/2` 和 `await_reply/2` 只是包一层。（已定）
- **只改 `send_input`。** `append`、`assign`、`call` 和 `background` 照旧等到写进 Tape 才返回，就绪之前会一直等，默认 5 秒超时。`stop` 不等就绪。（已定）

## 代价

- **一组 Entry 要多过两个进程。** 从 `Branch` 到 `Agent`，再到 `TapeWriter`，每次复制一份。长的文字不复制，只传引用。和写存储、请求模型比很小。
- **每条线多几个空闲的进程。**

## 实现的顺序

每一步一个 PR，都能单独合并。前一步合并了，再开始下一步：（已定）

1. **换成新的树和名字，`Agent` 还管着主线。**（已实现）去掉共用的 `init` 监督者和里面那一层，加 `PluginManager`、`Plugins`、`EntryPipelines` 和 `ToolRunners`，先就绪再处理，关闭按反序。
2. **`TapeWriter`。**（已实现）读写存储搬出 `Agent`，加时限。
3. **`Branch`。**（已实现）一条线的状态和决定搬出 `Agent`，加主线的 `BranchSupervisor`。从外面看，行为不变。
4. **`send_input` 先返回。**（已实现）连同 README 和例子。

rewind 和 fork 接在第 3 步后面，见[那里的顺序](branches.md#实现的顺序)。[密钥](secrets.md)接在第 1 步后面就行。

出错后的上限接在最后，每一步一个 PR，写着已实现的才有：

1. **几处小的。**（已实现） 分支开不起来就记 `error`，存储适配器崩溃时写调用栈，工具崩溃时链接的进程一起结束，密钥来源的错误写出类型。
2. **每个插件自己启动它的进程。**（已实现）
3. **重试的上限。**（已实现） 存储 1 分钟，回调和 `init` 5 次，插件上的标记，放弃前的通知和 `Shifu.monitor_session/1`。
