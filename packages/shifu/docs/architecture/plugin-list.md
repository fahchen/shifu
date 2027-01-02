# 插件列表

用哪些插件、什么选项、什么顺序，都写在 Tape 上，运行时能改。每条线[各有一份](#每条线各有一份)。回调和顺序见[插件](plugins.md)。

## 存在 Tape 上

一种 Entry，`plugins_changed`，每次写整份：插件列表、工具重名时用谁的（`:tools` 选项），和给 fork 用的、起过名字的列表（`:forks` 选项）。（已定，[TDR-0021](../tdr/plugins/TDR-0021-plugin-list-on-the-tape.md)）

```elixir
# 第一次启动，写进 Tape
Shifu.start_session(
  id: "s_1",
  tape: tape,
  plugins: [Approval, {Shifu.Plugins.Model, big}, DefaultLoop],
  forks: %{"research" => [plugins: [WebSearch, {Shifu.Plugins.Model, small}, DefaultLoop]]}
)

# 以后重开，不写 plugins 就用 Tape 上的
Shifu.start_session(id: "s_1", tape: tape)
```

- **重开时又写了 `plugins`。** 和上次启动时写的一样，就用 Tape 上的，运行时改过的都还在。不一样，说明应用改了配置，就换成新写的，再记一条 `plugins_changed`。（已定）
- **只有内核写它，不问别的插件。** 插件在 `apply_entry` 里看得到，插件提议它会被当成坏了的提议。主线的第 1 条就是它。（已定）
- **写着什么。** `plugins` 是按顺序的 `{模块, 选项}`，还有 `tools`、`forks`，和 `given`：应用最近一次给的这三样。`given` 单独存，因为列表在运行时会变，要靠它看出应用有没有改配置。
- **空的 Tape 不写 `plugins`，** 就是没有插件。rewind 到空白，路径上没有列表，就用现在的，并写进新的路径。（已定）
- **启动时要读得到 Tape。** 读不到就不知道列表，`start_session` 返回 `{:error, reason}`，不留下 Session。
- **`tools` 和 `forks` 跟着 `plugins`。** 只写它们不写 `plugins` 是 `{:error, {:needs_plugins, option}}`。三样里有一样和上次不同，就算改了配置。`forks` 启动时检查、存下来，fork 时用 `config:` 选一个。
- **`Thread` 重启后，** 以 Tape 上的为准，不用启动时的参数。（已定）

## 选项要能存

- **能写的。** 普通数据，和 `&MyApp.key/0` 这样的具名函数。
- **匿名函数、pid 和 `make_ref/0` 给的引用不能写。** 匿名函数重新编译后就失效。写了，启动失败，原因是 `{:unstorable_option, plugin, option}`，说出是哪个插件的哪个选项，不说值。端口也一样。所以 `api_key: fn -> ... end` 要改成具名函数。（已定）
- **密钥只写名字或取它的函数，不写值。** 名字怎么起，见[密钥和变量](../../../shifu_plugins/docs/architecture/secrets.md)。直接写了值，Shifu 认不出来，会存进 Tape，订阅的人也看得到。
- **模块后来改名或删了。** 重开时报错，原因是 `{:not_a_plugin, module}`，应用写一份新的列表就能打开。
- **不对就报错，不带值。** 每组选项都有 schema。`start_session` 里值不对是 `{:invalid_option, option}`，插件的 `as`、`on_crash`、`timeout`、`init_timeout` 不对是 `{:invalid_option, plugin, option}`，只说是哪个。插件自己的选项由它的 `init` 检查。连模块都不是的，说它排第几：`{:not_a_plugin, {:at, 2}}`。（已定，[TDR-0037](../tdr/architecture/TDR-0037-options-have-a-schema.md)）

## 运行时改

```elixir
:ok = Shifu.add_plugin(session, {WebSearch, site: "hexdocs.pm"}, before: DefaultLoop)
:ok = Shifu.update_plugin(session, WebSearch, site: "elixir-lang.org")
:ok = Shifu.remove_plugin(session, WebSearch)
```

能加、能改、能去掉，都由 `Thread` 来做。（已定）步骤：（已定）

1. 开新插件的 `Plugin`，问它的 `init`，做启动时的那些检查：重复、重名的工具、缺了的 `required_tools`。不对就报错，什么都不变。
2. 用新的列表，从头重放这条线，得到新的状态。和现在改了配置再重启一样。
3. 在两组写入之间写 `plugins_changed`，从下一组起用新的。
4. 启动它自带的进程，停掉去掉的那些 `Plugin`。新的进程起来之前，这条线不提议，也不启动工具。

- **返回什么。** `:ok` 表示新列表已经在 Tape 上。重复、重名的工具、缺 `required_tools`、`init` 出错等，和启动时的原因一样，什么都不变。`{:no_reply, reason}` 表示不知道写没写。
- **一次做一个。** 后面的排队，在那时的列表上做。问 `init` 的时候 Session 照常工作。
- **中途崩溃。** 只会是旧的列表或新的，以 Tape 上的为准：问 `init` 时崩溃，什么都没写；写的时候崩溃，写进去了就是新的。
- **去掉插件要等空闲。** 这条线不空闲，或有没结束的调用（后台的也算），`remove_plugin` 返回 `{:error, :busy}`，什么都不变，和 rewind 一样。应用等空闲再试，或先停止。对所有插件都一样。（已定）
- **正在跑的调用不受影响。** 加插件和改选项马上生效，已经在跑的工具接着跑完。还没启动的调用，改了选项以后没有这个工具了，就记 `denied`，原因是 `:not_registered`。（已定）
- **改选项时。** 子进程的定义没变的接着跑。变了的先停旧的，停完再启动新的，不等它的工具。新的 `child_spec` 写坏了，`update_plugin` 仍然回 `:ok`，旧的已经停了，这个插件记 `:stopped`。（已定）
- **关掉 `Shifu.Plugins.Secrets` 的 `redact`。** 马上生效。之前读过的值仍然遮到空闲，见[遮](../../../shifu_plugins/docs/architecture/secrets.md#遮)。（已定）
- **插件在 Tape 上的内容处坏掉时，** 改不了列表，返回它的 `Shifu.PluginCrash`。关掉 Session，带新的 `plugins` 打开。
- **去掉的插件，状态也没了。** 它写成 `assigns_changed` 的值还在，那是 Tape 上的。
- **只能由应用改。** 模型没有这样的工具。

## 每条线各有一份

- **fork 继承开它的那条线现在的列表。** 从更早的位置 fork 也一样，对话是那时的，插件是现在的。继承之后各改各的。（已定）
- **也可以换一套。** `config: "research"` 用起过的名字，`plugins: [...]` 直接传。名字只是简写，fork 时就换成列表，两种写进 Tape 的都是列表。（已定）
- **重启后自己接着跑。** 不用等应用再给一次插件。
- **rewind 时一起退。** 后来加的不再用，后来去掉的加回来，先问它的 `init`。问不出来，rewind 就报错，什么都不变。（已定）
- **`Plugin` 各开各的，自带的进程能共用。** 继承的插件和开它的那条线用同一份自带的进程，没有线在用了才停。fork 改了某个插件，只给这一个另开一份。（已定，`Plugin` 各开各的是提案）
- **找得到自己的那份进程。** 工具拿到的 `context.thread` 和带来它的那次 `init` 拿到的一样，所以 `Shifu.Plugin.name/2` 不用知道自己在哪条线上。在哪条线上看 `context.line`，插件看 `session.line`。（已定）
- **换了插件的 fork，** 状态从头重放。换了别家的模型，它读不了历史里的推理内容，只发文字和工具调用。自带的几个模型按 `:base_url` 认是不是同一家。（已定）
- **改插件带 `line:`。** 一条线上的改动不动别的线。改主线（或开它的那条线）时，会停掉或重启 fork 还在共用的进程，就返回 `{:error, :busy}`，fork 空闲了再改。别的改动照常。（已定）空闲的 fork 不挡：它不占着共用的进程，下次接着做之前再看开它的那条线有什么，选项还一样的就接着共用，不一样的另开一份。（提案）
- **哪些算共用。** 模块、别名和选项都和开它的那条线一样，就用它的 `init` 结果和自带的进程，不再问。别的问 `init`，另开进程。改回一样的选项，不会重新共用。（已定）
- **自己那份和共用的怎么分。** fork 里另开的插件，`init` 拿到的 `thread` 只找自己这条线的名字；工具的 `context.thread` 先找自己的，没有再往上找。回调里用 `Shifu.thread(session.id, session.line)`。（已定）
- **自己的进程不在，就是没有。** fork 自己那份进程的名字，不管是崩了在重启、放弃了还是没起来，都不往上找；还不知道自己有哪些名字时也不往上找。不然拿到的是别的列表的值，比如开它的那条线的密钥。工具后来才起名注册的进程不在其内。（已定）
- **起不来。** fork 还没开就起不来（`init` 出错），开它的调用记 `error`。已经在 Tape 上的 fork，恢复后再试 5 次，再按插件的标记：不带它接着跑，或放弃这个 fork，开它的调用记 `error`。（已定）空闲的 fork 要接着做时起不来，手上没有没做完的事，就只让在等它的调用记 `error`，停掉它的进程，不写 `fork_closed`。下次要用时再试，所以换个版本修好插件，它就能接着做。（提案）
