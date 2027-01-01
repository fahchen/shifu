# 工具

插件用 `init/2` 带来工具，一个工具就是一个 `%Shifu.Tool{}`。没有单独的执行器，应用也不另外登记工具。（已定，[TDR-0016](../tdr/tools/TDR-0016-plugins-bring-plain-functions.md)）

```elixir
%Shifu.Tool{
  name: "search",                    # 必填。Tape 上只记这个名字
  description: "Searches the docs.", # 写给模型看的说明
  input_schema: %{type: "object"},   # 参数的 JSON Schema。模型看得到的工具必填
  output_schema: %{type: "array"},   # 结果的 JSON Schema，可以不写
  run: fn args, context -> ... end,  # 必填。和 fork 有关的工具写 :fork、:continue 或 :close
  timeout: :infinity,                # 每一次尝试最多跑多久，单位毫秒
  max_retries: 0,                    # 失败后再试几次。重复跑也安全的才写
  retry_delay: 200,                  # 第一次重试前等多久，之后每次翻一倍
  max_retry_delay: 60_000,           # 重试前最多等多久
  resend: false,                     # 写 true，崩溃恢复后总是重新跑，不算次数。请求模型用
  background: false,                 # 写 true，一启动就在后台。单个调用可以另外指定
  internal: false                    # 写 true，模型看不到，也不能要求它
}

# run.(args, context) 返回
{:ok, value}          # 只返回 :ok 也行，值是 nil
{:error, reason}      # 没做成
{:unknown, reason}    # 真的不知道做没做，比如请求发出去没有回应
{:ok, value, assigns: %{title: "Fix login"}} # 顺便改 assigns，另外两种也能带
{:rewind, to, text}   # 退回去，留下 text，见 rewind

# context 是只读的
context.session_id    # 和 call_id 合起来才全局唯一
context.call_id       # call_requested 的位置，比如 {"main", 6}
context.thread        # 这条线的 Thread，用来找插件自带的进程
context.session       # 写下意图那一刻的 Session，不含 private
context.emit          # 先给人看一段输出，不写 Tape
```

`run` 是普通函数，在一个 `Task` 里跑，由带来它的插件的 `Plugin` 管时限、重试和停止。写工具的人不管理进程。（已定）`max_retries` 已定，`retry_delay`、`max_retry_delay` 和 `resend` 是（提案）。

