# 应用

应用能从外部写入自定义 Entry、改 `assigns`，也能停止、转后台和查询。（已定）`Shifu.call` 的写法已定，还没有实现。

```elixir
Shifu.start_session(options)               # 启动，或接着 Tape 上的继续。只列插件，不登记工具
Shifu.close_session(id)                    # 结束进程，不是停止，Run 下次接着跑
Shifu.send_input(agent, input_id, content) # 发送输入
Shifu.append(agent, entry_id, entry)       # 写入自定义 Entry，或 assigns 的新值
Shifu.assign(agent, key, value)            # 改 assigns 里的一个值，不带 ID
Shifu.call(agent, entry_id, tool, args)    # 启动一个工具，照样问插件
Shifu.stop(agent, stop_id, :run | call_id) # 停当前 Run，或只停一个调用
Shifu.background(agent, call_id, meta)     # 把一个前台调用转到后台
Shifu.ask_again(agent)                     # 让 Agent 再问一次插件
Shifu.status(agent)                        # 在等什么，为什么，哪个插件坏了，有哪些没结束的调用
Shifu.subscribe(agent, from_position)      # 接收新 Entry 和临时通知
```

- **回答。** 写入 Tape 之后才回复 `:ok`。`{:rejected, reason}` 表示重发也没用。`{:error, reason}` 表示不确定写没写，用同一个 ID 重发，不会写两次。（已定）
- **ID 要明写。** 发输入和停止时都要，不写的话，超时重发会写两遍。（已定）转到后台不用带，重复调用没有副作用。
- **自己启动工具。** 应用能这样做，照样写进 Tape。放行就回 `:ok`，结果从订阅里来。被插件要求等，就不写，回 `{:error, {:held, reason}}`，应用用同一个 ID 再发。已经收下的 ID 再发一次，不会再跑一遍。（已定）
- **订阅。** Entry 带位置，断开后从上次的位置接着读，不会漏。插件坏了、没检查过的结果和流式输出是临时通知，会漏。坏了的插件可以用 `status` 再查。Agent 重启后要重新订阅。（已定）
- **`agent` 是注册名，不是 pid。** Agent 重启后仍然有效。（已定）

## 用它们做什么

下面的功能都不在 Shifu 里，用来检验基础能力够不够：

- **暂停。** 应用写一条 `custom`，插件对新的调用返回 `{:hold, :paused}`。已有意图的照常跑完。见 [`Pause`](../../examples/plugins/pause.ex) 和 [`pause_and_resume.exs`](../../examples/pause_and_resume.exs)。
- **审批。** 插件返回 `{:hold, :needs_approval}`，应用从 `status` 看到它在等，批准后写一条 `custom`，注明来源和当时的参数。检查时参数已经改完，所以用户批准的就是最后写入的。参数变了，就要重新批准。见 [`Approval`](../../examples/plugins/approval.ex) 和 [`approval.exs`](../../examples/approval.exs)。
- **权限。** `check_entry` 直接返回 `{:deny, reason}`。
- **插队和排队。** 直接 `send_input` 就加入当前 Run。要排队就先存成 `custom`，没有 Run 时由插件提议成输入。
- **结果不明时先问人。** 在默认 Loop 前面放一个插件，见[失败之后](default-loop.md#失败之后)。
