# Session 上的状态

Session 是从 Tape 算出来的当前状态，每条线一份，由那条线的 `Thread` 保存。插件的状态也在上面，像 Plug 那样分 `assigns` 和 `private`。（已定，[TDR-0014](../tdr/plugins/TDR-0014-no-lifecycle-hooks.md)）

```elixir
%Shifu.Session{
  # 内核维护，插件只读
  id: "s_1",
  line: "main",
  number: 7,                                # 这条线最后一条的编号
  path: [{"main", 1, 7}],                   # 走过的路径，一段一段的，最新的在前
  run: %{id: {"main", 2}, kind: :model, stopping: false},   # 没有 Run 时是 nil
  calls: %{                                 # 没结束的，和当前 Run 里的，用调用 ID 作键
    {"main", 4} => %{tool: "model", args: %{...}, source: Shifu.Plugins.DefaultLoop, mode: :foreground,
                     stopping: false, meta: %{}, outcome: :ok},
    {"main", 6} => %{tool: "edit_file", args: %{"path" => "lib/a.ex", ...}, source: {{"main", 5}, 1},
                     mode: :foreground, stopping: false, meta: %{}, outcome: nil}
  },
  ids: ...,                                 # 收过的 ID，用来去重
  configured: %{},                          # Tape 上最新的插件列表，见下面
  tools: %{                                 # 模型能要求的工具
    "edit_file" => %{description: "...", input_schema: %{...}, output_schema: %{...}}
  },

  # 大家共享，应用也能读
  assigns: %{lint: :stale, messages: [...]},

  # 内核里存着所有插件的。调用一个插件时，它只看到自己的那一格
  private: %{AutoLint => %{dirty: true}, Shifu.Plugins.DefaultLoop => %{...}},

  # 正在看的是哪个插件，和 Tape 上写的一样。不在插件的回调里就是 nil
  plugin: AutoLint
}
```

## 谁能改什么

- **`assigns` 共享，`private` 只有自己的插件能读写。**（已定）审批这类不能被别人改的状态放 `private`。
- **工具、插件和应用都能改 `assigns`，都要经过 Tape。** 见[改 `assigns`](#改-assigns)。（已定，[TDR-0018](../tdr/plugins/TDR-0018-assign-through-the-tape.md)）
- **`init` 只给自己的 `private`，不给 `assigns`。** `assigns` 从 Tape 算出来，写之前是 `nil`，读的时候要想到这一点。（已定）
- **其余字段归内核。** 插件改了不会生效，内核会警告。（已定）应用收到通知 `{:ignored_change, plugin, fields}`，每个插件只说一次。
- **只放数据。** 进程、引用和函数在重启后没有意义。时间和随机数从 Entry 里取。`private` 会存进 Snapshot，不要放密钥。

应用一条 Entry 时，内核先放好 `assigns` 的新值，更新 `run` 和 `calls`，再按配置的顺序调用各插件的 `apply_entry`，最后才清掉不再需要的调用。所以 `apply_entry` 总能用调用 ID 查到是哪个工具。

## 看整条 Tape 的插件

Session 从这条线的路径算出来，rewind 以后 `assigns`、`private`、`calls` 一起退。`init` 返回 `whole_tape: true` 的插件例外：它的 `apply_entry` 看到每条线的每一条，包括丢开的，`private` 不退。同一条线上的按编号先后来，不同的线之间没有先后。传给它的 Session 仍是自己这条线的，所以别处的调用要用 `Shifu.Entry.position/1` 自己记；它在这时改的 `assigns` 算在这条线上。见 [fork 和 rewind](forks.md#看整条-tape-的插件)。

## 内核的字段

- **`run`。** 当前的前台 Run：ID、`kind`、是不是正在停。写下 `run_started` 就有，写下 `run_finished` 就是 `nil`，`run_restarted` 不改它。插件用 `stopping?(session)` 问是不是正在停。（已定）background Run 不在这里，它管的是 `calls` 里 `mode: :background` 的那些。（提案）
- **`calls`。** 没结束的调用，以及当前 Run 里已经结束的。还在跑的，`outcome` 是 `nil`。（已定）进程没了、Tape 上没有结局的，内核填上[算出来的](calls.md#没有结局的)。（提案）参数也在里面，因为启动要用。（已定）
- **`path`。** 这条线的[路径](tape.md#几条线)，一段是 `{线, 第一条, 最后一条}`，最新的在前。fork 或 rewind 过，就不止一段。用 `Session.later?(session, 一个位置, 另一个)` 问路径上谁在后，插件里是 `later?/3`。不在路径上的，算在所有的前面。（提案）
- **`ids`。** 见[去重](tape.md#去重)。
- **`configured`。** Tape 上最新的[插件列表](plugin-list.md)，连同选项。和别的状态一样从 Tape 算出来。
- **`tools`。** 没有标 `internal` 的工具的名字、说明和两个 schema。来自插件的配置，不在 Tape 上，也不存进 Snapshot。（已定）

排队的输入不在 Session 上，因为还没写进 Tape，插件看不到。

## 改 `assigns`

新的值写成一条 `assigns_changed`，和别的 Entry 一样走一遍全部插件，由内核放进 `assigns`，不用自己写 `apply_entry`。（已定）写法见 [#14](https://github.com/fahchen/shifu/pull/14)：

```elixir
# 工具，和结果一起。:error 和 :unknown 也能带
{:ok, "done", assigns: %{title: "Fix login"}}

# 插件，在 propose 里提议，或在 prepare_entry 里附加
{:ok, [assign(:mode, :plan)]}
{entry, [assign(:mode, :plan)]}

# 应用。要防重复，或一次改几个，就用 append
Shifu.assign(session, :mode, :plan)
Shifu.append(session, "a_1", Shifu.Entry.assigns_changed(%{mode: :plan, title: "Fix login"}))
```

`assigns_changed` 的内容是 `%{entry_id, by, assigns, beside, meta}`：（已定）

- **只改写了的键。** 其余不变，没有删除，写 `nil` 就行。谁都能改任何键，后写的生效。
- **`by`。** 是 `:app`、插件，或工具的名字（字符串）。插件写成模块名，有别名就写成 `{模块名, 别名}`。
- **内核先放好值，再问 `apply_entry`。** 插件在那里改同一个键，以插件的为准。那里要用 `assign(session, key, value)`，`assign(key, value)` 只是做一条 Entry。
- **工具带的值和结果一起写，或都不写。** 插件拒绝结果，值也不写。插件拒绝值，结果也记 `result_denied`，因为它们是一组。没有结果就被停止、崩溃、超时，或结果不符合 `output_schema`，值都不写。
- **不开始新的 Run，也不排队。** 但会再问一次插件。
- **每次写整个新的值。** 会一直变长的列表，每项写一条 `custom_recorded`，再用 `apply_entry` 收集更省。实测 1,000 项的列表，前者在 Tape 上约 2 MB，后者 0.17 MB。
- **计数放在 `apply_entry` 里。** 工具看到的是启动那一刻的 Session，两个工具同时读出一个数再加一，会少一次。
