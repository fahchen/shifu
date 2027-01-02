# 应用

应用能推输入、启动工具、写自定义 Entry、改 `assigns`、停止、转前台和后台、fork、rewind 和查询。（已定）

```elixir
Shifu.start_session(options)                 # 启动，或接着 Tape 上的继续。只列插件，不登记工具；不写插件就用 Tape 上的。问完 init 就返回
Shifu.close_session(id)                      # 结束进程，不是停止。调用的进程自己关，等关完
Shifu.push(session, input, options)          # 推一条外部输入，排队，马上返回 {:ok, ref}
Shifu.check_reply(message, ref)              # 一条消息是不是这条输入的结果
Shifu.await_reply(ref, timeout)              # 在脚本和测试里等结果
Shifu.append(session, entry_id, entry)       # 写入自定义 Entry，或 assigns 的新值，不排队
Shifu.assign(session, key, value)            # 改 assigns 里的一个值，不带 ID
Shifu.stop(session, stop_id, :run | call_id) # 停当前 Run，或只停一个调用
Shifu.background(session, call_id, meta)     # 把一个前台调用转到后台
Shifu.foreground(session, call_id)           # 把一个后台调用转到前台，没有 Run 就开一个来等
Shifu.set_timeout(session, call_id, ms)      # 改一个正在跑的调用的时限
Shifu.ask_again(session)                     # 再问一次插件
Shifu.fork(session, text, id: id)            # 开一个 fork
Shifu.close_fork(session, line)              # 不要一个 fork 了，写完才返回
Shifu.rewind(session, id, position)          # 回到 Tape 上更早的位置，写完才返回
Shifu.add_plugin(session, plugin)            # 运行时改插件列表，还有 update_plugin 和 remove_plugin
Shifu.status(session)                        # 在等什么，为什么，排着几条，哪个插件坏了，有哪些没结束的调用，插件的进程怎样了
Shifu.call_state(session, call_id)           # 一个调用怎样了，Tape 上没有结局的也答得出
Shifu.subscribe(session, from)               # 接收新 Entry 和临时通知
Shifu.monitor_session(id)                    # 整个 Session 停下时收到 :DOWN
```

- **`session` 是 Session 的 ID。** `start_session` 返回 `{:ok, session}`，`Thread` 重启后仍然有效。要找某个 fork，写 `line:`。（提案）
- **回答。** 写入 Tape 之后才回复 `:ok`。`{:rejected, reason}` 表示重发也没用。`{:error, reason}` 表示不确定写没写，用同一个 ID 重发，不会写两次。（已定）
- **`push` 和 `fork` 先回“已排队”，** 上面的回答之后才来，见[先回“已排队”](runs.md#先回已排队写进去再通知)。（提案）别的等到写进 Tape 才返回，最多等 5 秒，没等到是 `{:error, {:no_reply, reason}}`。插件坏着时，[要试约 6 秒](plugins.md#插件坏了)才有回答，所以可能先等不到，用同一个 ID 再发。`close_fork` 一直等到写好，只有已经知道存储坏了时，马上回 `{:error, :storage_down}`。（提案）
- **ID 要明写。** 停止、写自定义 Entry、fork 和 rewind 时都要，不写的话，超时重发会写两遍。只有 `push` 可以不写，由 Shifu 生成；会重发的应用要自己带。（已定）转前台、转后台和改时限不用带，重复调用没有副作用。
- **自己启动工具。** 推 `{:call, 工具, 参数}`。和别的调用走同一套：问插件、写进 Tape、能停止。它也排队，结局只通知应用，模型下次请求时看到，见 [`Shifu.push`](runs.md#shifupush)。（已定，[TDR-0030](../tdr/calls/TDR-0030-one-way-in.md)）
- **rewind。** 有 Run 或调用没结束时是 `{:error, :busy}`，先停止。外面已经发生的事不会撤销。见 [rewind](forks.md#rewind)。
- **订阅。** rewind 写的那一组照样发给订阅的人，丢开的不会收回。插件坏了、没检查过的结果和流式输出是临时通知，会漏。坏了的插件可以用 `status` 再查。`Thread` 重启后要重新订阅。（已定）
- **从上次的位置接着读。** `from` 给出每条线读到哪里，比如 `%{"main" => 12, "21" => 3}`，没写的线从头读。同一条线上的按顺序来，不会漏；不同的线之间没有先后。（提案）
- **就绪以前。** `status` 只有 `%{state: :starting, plugins: ...}`。推来的先排队，停止马上处理，见[启动](processes.md#启动)。读写不了 Tape 时 `state` 是 `:storage_down`。订阅的人收到 `{:plugin_processes_started, plugin}`、`{:plugin_processes_failed, plugin, reason}` 和 `{:plugin_processes_stopped, plugin}`。（已定，`:storage_down` 是提案）
- **空闲时，** 订阅的人收到通知，见[空闲](runs.md#空闲)。（已定）
- **一个调用怎样了，** 用 `Shifu.call_state/2` 问，不要自己从 Tape 上找 `call_finished`，因为[崩溃时可能没有写](calls.md#没有结局的)。（提案）它读整份 Tape，读的进程坏了，就返回 `{:error, {:no_reply, reason}}`。
- **Session 被放弃时。** 存储坏满 1 分钟，或进程反复崩溃，整个 Session 会停下，由应用再启动。用 `Shifu.monitor_session/1` 知道它停了，见[放弃 Session](processes.md#放弃-session)。（已定）

## 用它们做什么

下面的功能都不在 Shifu 里，用来检验基础能力够不够：

- **暂停。** 应用用 `append` 写一条 `custom_recorded`，插件对新的调用返回 `{:hold, :paused}`。已有意图的照常跑完。见 [`Pause`](../../../../examples/plugins/pause.ex)。
- **审批。** 插件返回 `{:hold, :needs_approval}`，应用从 `status` 看到它在等，批准后用 `append` 写一条 `custom_recorded`，注明来源和当时的参数。检查时参数已经改完，所以用户批准的就是最后写入的。参数变了，就要重新批准。见 [`Approval`](../../../../examples/plugins/approval.ex)。
- **权限。** `check_entry` 直接返回 `{:deny, reason}`。
- **插队。** 先停止当前的 Run，再推新的输入。（已定）
- **让用户能反悔。** 先不推，自己留着，等当前的 Run 结束再推，因为[排着的不能撤回](runs.md#排队)。（已定）
- **结果不明时先问人。** 在默认 Loop 前面放一个插件，见[失败之后](../../../shifu_plugins/docs/architecture/default-loop.md#失败之后)。
