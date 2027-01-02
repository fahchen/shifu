# Tape

Tape 只记录发生过的事实，没有消费进度，也没有 Ack。（已定，[TDR-0003](../tdr/tape/TDR-0003-log-of-facts-without-cursor.md)）每个 Session 一份，里面有一条或几条线。一条线的 Session 从它的[路径](#几条线)算出来。

- **收到。** `input_received` 只表示收到了，不表示处理完了。写进 Tape 才算收到，之前在[排队](runs.md#排队)。（已定）
- **是否处理过。** 从状态推导，重启后也一样。（已定）怎样算处理过由 Loop 定义，内核不判断。
- **撤回。** 写入后不能悄悄撤回，要撤回得再写一条 Entry。

## Entry 有哪些

名字只有一种格式，“什么 + 发生了什么”：一个名词，加一个过去分词，比如 `run_started`。以后加新的也这样起。（已定）在代码里做一条 Entry 的函数和它同名，比如 `Shifu.Entry.custom_recorded/3`。（提案）

| Entry | 记录什么 | 谁写 |
| --- | --- | --- |
| `input_received` | 输入 ID、来源、内容 | 应用推来，或插件提议 |
| `run_started` | `kind`，之前是不是空闲，见 [Run](runs.md#开始和结束) | 只有内核 |
| `run_restarted` | 哪个 Run 在崩溃或重开以后接着跑，`reason`，哪些调用没有断（`kept`），哪些断了要再跑（`again`） | 只有内核 |
| `run_finished` | 哪个 Run，`status`，`reason` | 只有内核 |
| `call_requested` | 工具的名字、参数、来源，是不是一启动就在后台 | 插件提议，或应用推来 |
| `call_deferred` | 调用 ID。从这里起属于 background Run，原来的 Run 不再等它 | 插件提议，应用发来，或工具或调用写了 `background: true` 时由内核写 |
| `call_awaited` | 调用 ID。从这里起属于前台的 Run，由它等着 | 应用发来，插件能拒绝 |
| `call_finished` | 调用 ID、结局、内容，见[每个调用只有一个结局](calls.md#每个调用只有一个结局) | 内核 |
| `stop_requested` | 停当前 Run 还是只停一个调用。应用发来的带停止 ID | 应用发来，或插件提议。插件只能提议停一个调用 |
| `assigns_changed` | 谁写的、`assigns` 里的新值，见[改 `assigns`](state.md#改-assigns) | 工具随结果带来，插件提议或附加，或应用发来 |
| `custom_recorded` | 谁写的、名称、数据 | 插件提议或附加，或应用发来 |
| `plugins_changed` | 整份[插件列表](plugin-list.md) | 只有内核 |
| `fork_started` | 新的线从哪个位置分出来，总是这条线的第 1 条 | 只有内核 |
| `thread_rewound` | 这条线改从哪个位置接着写 | 只有内核 |
| `fork_reported` | 哪个 fork 空闲了，结局，最后的话，哪些调用在等它，断掉的后台调用。写在 fork 的线上；没有调用在等它时，开它的那条线上也写一条，注明原来那条的位置 | 只有内核 |
| `fork_closed` | 这个 fork 结束了，以后不能再接着做，原因，哪些调用还在等它。总是这条线的最后一条 | 只有内核 |
| `session_closed` | 正常关闭，那时还有没做完的，见[关闭](processes.md#关闭) | 只有内核 |

这些类型和名字都已定。

## 结构

只有一个词，Entry，写入前后是同一个结构。`number` 和 `written_at` 在写入前是 `nil`，只有内核能填。（已定，[TDR-0004](../tdr/tape/TDR-0004-one-word-entry.md)）

```elixir
%Shifu.Entry{
  line: "main",
  number: 6,
  written_at: ~U[2026-12-31 03:30:00Z],
  type: :call_requested,
  version: 2,
  data: %{
    tool: "edit_file",
    args: %{"path" => "lib/a.ex", "old" => "1", "new" => "2"},
    background: false,
    source: {{"main", 5}, 1},
    meta: %{}
  }
}

%Shifu.Entry{
  line: "main",
  number: 3,
  written_at: ~U[2026-12-31 03:29:58Z],
  type: :input_received,
  version: 2,
  data: %{input_id: "m_1", source: "user", content: "修好登录测试", meta: %{}}
}
```

- **`line` 和 `number`。** 在哪条线上，是那条线的第几条。两个合起来是它的位置，`{"main", 6}`，用 `Shifu.Entry.position/1` 取。（提案）
- **`written_at`。** 写进 Tape 的时间。同一组的 Entries 时间一样。
- **调用的 `source`。** 谁要求了这个调用。`{{"main", 5}, 1}` 是主线第 5 条，模型回答里的第 1 个工具。插件自己提议的，由内核填：没有别名就是模块名，比如 `Files`，有别名就是 `{Files, :docs}`。应用推来的是 `{:app, id}`，插件不能冒用。（已定，[TDR-0020](../tdr/plugins/TDR-0020-plugin-and-alias.md)）另一个调用在里面发起的是 `{:call, 位置}`。（提案）
- **输入的 `source`。** 从哪里来的，比如 `"user"`、`"sensor"`。插件提议的输入没写时，是插件的名字。（提案）
- **`background`。** `call_requested` 才有，这个调用是不是一启动就在后台。没写的由内核按工具的默认补上，所以 Tape 上总是 `true` 或 `false`。是 `true` 时后面紧跟一条 `call_deferred`，重放只看那一条。（已定，[TDR-0010](../tdr/calls/TDR-0010-foreground-and-background.md)）
- **`by` 和 `beside`。** `custom_recorded` 和 `assigns_changed` 才有。`by` 是谁写的，`beside` 是它附加在哪条后面，单独写的是 `nil`。都由内核填，所以插件不能冒充应用。（已定）
- **`fork_reported`。** `%{fork, outcome, value, calls, at}`。`calls` 是开它的那条线上在等这一条的调用，它们的结局照着它写。一个都没有，开它的那条线就写一份，`at` 是原来那条的位置，别的都一样；原来那条的 `at` 是 `nil`。fork 反复崩溃被放弃时，`at` 是它的 `fork_closed`。断掉的后台调用在 `meta.lost`。（提案）
- **`fork_closed`。** `%{calls, reason}`。`reason` 是 `:closed`，不要了；`:rewound`，开它的那条线退到了分出它之前，或采用了它；或 `{:failed, 原因}`，它反复崩溃。上面的 fork 关了，它也写一条，在上面的之前。`calls` 是那时还在等它的调用。没开成的 fork 没有这一条：开它的调用的 `call_finished` 在 `meta` 里带 `opened: false`，它就算关了。（提案）
- **`meta`。** 附加信息，每种 Entry 都有，比如输入来自哪个频道、谁按的停止。内核只保存，不解释。转到后台时带的附加信息会合并进来。（已定）
- **`version`。** `data` 的格式版本。`custom_recorded` 的归写它的人管，内核不看。其余的归内核管，现在都是 2。读到不认识的版本、类型或形状就报错，`{:error, {:unknown_version, position, version}}`，整份 Tape 都不用，也不往后写。写之前也查，所以写进去的都读得出来。不做转换。（已定，[TDR-0019](../tdr/tape/TDR-0019-refuse-unknown-versions.md)）
- **只放普通数据。** 内容可以是任何 Elixir 值，存进去和读出来一样，但不能有 pid、引用和函数。（已定）

还没写入的不会被当成事实：（已定）

- 应用、订阅者和工具只会收到写入后的 Entry。
- 插件自己填了 `line`、`number` 或 `written_at`，内核会丢掉。
- 回调里新的 Entry 的 `number` 是 `nil`。Elixir 里 `nil` 比任何数字都大，拿它比大小不会报错，只会悄悄把它当成最新的。

框架里的结构，比如 `Shifu.Entry`、`Shifu.Tool` 和 `Shifu.Session`，都用 typed_structor 定义。（已定，[TDR-0005](../tdr/architecture/TDR-0005-typed-structor.md)）

## 几条线

所有线写在同一份 Tape 上，每条线各写各的：（已定，[TDR-0028](../tdr/tape/TDR-0028-each-line-writes-its-own.md)）

```text
线     编号  内容
main   12    开一个 fork
main   13    结局：好的
12     1     fork_started，从 {"main", 12} 接着写
12     2     ……
main   14    你：换个方案
12     9     空闲了，结论：用 B 方案
main   15    收到结论
```

- **编号从 1 开始，每条线各编各的。** 每条线只有自己的 `Thread` 在写，不用互相等。（已定）
- **不同的线之间没有严格的先后。** 只能看 `written_at`，只影响显示。（已定）
- **用过的编号不再用。** rewind 之后接着往上数。（已定）
- **路径。** 从一条线的最后一条往回走：普通的 Entry 接在上一条后面，`fork_started` 和 `thread_rewound` 接在它们指的位置后面。一条线的 Session 从它的路径算出来，路径以外的不算。（已定）
- **恢复时一次读出整份，** 按线分开重放。（已定）

## 写入前的检查

违反下面任何一条，整组都不写：（已定）

- 同一条路径上，每个调用只有一条 `call_finished`。
- 有 Run 时不能再写 `run_started`。`run_restarted` 和 `run_finished` 要对上开着的那个 Run。写 `run_finished` 时，它的前台调用都要有了结局，或已经[算出来](calls.md#没有结局的)。
- `call_requested` 只能写在前台的 Run 里，或由后台调用从里面发起。
- 停止之后，这个 Run 不能再有新的调用，也不能再把调用转到后台。
- 同一个输入 ID、停止 ID、调用 ID 只写一次，应用发来的 `custom_recorded` 和 `assigns_changed` 也一样。

## 去重

应用发来的输入、停止、调用、`custom_recorded` 和 `assigns_changed` 都带 ID。`push` 推的可以不写，由 Shifu 生成，这样的不能重发。（已定）别的必须写。没收到 `:ok`，就用同一个 ID 再发，不会写两次。收过的 ID 全部留着，不丢旧的，所以多久以后重发都认得出。（已定，[TDR-0006](../tdr/tape/TDR-0006-application-ids-for-deduplication.md)）

- **各有各的 ID。** 输入、停止、调用互不相干，`custom_recorded` 和 `assigns_changed` 共用一组。模型和工具的结果不算在内。
- **每条线各记各的。** 包括 rewind 丢开的那些。推给另一条线的，用同一个 ID 也算新的。（提案）
- **同一个 ID 发了不同的内容，** 第二份不写，应用收到的仍是 `:ok`。

## 存储

存储写成 `Shifu.Tape` 的回调：按期望的编号在一条线上追加，读，存取一条线的 Snapshot。（已定）

- **整组写入。** 一组要么全写，要么都不写，写到一半断电也一样。（已定）
- **期望的编号。** 那条线的末尾不在期望的编号，说明有别人在写，什么都不写，回 `{:error, :conflict}`。检查和写入是一步。（已定）
- **几条线会同时写。** 适配器要能在同一个 Session 里同时收到几条线的追加。数据库用 Session、线和编号三个作主键。（已定）追加的时候也要能读，读到的总是整组的。（提案）
- **自己带时限。** 每个回调都不能一直不返回，因为写的时候 `Thread` 停着等。（已定）自带的适配器有选项 `:timeout`，默认 5 秒。读一份很长的 Tape 时，每一段各算。（提案）
- **超时或出错。** 不知道写没写成，以 Tape 上实际有的为准，见[写入失败](kernel.md#写入失败)。回调崩溃时，日志里带调用栈，只写参数的个数，异常只写说明，不写字段。（已定）

自带两种：`Shifu.Tape.Memory` 放在内存里，给测试和试用。`Shifu.Tape.Jsonl` 写文件。

### 文件存储

一份 Tape 是一个目录，每条线一个文件。（已定）一行写一条 Entry，里面有给人看的 JSON 字段和压缩过的 Erlang term（base64）。读的时候只认 term，JSON 只用来看，或给 `jq` 搜索。编码和解码都只在它里面，内核和存储的接口不知道 JSON。（已定，[TDR-0007](../tdr/tape/TDR-0007-jsonl-with-erlang-term.md)）

```text
tapes/s_1/main.jsonl
tapes/s_1/12.jsonl
```

- **校验在一组的最后一行。** 没有它，整组都不算。它还记着这一组该从文件的哪个字节开始。别人先写了，位置就对不上，这组不算，写的人收到冲突。更早的内容坏了会报错，说出缺了哪个编号。（已定）
- **不要手改。** 改了校验就不对。

### Snapshot

Snapshot 只是为了省时间，丢了可以从头重放。

- **一条线的整个 Session，写在那条线的文件里。** 它自己占一行，不是 Entry，没有编号，插件也看不到。文件又长了上一份那么大，才写新的。（已定）第一版只给主线存，fork 从主线的 Snapshot 或从头算起。
- **要在路径上。** rewind 之后，丢开的那段上的不能用。用 `load_snapshot(session_id, line, at_most, opts)` 找某个编号之前最近的一份。（提案）
- **对不上就不用。** 它只对同样的插件、顺序、参数和代码有效。插件的版本用模块的 md5 加上参数的哈希，不存参数的原文，因为里面可能有密钥。插件调用的别的模块改了看不出来，要顺手改一下插件的参数，才会从头重放。（已定）
- **存储可以不收新的。** 手上那份还够用，就留着它，照样回答 `:ok`。每种存储自己决定怎么存。（已定）
