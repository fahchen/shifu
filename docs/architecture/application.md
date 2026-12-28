# 应用

应用能从外部写入自定义 Entry、改 `assigns`，也能启动工具、停止、转后台和查询。（已定）

```elixir
Shifu.start_session(options)               # 启动，或接着 Tape 上的继续。只列插件，不登记工具；不写插件就用 Tape 上的。问完 init 就返回
Shifu.close_session(id)                    # 结束进程，不是停止，Run 下次接着跑。调用的进程自己关，等关完
Shifu.send_input(agent, input_id, content) # 发送输入，马上返回 {:ok, ref}
Shifu.check_reply(message, ref)            # 一条消息是不是这条输入的结果
Shifu.await_reply(ref, timeout)            # 在脚本和测试里等结果
Shifu.append(agent, entry_id, entry)       # 写入自定义 Entry，或 assigns 的新值
Shifu.assign(agent, key, value)            # 改 assigns 里的一个值，不带 ID
Shifu.call(agent, tool, args, id: id)      # 启动一个工具，照样问插件
Shifu.stop(agent, stop_id, :run | call_id) # 停当前 Run，或只停一个调用
Shifu.background(agent, call_id, meta)     # 把一个前台调用转到后台
Shifu.ask_again(agent)                     # 让 Agent 再问一次插件
Shifu.rewind(agent, id, position)          # 回到 Tape 上更早的位置，写完才返回
Shifu.fork(agent, text, id: id)            # 开一条分支
Shifu.add_plugin(agent, plugin)            # 运行时改插件列表，还有 update_plugin 和 remove_plugin
Shifu.status(agent)                        # 在等什么，为什么，哪个插件坏了，有哪些没结束的调用，插件的进程怎样了
Shifu.subscribe(agent, from_position)      # 接收新 Entry 和临时通知
Shifu.monitor_session(session_id)          # 整个 Session 停下时收到 :DOWN
```

- **回答。** 写入 Tape 之后才回复 `:ok`。`{:rejected, reason}` 表示重发也没用。`{:error, reason}` 表示不确定写没写，用同一个 ID 重发，不会写两次。（已定）
- **`send_input` 先返回。** `{:ok, ref}` 只表示发出去了，上面的回答之后才来，每个 `ref` 恰好一个，见[发输入](processes.md#发输入)。收到 `:ok` 之前要留着这条输入。`await_reply` 等超时回 `{:error, :timeout}`，结果还会来，可以接着等。存储超过时限是 `{:error, :storage_timeout}`。（已定）
- **ID 要明写。** 发输入、停止、启动工具和 rewind 时都要，不写的话，超时重发会写两遍。（已定）转到后台不用带，重复调用没有副作用。
- **自己启动工具。** 和别的调用走同一套：问插件、写进 Tape、能停止，默认 Loop 会让模型看到结果，不想叫模型就在 `meta` 里写 `wake: false`。没有 Run 时开始一个。（已定，[TDR-0029](../tdr/calls/TDR-0029-calls-of-the-application.md)）写 `background: true` 就在后台跑，Run 不等它，见[前台和后台](calls.md#前台和后台)。（已定）

| 发生什么 | 写不写 Tape | 应用收到 |
| --- | --- | --- |
| 放行 | 写 | `:ok`，结果从订阅里来 |
| 被插件要求等 | 不写 | `{:error, {:held, reason}}`，等原因没了，用同一个 ID 再发 |
| 这个 ID 已经在 Tape 上 | 不再写，也不再跑 | `:ok` |
| 当前 Run 正在停止 | 不写 | `{:error, :stopping}`，再发 |
| 插件拒绝，没有这个工具，或参数不对 | 不写 | `{:rejected, reason}` |

- **批准应用启动的工具。** 插件看到的来源是 `{:app, id}`，参数的键已经转成字符串，批准时要照这个写。内核不留着被要求等的调用，`status` 的 `held` 里也没有，所以批准后应用要自己再发一次。（已定）
- **rewind。** 有 Run 或调用没结束时是 `{:error, :busy}`，先停止。外面已经发生的事不会撤销。见 [rewind](branches.md#rewind)。
- **订阅。** rewind 写的那一组照样发给订阅的人，丢开的不会收回。Entry 带位置，断开后从上次的位置接着读，不会漏。插件坏了、没检查过的结果和流式输出是临时通知，会漏。坏了的插件可以用 `status` 再查。Agent 重启后要重新订阅。（已定）
- **就绪以前。** `status` 只有 `%{state: :starting, plugins: ...}`。发来的输入、Entry 和调用先排队，停止马上处理，见[进程](processes.md#就绪以后才开始服务)。读不了 Tape 时 `state` 是 `:rebuilding`。`plugins` 里每个插件是 `:no_processes`、`:starting`、`:running` 或 `:stopped`。订阅的人收到 `{:plugin_processes_started, plugin}`、`{:plugin_processes_failed, plugin, reason}` 和 `{:plugin_processes_stopped, plugin}`。（已定）
- **Session 被放弃时。** 存储坏满 1 分钟，或进程反复崩溃，整个 Session 会停下，由应用再启动。用 `Shifu.monitor_session/1` 知道它停了，见[放弃 Session](processes.md#放弃-session)。（已定）
- **`agent` 是注册名，不是 pid。** Agent 重启后仍然有效。（已定）

## 用它们做什么

下面的功能都不在 Shifu 里，用来检验基础能力够不够：

- **暂停。** 应用写一条 `custom`，插件对新的调用返回 `{:hold, :paused}`。已有意图的照常跑完。见 [`Pause`](../../examples/plugins/pause.ex) 和 [`pause_and_resume.exs`](../../examples/pause_and_resume.exs)。
- **审批。** 插件返回 `{:hold, :needs_approval}`，应用从 `status` 看到它在等，批准后写一条 `custom`，注明来源和当时的参数。检查时参数已经改完，所以用户批准的就是最后写入的。参数变了，就要重新批准。见 [`Approval`](../../examples/plugins/approval.ex) 和 [`approval.exs`](../../examples/approval.exs)。
- **权限。** `check_entry` 直接返回 `{:deny, reason}`。
- **插队和排队。** 直接 `send_input` 就加入当前 Run。要排队就先存成 `custom`，没有 Run 时由插件提议成输入。
- **结果不明时先问人。** 在默认 Loop 前面放一个插件，见[失败之后](default-loop.md#失败之后)。