`run: :fork` 的工具不跑任何函数：调用它就开一个 fork，见 [`run: :fork`](forks.md#run-fork)。（已定）`run: :continue` 让一个 fork 接着做，`run: :close` 结束它，也不跑函数，见[这里](forks.md#run-continue-和-run-close)。（提案）

`{:rewind, to, text}` 让这条线退回去。`to` 是路径上的位置，或 `:last_input`。规则见[这里](forks.md#返回-rewind-退到哪里-留的话)。（已定）

- **重名。** 两个插件带了同名的工具，启动就失败，除非应用用 `:tools` 选项指明用谁的。（已定）
- **问 `init` 时读一次。** 之后工具不变，[改插件列表](plugin-list.md#运行时改)时才变。Tape 上只存名字，所以换实现不影响旧记录。（已定）
- **没有这个工具。** 记 `denied`，原因是 `:not_registered`，不启动，也不再问插件，因为插件不能改工具的名字。（已定）
- **时限。** `run` 默认不限，超过 `timeout` 就结束它，算一次失败，不再试就记 `error`，原因是 `:timeout`。转到后台不会重新计时。（已定）应用能[改时限](calls.md#改时限)。
- **重试。** 默认不重试，因为可能有副作用，比如邮件发了两封。重复跑也安全的，比如读文件、查天气，自己写 `max_retries`。（已定，[TDR-0031](../tdr/calls/TDR-0031-retry-by-kind.md)）
- **说明重试有没有用。** 原因写成 `{:no_retry, 原因}`，就不再试；写成 `{:retry_after, 毫秒, 原因}`，就至少等这么久，比 `max_retry_delay` 还长就不再试。（提案）
- **让模型选在不在后台。** 给工具加一个参数，比如 `background`，带来工具的插件照它改这个调用：（已定，[TDR-0010](../tdr/calls/TDR-0010-foreground-and-background.md)）

  ```elixir
  def prepare_entry(_session, %{data: %{tool: "bash", args: %{"background" => choice}}} = entry)
      when is_boolean(choice),
      do: put_in(entry.data.background, choice)
  ```

  模型先看到一条“在后台运行”的说明，结果以后再来，见[对话](../../../shifu_plugins/docs/architecture/default-loop.md#对话)。
- **崩溃的原因是一行文字。** 不带调用栈，因为它会写进 Tape，模型也看得到。工具链接的进程崩溃了也一样。反过来，工具崩溃时，它链接的进程一起结束，捕获退出信号的除外。（已定）调用栈在日志里，只写参数的个数，不写参数。插件没检查过的结果也不写进日志。（已定）异常自己的说明照样写，所以不要把密钥放进去。`throw` 的值和退出原因只写其中的 atom，别的写成 `...`。工具自己启动的进程崩溃时，Erlang 会另外写一份报告，里面可能有参数，内核管不到。
- **崩溃也会重试。** 写了 `max_retries`，崩溃、超时和[节点重启](calls.md#没有结局的)也算失败，也会再试，这时可能已经做了一部分。后台的例外，节点重启后不再试。只想在确定没做成时再试的，不写它，返回只有自己会写的原因，比如 `{:not_posted, reason}`，由插件看到它时再提议一次。
- **密钥。** 参数会写进 Tape，`private` 会存进 Snapshot，插件的配置会写进 Tape，也会出现在 OTP 的崩溃报告里，都不要直接放密钥。配置里放[引用](../../../shifu_plugins/docs/architecture/secrets.md)，在 `run` 里用 `Shifu.Plugins.Secrets.fetch/2` 取值。自己取密钥的函数也能放，要是[具名函数](plugin-list.md#选项要能存)，它的值不遮。
- **启动了操作系统进程，由工具自己清理。** 内核只结束 Shifu 里的进程。（已定）

## 在工具里再调用工具

工具跑到一半，还要跑另一个工具时，用 `Shifu.Tool.call(context, tool, args)`。它是一次真的调用：问插件、写进 Tape、能停止。它不排队，马上跑，和发起它的调用属于同一个 Run，`source` 是 `{:call, 发起它的调用 ID}`。返回 `{:ok, {结局, 内容}}`，比如 `{:ok, {:error, :timeout}}`；被拒绝是 `{:rejected, reason}`，没写成是 `{:error, reason}`。插件自带的进程用 `Shifu.Plugin.call_now(thread, tool, args)`，回答一样，没有 Run 时开一个 `:call` 的 Run。（提案）

发起它的调用结束、重试或要求 rewind 时，它还没结束，就停掉，记 `cancelled`。（已定）

## 参数和结果的检查

内核用 JSV 对照 JSON Schema 检查，每一次尝试的结果都查。（已定，[TDR-0017](../tdr/tools/TDR-0017-json-schema-checked-by-the-kernel.md)）

- **参数。** 写入前对照 `input_schema`，不对就记 `denied`，原因是 `{:invalid_args, errors}`，模型看得到错在哪里。schema 本身写错了，Session 启动失败。（已定）
- **哪些可以不写。** 模型看得到的工具没写 `input_schema`，启动失败。标了 `internal: true` 的可以不写，不写就不检查。`output_schema` 都可以不写。明写 `%{}` 也不检查。（已定）
- **参数是 JSON。** 插件提议时键可以写 atom，内核转成字符串，`check_entry` 看到的和写进 Tape 的都是字符串。有 schema 的参数如果含 struct、转换后重名的键或其他无法表示为 JSON 的数据，就记为 `invalid_args`。没有 schema 的工具不转，可以用任意数据。（已定）所以写着 `%{path: ...}` 的插件，读回来是 `"path"`。
- **结果。** `run` 返回的值对照 `output_schema`，不对就记 `error`，原因是 `{:invalid_output, errors, value}`。返回格式不认识时也保留原始返回值。这样付款成功但结果不合 schema，收据号不会丢。（已定）
- **按转成 JSON 之后的样子查。** 所以 atom 算字符串，写进 Tape 的仍是原来的值。插件改写结果之后，不再查一次。大的结果要多转一次。（已定）

## 流式输出

`context.emit.(piece)` 把还没跑完的输出先给人看，订阅者收到 `{:shifu, session_id, {:notice, {:output, call_id, piece}}}`。（已定，[TDR-0018](../tdr/tools/TDR-0018-streamed-output-is-not-kept.md)）

- **不保存。** 它不写进 Tape，崩溃、超时和停止时也不写，不经过插件，模型看不到，也可能漏掉。所以会读到密钥的工具不要直接发原文。（已定）
- **`emit` 等 `Thread` 收下再返回。** 所以工具发得再快，片段也不会堆在 `Thread` 那里，停止照样马上有效。写 Tape 的时候要跟着等。输出很多时，攒几行再发更省。
- **重试时从头来。** 订阅的人收到 `{:retrying, call_id, reason}`，之前的片段就不算了。（提案）
- **没跑完的输出想留下来。** 工具给自己定一个比 `timeout` 短的时限，到时返回 `{:error, 已有的输出}`，或由应用保存收到的片段。（已定）
- **有了结局就没有片段。** 调用不在跑了，后来的片段由内核扔掉。所以界面看到 `call_finished`，就能放心换成正式结果。写下停止之后、有结局之前，还可能收到片段。（已定）

## 幂等键

`Context.idempotency_key/1` 由 Session ID、线和编号合成，交给外部服务，用来识别重复的请求。（已定）写成 `s_1:main:6`。（提案）`max_retries` 的几次尝试是同一个调用，键不变，节点重启后再跑的也一样。模型或插件再要一次是新的调用，键也是新的。想让服务认出两次是同一件事，键要从参数里来。

## 外面的工作

调用活不过它的节点。要跑几个小时，或等人来做的事，由调用启动，马上返回编号，结果以后作为一条输入送进来。（已定）模型看到的是一条消息，不是那次调用的结果。[`Builds`](../../../../examples/plugins/builds.ex) 是完整的例子。

- **谁来盯着。** 插件在 `children` 里带一个普通的 GenServer。它用 `Shifu.subscribe` 从 Tape 上知道启动了哪些，跑完就用 `Shifu.push` 推进来，收到 `:ok` 之前留着结果。它不包装也不监视工具的进程。（已定）
- **怎么对上。** `ok` 的值里有编号。崩溃、丢失或停掉的没有编号，就用 `Context.idempotency_key/3` 去问那个服务。服务要认这样的键才行。（已定）
- **停止。** 停掉调用，不会停掉它在外面启动的东西。要停，就由这个 GenServer 去停。内容是 `:forked` 或 `:rewound` 的 `cancelled` 除外：那只是某条路径不要这个调用了。
