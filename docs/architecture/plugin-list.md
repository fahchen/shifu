# 插件列表

用哪些插件、什么选项、什么顺序，都写在 Tape 上，运行时能改。**一条线的部分已经写好：** 存在 Tape 上、选项要能存、运行时改。[每条线各有一份](#每条线各有一份)也写好了。回调和顺序见[插件](plugins.md)。

## 存在 Tape 上

新加一种 Entry，`configured`，每次写整份：插件列表、工具重名时用谁的（`:tools` 选项），和给分支起的名字。（已定，[TDR-0031](../tdr/plugins/TDR-0031-plugin-list-on-the-tape.md)）

```elixir
# 第一次启动，写进 Tape
Shifu.start_session(
  id: "s_1",
  tape: tape,
  plugins: [Approval, {Shifu.Model, big}, DefaultLoop],
  branches: %{"research" => [plugins: [WebSearch, {Shifu.Model, small}, DefaultLoop]]}
)

# 以后重开，不写 plugins 就用 Tape 上的
Shifu.start_session(id: "s_1", tape: tape)
```

- **重开时又写了 `plugins`。** 和上次启动时写的一样，就用 Tape 上的，运行时改过的都还在。不一样，说明应用改了配置，就换成新写的，再记一条 `configured`。（提案）
- **只有内核写它，不问别的插件。** 插件在 `apply_entry` 里看得到，插件提议它会被当成坏了的提议。新 Tape 的第一条就是它，所以第一个输入在位置 2。（提案）
- **写着什么。** `plugins` 是按顺序的 `{模块, 选项}`，还有 `tools`、`branches`，和 `given`：应用最近一次给的这三样。`given` 单独存，因为列表在运行时会变，要靠它看出应用有没有改配置。它的 `version` 是 2，旧版本的 Shifu 读到会报错。
- **旧的 Tape 上没有。** 重开时要写 `plugins`，从那里起记下来。不写就是 `{:error, :no_plugin_list}`。空的 Tape 不写 `plugins`，就是没有插件。rewind 到更早的位置，路径上没有列表，就用现在的，并写进新的路径。（提案）
- **启动时要读得到 Tape。** 读不到就不知道列表，`start_session` 返回 `{:error, reason}`，最晚等到 `:storage_timeout`，不留下 Session。
- **`tools` 和 `branches` 跟着 `plugins`。** 只写它们不写 `plugins` 是 `{:error, {:needs_plugins, option}}`。三样里有一样和上次不同，就算改了配置。`branches` 现在只检查、存下来。
- **Agent 重启后，** 以 Tape 上的为准，不用启动时的参数。（提案）

## 选项要能存

- **能写的。** 普通数据，和 `&MyApp.key/0` 这样的具名函数。
- **匿名函数、pid 和 `make_ref/0` 给的引用不能写。** 匿名函数重新编译后就失效。写了，启动失败，原因是 `{:unstorable_option, plugin, option}`，说出是哪个插件的哪个选项，不说值。端口也一样。所以 `api_key: fn -> ... end` 要改成具名函数。（提案）
- **密钥只写名字或取它的函数，不写值。** 名字怎么起，见[密钥和变量](secrets.md)。直接写了值，Shifu 认不出来，会存进 Tape，订阅的人也看得到。
- **模块后来改名或删了。** 重开时报错，原因是 `{:not_a_plugin, module}`，应用写一份新的列表就能打开。

## 运行时改

```elixir
:ok = Shifu.add_plugin(agent, {WebSearch, site: "hexdocs.pm"}, before: DefaultLoop)
:ok = Shifu.update_plugin(agent, WebSearch, site: "elixir-lang.org")
:ok = Shifu.remove_plugin(agent, WebSearch)
```

能加、能改、能去掉。（已定）步骤：（提案）

1. 问新插件的 `init`，做启动时的那些检查：重复、重名的工具、缺了的 `required_tools`。不对就报错，什么都不变。
2. 用新的列表，从头重放这条线，得到新的状态。和现在改了配置再重启一样。
3. 在两轮之间写入 `configured`，从下一轮起用新的。
4. 启动它自带的进程。起来之前，用到它的线不提议，也不启动工具。

- **返回什么。** `:ok` 表示新列表已经在 Tape 上。重复、重名的工具、缺 `required_tools`、`init` 出错等，和启动时的原因一样，什么都不变。`:rebuilding`、`:restarted` 和 `{:no_reply, reason}` 表示不知道写没写。
- **一次做一个。** 后面的排队，在那时的列表上做。问 `init` 的时候 Session 照常工作。
- **中途崩溃。** 只会是旧的列表或新的，以 Tape 上的为准：问 `init` 时崩溃，什么都没写；写的时候崩溃，写进去了就是新的。`PluginManager` 重启后先读 Tape。
- **正在跑的调用不受影响。** 去掉的插件，它的工具先跑完，自带的进程再停。（提案）还没启动的调用，工具没了就记 `denied`，原因是 `:not_registered`。
- **改选项时。** 子进程的定义没变的接着跑，变了的结束后重新启动，不等它的工具。
- **`Shifu.Secrets`。** 改选项时，存着读过的值的进程不动。当前 Run 读过密钥时，去掉它或关掉 `redact` 返回 `{:error, :busy}`，过后再试。
- **插件在 Tape 上的内容处坏掉时，** 改不了列表，返回它的 `Shifu.PluginCrash`。关掉 Session，带新的 `plugins` 打开。
- **去掉的插件，状态也没了。** 它写成 `assigned` 的值还在，那是 Tape 上的。
- **只能由应用改。** 模型没有这样的工具。

## 每条线各有一份

- **分支继承开它的那条线现在的列表。** 从更早的位置 fork 也一样，对话是那时的，插件是现在的。继承之后各改各的。（提案）
- **也可以换一套。** `config: "research"` 用起过的名字，`plugins: [...]` 直接传。名字只是简写，fork 时就换成列表，两种写进 Tape 的都是列表。（已定）
- **重启后自己接着跑。** 不用等应用再给一次插件。
- **rewind 时一起退。** 后来加的不再用，后来去掉的加回来，先问它的 `init`。问不出来，rewind 就报错，什么都不变。（已定）
- **自带的进程能共用。** 继承的插件和开它的那条线用同一份进程，没有线在用了才停。分支改了某个插件，只给这一个另开一份。（提案）
- **找得到自己的那份进程。** 工具拿到的 `context.agent` 和带来它的那次 `init` 拿到的一样，所以 `Shifu.Plugin.name/2` 不用知道自己在哪条线上。在哪条线上看 `context.branch`，插件看 `session.branch`。（提案）
- **换了插件的分支，** 状态从头重放。换了别家的模型，它读不了历史里的推理内容，只发文字和工具调用。自带的几个模型按 `:base_url` 认是不是同一家。（提案）
- **改插件带 `branch:`。** 一条线上的改动不动别的线。改主线（或开它的那条线）时，会停掉或重启分支还在共用的进程，就返回 `{:error, :busy}`，分支做完再改。别的改动照常。（提案）
- **哪些算共用。** 模块、别名和选项都和开它的那条线一样，就用它的 `init` 结果和进程，不再问。别的问 `init`，另开进程。改回一样的选项，不会重新共用。（提案）
- **自己那份和共用的怎么分。** 分支里另开的插件，`init` 拿到的 `agent` 只找自己这条线的名字；工具的 `context.agent` 先找自己的，没有再往上找。回调里用 `Shifu.agent(session.id, session.branch)`。（提案）
- **自己的进程不在，就是没有。** 分支自己那份进程的名字，不管是崩了在重启、放弃了、没起来还是 `PluginManager` 在重启，都不往上找；还不知道自己有哪些名字时也不往上找。不然拿到的是别的列表的值，比如父线的密钥。工具后来才起名注册的进程不在其内。（提案）
- **起不来。** 分支还没开就起不来（`init` 出错），开它的调用记 `error`。已经在 Tape 上的分支，重启后一直重问。（提案）

## 改掉的现有规则

| 现在 | 以后 |
| --- | --- |
| 顺序只由应用的配置决定，运行时不变（[plugins.md](plugins.md#问谁按什么顺序)） | 运行时能改，改了写进 Tape |
| 工具启动时读一次，之后不变（[tools.md](tools.md)） | 改插件时会变 |
| 配置里可以放一个取密钥的函数（[tools.md](tools.md)） | 要是具名函数 |
| 不写 `plugins` 等于没有插件 | 用 Tape 上的 |
