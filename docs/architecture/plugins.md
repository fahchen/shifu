# 插件

插件决定下一步做什么、什么能写进 Tape，并带来工具。没有按 Turn 或 Run 触发的 Hook，插件看 Session 上的状态来决定。（已定，[TDR-0014](../tdr/plugins/TDR-0014-no-lifecycle-hooks.md)）能运行的插件见[例子](#例子)。

## 回调

6 个回调的名字、参数和返回值都已定，每个都可以不写：（[TDR-0015](../tdr/plugins/TDR-0015-six-optional-callbacks.md)）

```elixir
# 启动时问一次：带来哪些工具、自己的初始状态和自带的进程
@callback init(Shifu.agent(), opts :: keyword()) ::
            %{
              optional(:tools) => [Shifu.Tool.t()],
              optional(:private) => map(),
              optional(:children) => [Supervisor.child_spec()],
              optional(:required_tools) => [tool_name :: String.t()],
              optional(:whole_tape) => boolean()
            }

# 下一步做什么：只提议，不改状态。带 after 时，到时会再问
@callback propose(Session.t()) ::
            :pass
            | {:ok, [Entry.t()]}
            | {:wait, reason :: term()}
            | {:wait, reason :: term(), after: integer()}

# 写入前，先改：可以改内容，也可以在后面附加 custom 和 assigned
@callback prepare_entry(Session.t(), Entry.t()) ::
            Entry.t()
            | {Entry.t(), added :: [Entry.t()]}

# 都改完了，倒着再改一次：只能改内容，不能附加
@callback revise_entry(Session.t(), Entry.t()) :: Entry.t()

# 写入前，再查：看到的就是将要写入的
@callback check_entry(Session.t(), Entry.t()) ::
            :ok
            | {:hold, reason :: term()}
            | {:deny, reason :: term()}

# 更新 assigns 和自己的 private，重建时也走这里
@callback apply_entry(Session.t(), Entry.t()) :: Session.t()
```

只有这一个 behaviour，不按角色拆。没写的回调直接跳过，没有默认实现。每个都有“不介入”这个自然的含义：（已定）

| 没写 | 等于 |
| --- | --- |
| `init` | 不带工具、初始状态和进程 |
| `propose` | 不提议 |
| `prepare_entry` | 不改内容 |
| `revise_entry` | 不再改 |
| `check_entry` | 放行 |
| `apply_entry` | 不更新状态 |

### 启动时

- **先排好。** 内核给每个回调列出写了它的插件，之后只问这些。一轮里没有插件要问，就不启动进程。（已定）
- **一个回调都没写的插件，启动失败。** 原因是 `{:no_callbacks, module}`。（已定）
- **没有插件写 `propose`，在日志里警告一次。** 这样的 Session 只记录收到的内容，自己不做事。（已定）
- **`required_tools`。** 插件离不开的工具，由别的插件带来。缺了就启动失败，原因是 `{:missing_tool, name, module}`。内核只查有没有，不管名字的含义。（已定）
- **`whole_tape`。** `true` 的插件看整条 Tape，rewind 不退它的状态，见[看整条 Tape 的插件](state.md#看整条-tape-的插件)。
- **同一个插件能配多次。** 用 `as:` 各起一个别名，比如 `{Files, as: :docs, root: "docs"}`。其中一个可以不写。插件和别名都一样，启动失败，因为两份 `private` 会互相覆盖。（已定，[TDR-0028](../tdr/plugins/TDR-0028-plugin-and-alias.md)）
- **插件叫什么。** 没有别名就是模块名 `Files`，有别名就是 `{Files, :docs}`。Tape 上的 `source` 和 `by`、`:tools` 选项、通知和 `status` 里都这样写。（已定）
- **插件怎么认出自己写的。** 看 `session.plugin`，有没有别名都对，比如 `def prepare_entry(%{plugin: me}, %{data: %{by: me}} = entry), do: entry`。只写 `__MODULE__`，配了别名就认不出来。（已定）
- **别名管不到插件自己起的名字。** 工具名、`Shifu.Plugin.name/2` 的 `key` 和 `assigns` 里的键仍会撞上，插件要用自己的选项区分。工具重名时，照旧由 `:tools` 选项决定用谁的。（已定）
- **每个回调前都写 `@impl true`。** 名字拼错等于没写，把 `check_entry` 拼错就会悄悄放行。写了它，拼错时编译会警告，再在 CI 里把警告当错误。（已定）

### 问谁，按什么顺序

顺序只由应用决定：启动时的配置，和运行时的 `add_plugin`、`update_plugin`、`remove_plugin`。列表写在 Tape 上，见[插件列表](plugin-list.md)。（已定）

- **`propose`。** 按配置的顺序问，第一个不是 `:pass` 的回答生效，后面的不问。没有 Run 时也问，正在停止时不问。`{:ok, []}` 等于 `:pass`，`after` 小于 1 按 1 毫秒算。（已定）提议被别的插件拒绝、什么都没写时，接着问下一个。（已定）
- **`prepare_entry`。** 按配置的顺序，每个都跑一次，后一个拿到的是前一个改完的 Entry。（已定）
- **`revise_entry`。** 所有 `prepare_entry` 跑完后，写了它的插件按相反的顺序再改一次，每条 Entry 只问一次。所以排在第一个的插件最后改。（已定）
- **`check_entry`。** 每个都问，看到的内容一样，最严的回答生效：拒绝、等、放行。所以把关的插件谁先谁后没有影响。（已定）
- **`apply_entry`。** 每条写入的 Entry，每个插件都执行，包括停止。后面的插件看得到前面写的 `assigns`。（已定）

所以默认 Loop 一般排在最后，去密钥的插件排在第一个。

什么时候再问 `propose`：有新的 Entry、插件要求的时间到了，或应用调用 `Shifu.ask_again`。（已定）

## 写入之前：先改，再查

输入、应用的 Entry、调用、转到后台、结果，以及插件的提议，写入前都要经过这几步。用户或应用的停止，以及内核自己写的 Entry，只走 `apply_entry`。（已定，[TDR-0016](../tdr/plugins/TDR-0016-change-first-then-check.md)）

1. 所有插件的 `prepare_entry` 按顺序跑完。
2. 写了 `revise_entry` 的插件，倒着再改一次。附加的 Entry 也走这两步。
3. 内核检查一次调用的参数。
4. 所有插件的 `check_entry` 看到的，就是将要写入的内容。

一组里的 Entries 按顺序问。问后一条时，前面放行的已经算进 Session，所以插件看得到同一组里有谁先开始，看不到排在后面的。（已定）

Tape 上有意图就代表已经放行，没有意图就肯定没启动过。等审批的调用遇到重启，不会被当成启动过。（已定，[TDR-0010](../tdr/calls/TDR-0010-ask-before-writing-the-intent.md)）

### 能改什么

- **只能改内容。** 参数、输入的内容、结果的内容、`custom` 的数据、`assigned` 的值和附加信息可以改，一个调用是不是一启动就在后台也可以。工具的名字、类型、来源、各种 ID、名称和结局不能改，改了算插件出错。两遍都一样。（已定）
- **第二遍只改，不附加。** `revise_entry` 只返回改好的 Entry，返回 `{entry, []}` 也算出错。没有按成败触发的条件。（已定）
- **每次要给出一样的内容。** 被拦住的调用会反复提议、反复改写。每次都不一样的话，批准永远对不上，用户会一直被问。不会执行没批准的内容。
- **模型写错了工具的名字，改它的回答。** 插件在 `prepare_entry` 里把回答里的 `Edit` 换成 `edit_file`，之后的调用、结果和对话就都是同一个名字。只改调用的话，模型认不出结果，会一直再要。

### 附加

- **怎么写。** 不附加就返回那条 Entry，附加就返回 `{entry, [附加的]}`。附加的只能是 `custom` 或 `assigned`，和原来那条同一组写入，紧跟在它后面。返回 `nil`、`[]` 或列表都算插件出错，要拦就用 `check_entry`。插件启动工具只能走 `propose`。（已定）
- **附加的走一遍全部插件。** 从第一个插件开始，两遍修改和 `check_entry` 都问，包括附加它的那个。这样凡是写进 Tape 的，都经过了全部插件。（已定）
- **附加的还能再附加。** 一条 Entry 最多引出 100 条，超过就算插件出错，按崩溃处理。算在加上最后一条的那个插件头上。（已定）工具带来的 `assigned` 不算在内。（已定）
- **拒绝附加的那条，就等于拒绝原来那条。** 它们是一组。附加在新调用上的那条被要求等，这个调用也一起等。（已定）
- **原来那条被拒绝时，附加的不写。** 里面可能正好有被拒绝的内容。拒绝本身和原因在 Tape 上。记审计的插件要自己从 `denied` 里看。（已定）
- **顺序。** 每条都紧跟在它附加到的那条后面。输入带来 `a` 和 `b`，`a` 又带来 `c`，写进去就是输入、`a`、`c`、`b`。后台工具的 `call_deferred` 仍紧跟在调用后面，排在附加的前面。（已定）一条改完两遍，才轮到附加在它后面的。（已定）
- **来源由内核填。** 插件改了 `by` 或 `beside` 算出错。附加的也不能占用应用的 ID，写了会被内核去掉。（已定）
- **要挑类型。** 附加的那条也会回到自己手里。对每条 Entry 都附加的插件，会一直给自己附加，到 100 条就算坏了。用模式匹配写清楚给哪种 Entry 附加，或先写一条匹配 `%{plugin: me}` 和 `by: me` 的子句，跳过自己附加的。

### `check_entry` 的回答

“等”只能用于新的调用。（已定）后果按类型不同：（已定）

| 哪种 Entry | `{:hold, reason}` | `{:deny, reason}` |
| --- | --- | --- |
| 插件提议的新调用 | 不写入，以后再提议时再问 | 写 `call_requested` 和结局为 `denied` 的 `call_finished`，不启动 |
| 应用启动的调用 | 不写入，把原因回给应用，由它再发 | 不写，把原因回给应用 |
| 输入、应用的 Entry | 不允许 | 不写，把原因回给发送方 |
| 转到后台 | 不允许 | 不写，调用留在前台 |
| 调用结果 | 不允许 | 结局写成 `result_denied` |
| 结局是 `unknown` 的结果 | 不允许 | 仍记 `unknown`，内容换成 `{:denied, reason}` |
| 其他提议 | 不允许 | 这组提议都不写，接着问下一个插件 |

- **`cancelled` 和 `:lost` 由内核直接写，不问插件。**（已定）
- **漏掉的情况会放行。** 插件写了 `prepare_entry`、`revise_entry`、`check_entry` 或 `apply_entry`，`use Shifu.Plugin` 就给它自动补上最后一条兜底的子句，分别是原样返回、放行和不改状态。所以插件只写自己关心的，别人附加的也不会让它崩溃。（已定）做安全检查的插件要自己写全，包括 `assigned`。
- **只管写进 Tape 的内容。** 工具用 `emit` 发的流式输出直接发给应用，日志里的异常说明也不经过它。拒绝模型或插件要求的调用，它的参数仍在 Tape 上，要求它的那条模型回答也在。所以要去掉参数里的密钥，得在两遍修改里改掉模型的回答和参数，不能只靠拒绝。
- **去密钥的插件两遍都写。** `prepare_entry` 先清一遍，后面的插件就看不到密钥。`revise_entry` 最后再清一遍，包括别的插件改进去的。`assigned` 里也可能有密钥，每种 Entry 的 `meta` 里也是，一样要清。用户或应用的停止不问插件，所以它的 `meta` 清不到，不要把密钥放进去。第二遍不能附加，所以那时才清掉的不会留下记录。

## 在 Task 里跑

插件可能出错，不能当成纯函数。每一轮用一个 Task 跑完要问的回调。工具的每次运行另有自己的进程。每个回调默认最多 5 秒，可以按插件改，超时就算坏了。（已定，[TDR-0017](../tdr/plugins/TDR-0017-plugins-run-in-tasks.md)）

- **`apply_entry` 只能用传进来的 Session 和 Entry。** 重建时会再算一遍，所以不发消息，不取时间和随机数。其他回调可以查外面，但可能被多问一次，要长期留下的结论写成一条 `custom`。`propose` 只看 Session。（已定）
- **`init` 是例外。** `init_timeout` 默认是 30_000 毫秒，可在插件配置里改。它由 Session 里的 `PluginManager` 来问，一个插件问完再问下一个，每个开一个 Task，启动 Session 的进程等结果，慢了只拖住它。（已定）
- **回调留下链接的进程。** 回调返回时还在，就结束它并警告，回答照用，不算插件坏了。（已定）不结束的话，它后来崩溃，会算到别的插件头上。
- **回调不能调用自己的 Session。** 马上报错，因为 Session 正在等这个回调。（已定）

## 自带的进程

写在 `init` 返回的 `children` 里，放在单独的 Supervisor 下。（已定）有始有终的事用调用，一直开着的用 `children`，比如监听一个频道。它的状态不在 Tape 上，重要的结果要用 `Shifu.append` 或 `Shifu.send_input` 写回来。`send_input` 先返回，收到 `:ok` 之前要留着结果，见[发输入](processes.md#发输入)。

它们在 `start_session` 返回之后启动，按插件的顺序一个插件一个插件地来。有一个起不来，这个插件的进程全停，记成 `:stopped`，通知应用，别的插件照常。反复崩溃被放弃的也记 `:stopped`。都启动过一遍之前，Session 是 `:starting`，不问插件，也不启动工具，所以进程启动时不要等 Session 的回答。（已定）`child_spec` 由每个插件自己启动时再算，写坏了只停这个插件，记 `:stopped`，通知应用，`start_session` 照样成功。（已定，[TDR-0043](../tdr/plugins/TDR-0043-each-plugin-starts-its-own-processes.md)）

用 `Shifu.Plugin.name(agent, key)` 起名，工具用同一个名字找它，重启后也不变。`key` 在一个 Session 里不能重复。（已定）

## 插件出错时

抛异常、退出、超时、返回不认识的东西，都算插件坏了。这时这一轮还没写入，丢掉它就行，Agent 不受影响。（已定）

提议里有一条不合规则，不算坏了：整个提议丢掉，通知应用，接着问后面的插件。（已定）

坏了先再试。这期间新的调用都不启动，新的输入也不收，内核通知应用。已经在跑的继续，停止始终可用。连着坏到[上限](processes.md#重试的上限)，就跳过它接着跑，或让这个 Run 失败，见[下面](#坏了以后照跑还是让-run-失败)。（已定，[TDR-0041](../tdr/architecture/TDR-0041-every-retry-has-a-limit.md)）具体这样处理：（已定）

| 哪里出错 | 内核怎么做 |
| --- | --- |
| `init` | Session 启动失败。启动过以后，整条线重启时再问，出错就写日志并通知应用，过一会儿再问，一共 5 次。还不行，按插件上的标记：不带它接着跑，或放弃这条线 |
| 处理输入、应用的 Entry 或应用启动的调用时 | 什么都不写，把原因回给发送方 |
| 处理调用结果时 | 先不写，结果留在内存里，通知应用，插件好了再写。这时停止它，就记 `result_denied` |
| 问插件提议的新调用时，`prepare_entry`、`revise_entry` 或 `check_entry` 坏了 | 当作“等”，有别的插件拒绝时也一样。被拒绝的调用也要写进 Tape，而坏了的可能正是去密钥的插件 |
| 一条 Entry 引出的附加超过 100 条 | 按 `prepare_entry` 坏了处理 |
| `propose` 坏了，或它提议的其他 Entry 让插件坏了 | 什么都不写，通知应用，过一会儿再问，到了上限按标记 |
| `apply_entry` 处理停止或重建时坏了 | 停止照样写，内核自己的部分照样更新。插件还没看到的几条，下一轮再补 |
| 连续提议 100 次，中间没有新消息 | 停止追问，通知应用，下一条消息再问。`Shifu.start_session(max_proposals: n)` 可改上限，`:infinity` 不设上限 |

- **处理结果时坏了，不能记成 `error`。** 不然模型会以为没做成，把已经成功的事再做一遍。（已定）
- **自动再问，最多 5 次。** 坏了的插件，过 0.2、0.4、0.8、1.6、3.2 秒各再问一次，有新消息时也问。约 6 秒后还坏，就不再问了。（已定）
- **每件事各算各的。** 同一个插件在同一种 Entry（调用再按工具分）上连着坏才算，问成了就清零。这样 `Approval` 只在 `delete_files` 上崩溃时，别的调用一直成功，也不会让它一直重试。间隔还没到又坏了，比如来了新消息，不多算一次。发送的人重发，也算一次。同一种 Entry 上，每个回调也各算各的。`crash.about` 说是哪一种，比如 `{:call_requested, "delete_files"}`。（提案）
- **内核走在插件前面。** 停止，以及停止后结束 Run，都不等插件。所以 `assigns` 可能比 Tape 旧，`status` 里的 `behind` 说明差几条。（已定）

### 坏了以后照跑，还是让 Run 失败

试了 5 次还坏，看插件上的标记 `on_crash`：（已定，[TDR-0041](../tdr/architecture/TDR-0041-every-retry-has-a-limit.md)）

| 标记 | 试完 5 次以后 |
| --- | --- |
| `:skip`，默认 | 跳过它，Session 接着跑 |
| `:fail_run` | 这个 Run 失败并停下，Session 还在。下一条输入再问它，修好了就照常跑 |

插件自己写，应用配置时可以改：

```elixir
defmodule MyApp.Approval do
  use Shifu.Plugin, on_crash: :fail_run
end

plugins: [{MyApp.Approval, on_crash: :skip}]   # 以应用写的为准
```

应用每次坏了都收到 `{:plugin_crashed, crash}`，试完 5 次还坏，两种标记都再收到一条 `{:plugin_failed, plugin}`。（已定）

`Approval` 一问就崩，模型要跑 `delete_files`：

- **`:fail_run`：** 约 6 秒后 Run 结束，文件没删。改好 `Approval` 再发一条消息，照常跑。
- **`:skip`：** 约 6 秒后 `delete_files` 直接跑，没有人批准。

**把关的插件都要写 `:fail_run`。** 内核不限制哪些插件能跳过，后果由应用负责。（已定）跳过它们会这样：

| 跳过谁 | 会发生什么 |
| --- | --- |
| 管审批的 | 没批准也会执行 |
| 拦密钥的 | 密钥写进 Tape，删不掉，模型也看得到 |
| 决定下一步的 Loop | Run 一直开着，没有人结束它 |
| 检查代码的 | `assigns` 停在旧的值，没检查的代码可能放行，也可能一直等 |
| 把回答发到频道的 | 回答不发出去，Run 正常结束 |

- **自带的已经写好。** `Shifu.Secrets`、`Shifu.DefaultLoop` 和 `Shifu.Model` 是 `:fail_run`，`Shifu.Branching` 是默认的。例子里 `Approval`、`Guard`、`Redactor`、`Files`、`Budget`、`Pause`、`Backup` 和 `AutoLint` 也是 `:fail_run`。（提案）
- **没写的会警告。** 插件有 `check_entry` 或 `revise_entry`，自己和应用都没写 `on_crash`，启动时在日志里说一句：它坏了会被跳过。写了 `:skip` 就不说。（提案）

`:fail_run` 具体是这样：（提案）

1. 像停止一样写 `stop_requested`，前台调用结束，不问插件。后台调用接着跑。
2. 都有了结局，写 `run_finished`，原因是 `:plugin_failed`，`meta.error` 是 `{:plugin_crashed, plugin}`。分支里也这样，所以开它的调用记 `error`，外面的 Run 接着跑。
3. 没有 Run 时没有什么可失败的：不再自动问，等下一条消息。发送的人每次都收到错误。分支等不到下一条消息，所以直接结束，开它的调用记 `error`。

`:skip` 具体是这样：跳过后不再调用它的回调，直到那条线的 Branch 重启，或应用用 `update_plugin` 改了它的选项。存储出错重建，或 `PluginManager` 单独重启，都还跳过它。它启动的调用和自带的进程继续。这期间不存 Snapshot，修好后从 Tape 开头重建，状态和没坏过一样，所以发回答的插件会把漏掉的按顺序补发。（已定）

## 例子

这些插件都在 [`examples/plugins/`](../../examples/plugins/) 里，有测试，用来检验回调够不够用。写法是例子，不是规则。

| 插件 | 做什么 | 用到什么 |
| --- | --- | --- |
| [`Files`](../../examples/plugins/files.ex) | 新建和修改文件，不许动 `.env` | 自带两个工具，用 `check_entry` 把关 |
| [`Redactor`](../../examples/plugins/redactor.ex) | 把密钥换成 `***`，每种 Entry 的 `meta` 也清 | 两遍修改，附加一条 `custom` 记数 |
| [`Memory`](../../examples/plugins/memory.ex) | 把知道的关于用户的事加到输入后面 | `prepare_entry` 改输入。带进来的密钥由排在前面的 `Redactor` 清掉 |
| [`Guard`](../../examples/plugins/guard.ex) | 结果里有密钥就拒绝整个结果 | `result_denied` |
| [`AutoLint`](../../examples/plugins/auto_lint.ex) | 改完代码自动跑 lint | 排在 Loop 前面抢先提议，状态放 `assigns` |
| [`Approval`](../../examples/plugins/approval.ex) | 批准之后才发布 | `{:hold, reason}`，只认应用写的 `custom` |
| [`Backup`](../../examples/plugins/backup.ex) | 先备份，再改文件 | 从模型的回答里看到它要改什么 |
| [`BackgroundTests`](../../examples/plugins/background_tests.ex) | 改完在后台跑测试，又改了就停掉旧的 | `background: true`，提议停一个调用 |
| [`SlackBridge`](../../examples/plugins/slack_bridge.ex) | 把频道接到 Session，回答发回去 | `children` 监听，发送写成调用 |
| [`Builds`](../../examples/plugins/builds.ex) | 启动跑几个小时的构建，跑完写成输入 | 见[外面的工作](tools.md#外面的工作) |
| [`KeepUnclear`](../../examples/plugins/keep_unclear.ex) | 结果不明时先等用户说话 | 在 Loop 前面返回 `{:wait, reason}` |
| [`Budget`](../../examples/plugins/budget.ex) | 限制请求模型的次数 | 对 `model` 调用返回“等” |
| [`Compaction`](../../examples/plugins/compaction.ex) | 对话太长时，让模型把旧消息写成摘要 | 附加一条 `compacted`，由默认 Loop 替换消息 |
| [`Pause`](../../examples/plugins/pause.ex) | 暂停和继续 | 应用写 `custom`，插件拦新的调用 |

插件之间有三种办法配合：

- **抢先。** `propose` 按顺序问，第一个不放过的生效。`AutoLint` 排在默认 Loop 前面，所以改完先 lint，再请求模型。
- **把关。** `check_entry` 问所有插件，一个说等就等，一个拒绝就不启动。
- **通过 `assigns`。** `Approval` 不认识 `AutoLint`，只看 `assigns.lint`，换一个 lint 插件也能用。代价是谁都能写它，写错的插件能让没检查的代码通过。

不能把“备份”和“修改”一起提议，因为同一组的调用会一起启动。要有先后，就先拦住后一个，等前一个有了结局再放行。
