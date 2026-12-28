# Tape

Tape 只记录发生过的事实，没有消费进度，也没有 Ack。（已定，[TDR-0003](../tdr/tape/TDR-0003-log-of-facts-without-cursor.md)）一条线的 Session 从它的[路径](#几条线)算出来，没有分支时就是整条 Tape。

- **收到。** `input_received` 只表示收到了，不表示处理完了。检查后马上写入，然后回复。（已定）
- **是否处理过。** 从状态推导，重启后也一样。（已定）怎样算处理过由 Loop 定义，内核不判断。
- **撤回。** 写入后不能悄悄撤回，要撤回得再写一条 Entry。

## 十种 Entry

| Entry | 记录什么 | 谁写 |
| --- | --- | --- |
| `input_received` | 输入 ID、内容。没有 Run 时开始一个，有就加入当前 Run | 应用发来，或插件提议 |
| `call_requested` | 工具的名字、参数、来源，是不是一启动就在后台。没有 Run 时开始一个 | 插件提议，或应用发来 |
| `call_deferred` | 调用 ID。从这里起归 Session | 插件提议，应用发来，或工具或调用写了 `background: true` 时由内核写 |
| `call_finished` | 调用 ID、结局、内容，见[每个调用只有一个结局](calls.md#每个调用只有一个结局) | 内核 |
| `stop_requested` | 停当前 Run 还是只停一个调用。应用发来的带停止 ID | 应用发来，或插件提议。插件只能提议停一个调用 |
| `run_finished` | 结束原因 | 插件提议，停止时由内核写 |
| `assigned` | 谁写的、`assigns` 里的新值，见[改 `assigns`](state.md#改-assigns) | 工具随结果带来，插件提议或附加，或应用发来 |
| `custom` | 谁写的、名称、数据 | 插件提议或附加，或应用发来 |
| `configured` | 整份[插件列表](plugin-list.md) | 只有内核 |
| `branched` | 这条线从哪个位置接着写，见[几条线](#几条线) | 只有内核 |

## 结构

只有一个词，Entry，写入前后是同一个结构。`position`、`number` 和 `written_at` 在写入前是 `nil`，只有内核能填。（已定，[TDR-0004](../tdr/tape/TDR-0004-one-word-entry.md)）其余字段：（已定）

```elixir
%Shifu.Entry{
  position: 4,
  number: 4,
  branch: nil,
  written_at: ~U[2026-12-23 12:30:00Z],
  type: :call_requested,
  version: 1,
  data: %{
    tool: "edit_file",
    args: %{"path" => "lib/a.ex", "old" => "1", "new" => "2"},
    background: false,
    source: {3, 1},
    meta: %{}
  }
}
```

- **`branch`。** 在哪条线上，主线是 `nil`。适配器读出来的 Entry 没有这个字段也算主线，由 `Shifu.Tape` 补上。
- **`number`。** 在那条线上的编号。不在 Tape 上，适配器拿到的总是 `nil`，内核写和读时填上。
- **`written_at`。** 写进 Tape 的时间。同一组的 Entries 时间一样。
- **`source`。** 谁要求了这个调用。`{3, 1}` 是位置 3 的模型响应里的第 1 个工具。插件自己提议的，由内核填：没有别名就是模块名，比如 `Files`，有别名就是 `{Files, :docs}`。应用启动的是 `{:app, id}`，插件不能冒用。（已定，[TDR-0028](../tdr/plugins/TDR-0028-plugin-and-alias.md)）
- **`background`。** `call_requested` 才有，这个调用是不是一启动就在后台。没写的由内核按工具的默认补上，所以 Tape 上总是 `true` 或 `false`。是 `true` 时后面紧跟一条 `call_deferred`，重放只看那一条。更早写下的没有这个键，照样能读。（已定，[TDR-0030](../tdr/calls/TDR-0030-background-of-a-single-call.md)）
- **`by` 和 `beside`。** `custom` 和 `assigned` 才有。`by` 是谁写的，`beside` 是它附加在哪条后面，单独写的是 `nil`。都由内核填，所以插件不能冒充应用。（已定）
- **`meta`。** 附加信息，每种 Entry 都能带，比如输入来自哪个频道、谁按的停止。内核只保存，不解释。转到后台时带的附加信息会合并进来。（已定）旧 Tape 中新增 `meta` 之前写下的 Entry 仍可能没有这个键；重放不会改写历史数据，处理这些 Entry 的代码会兼容缺少 metadata 的旧形状。
- **`version`。** `data` 的格式版本。`custom` 的归写它的人管，内核不看。其余的归内核管，现在只有 1，`configured` 和 `branched` 是 2。读到不认识的版本就报错，`{:error, {:unknown_version, position, version}}`，整条 Tape 都不用，也不往后写。写之前也查，所以写进去的都读得出来。先不做转换。（已定，[TDR-0027](../tdr/tape/TDR-0027-refuse-unknown-versions.md)）

还没写入的不会被当成事实：（已定）

- 应用、订阅者和工具只会收到写入后的 Entry。读写 Tape 时，位置是 `nil` 或不连续就拒绝。
- 插件自己填了 `position` 或 `written_at`，内核会丢掉。
- 回调里新的 Entry 的 `position` 是 `nil`。Elixir 里 `nil` 比任何数字都大，拿它比大小不会报错，只会悄悄把它当成最新的。

框架里的结构，比如 `Shifu.Entry`、`Shifu.Tool` 和 `Shifu.Session`，都用 typed_structor 定义。（已定，[TDR-0005](../tdr/architecture/TDR-0005-typed-structor.md)）

## 几条线

所有线写在同一份 Tape 上，见 [branches.md](branches.md)。这里是读写 Tape 的部分。`Shifu.rewind` 在主线上写 `branched`，见 [branches.md](branches.md#rewind)；`Shifu.fork` 开的分支自己写第一条，见 [branches.md](branches.md#fork)。

- **`branched`。** `data` 是 `%{from: from, branch_id: id, meta: meta}`。`from` 是接着写的位置，0 是空白。`branch_id` 是应用发 rewind 时用的 ID，否则 `nil`。它所在的线由 Entry 的 `branch` 说明。插件提议它和 `configured` 一样被拒绝。
- **路径。** 从一条线的最后一条往回走：普通的 Entry 接在同一条线的上一条后面，`branched` 接在 `from` 后面。
- **位置和编号。** 追加、订阅、Snapshot 和 `ids` 用位置。`call_id`、`run.started_at`、`source` 和插件自己记的用编号，取 `entry.number`。没有 `branched` 时两个数一样。
- **编号怎么数。** 普通的 Entry 是这条线用过的最大编号加一。`branched` 的 `from` 在另一条线上时，从两条线用过的最大的接着数。
- **路径之外的。** 插件看不到，Session 只记它的位置和 ID。

## 写入前的检查

违反下面任何一条，整组都不写：（已定）

- 每个调用在每条线上只有一条 `call_finished`，以那条线上的第一条为准。
- 前台调用没结束时，不能写 `run_finished`。后台调用不影响。
- 停止之后，这个 Run 不能再有新的调用，也不能再把调用转到后台。
- 同一个输入 ID、停止 ID、调用 ID 只写一次，应用发来的 `custom` 和 `assigned` 也一样。

## 去重

应用发来的输入、停止、调用、`custom` 和 `assigned` 都带 ID。没收到 `:ok`，就用同一个 ID 再发，不会写两次。收过的 ID 全部留在 Session 的 `ids` 里，不丢旧的，所以多久以后重发都认得出。（已定，[TDR-0006](../tdr/tape/TDR-0006-application-ids-for-deduplication.md)）

输入、停止、调用、应用追加的 `custom` 和 `assigned` 都有各自的 ID；`custom` 和 `assigned` 共用一组 ID。模型和工具的结果不算在内。同一个 ID 发了不同的内容，第二份不写，应用收到的仍是 `:ok`。

## 存储

存储只需要按期望位置追加、从某个位置读取、存取 Snapshot，写成 `Shifu.Tape` 的四个回调。（已定）另有两个可以不写的：`read_part/3` 和 `load_snapshot/3`。

- **整组写入。** 一组要么全写，要么都不写，写到一半断电也一样。（已定）
- **期望的位置。** 末尾不在期望的位置，说明有别人在写，什么都不写，回 `{:error, :conflict}`。检查和写入是一步。
- **超时或出错。** 不知道写没写成，以 Tape 上实际有的为准，见[写入失败](kernel.md#写入失败)。回调崩溃时，日志里带调用栈，只写参数的个数。（已定）
- **时限。** 回调在 `TapeWriter` 里跑，超过 Session 的 `:storage_timeout` 就连进程一起结束，适配器不必自己带时限。（已定）
- **按段读。** 整次读可能超时的存储，可以多写一个 `read_part(session_id, from, opts)`，回 `{:ok, entries, :more}` 或 `{:ok, entries, :done}`，每段各算时限。`:more` 时不能是空的。每段的位置和版本照整次读一样检查。可以不写，自带的两种没有写。（已定）

自带两种：`Shifu.Tape.Memory` 放在内存里，给测试和试用。`Shifu.Tape.Jsonl` 写文件。

### 文件存储

`Shifu.Tape.Jsonl` 一行写一条 Entry，里面有给人看的 JSON 字段和压缩过的 Erlang term（base64）。读的时候只认 term，JSON 只用来看，或给 `jq` 搜索。编码和解码都只在它里面，内核和存储的接口不知道 JSON。（已定，[TDR-0007](../tdr/tape/TDR-0007-jsonl-with-erlang-term.md)）

- **校验在一组的最后一行。** 没有它，整组都不算。它还记着这一组该从文件的哪个字节开始。别人先写了，位置就对不上，这组不算，写的人收到冲突。更早的内容坏了会报错，说出缺了哪个位置。（已定）
- **Snapshot 写进同一个文件。** 它自己占一行，不是 Entry，没有位置，插件也看不到。文件又长了上一份那么大，才写新的。（已定）
- **不要手改。** 改了校验就不对。

### Snapshot

Snapshot 只是为了省时间，丢了可以从头重建。

- **存一条线的整个 Session。** 现在只有主线存，分支从主线的 Snapshot 或从头算起。 恢复时读最新的一份，再读它后面的 Entries。它坏了就从头重建，`Shifu.Tape.Jsonl` 会先往前找更早的一份。
- **要在路径上。** 它那条线到它为止算进去的，要和现在这条线的路径到那里的一样。指定了要读到哪里时，只从那里往前找。不一样就用 `load_snapshot(session_id, at_most, opts)` 找更早的，`at_most` 是两条路径最后一个共同的位置，所以最多试中间 rewind 的次数那么多次，和留了多少份 Snapshot 无关。都没有就从头。没写这个回调的适配器只看最新的一份。`Shifu.Tape.Memory` 留最近 10 份。
- **里面有 `position`。** Snapshot 是一个带 `:position` 的 map，记它算到哪个位置。适配器只能看这一个键。
- **对不上就不用。** 它只对同样的插件、顺序、参数和代码有效。插件的版本用模块的 md5 加上参数的哈希，不存参数的原文，因为里面可能有密钥。插件调用的别的模块改了看不出来，要顺手改一下插件的参数，才会从头重建。（已定）
- **存储可以不收新的。** 手上那份还够用，就留着它，照样回答 `:ok`。每种存储自己决定怎么存。（已定）
