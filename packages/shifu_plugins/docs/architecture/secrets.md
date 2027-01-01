# 密钥和变量

应用给密钥和变量各起一个名字，别的插件只写名字，用到时才取值。取值和遮掉密钥，都由一个自带的插件 `Shifu.Plugins.Secrets` 做，内核不认识密钥。工具和模型里怎样用，见[工具](../../../shifu/docs/architecture/tools.md)和[模型](model.md#请求)。

- **密钥。** 保密的值，比如 token。Tape 上只有它的名字。
- **变量。** 不保密的配置，比如用哪个模型。它的值照样写进 Tape。
- **来源。** 值从哪里取：环境变量、vault、配置中心，或应用自己的函数。credential、vault 和环境变量不是三套东西，credential 是名字，另外两个是来源。

## 起名字

名字统一写在 `Shifu.Plugins.Secrets` 的选项里。（已定，[TDR-0005](../tdr/plugins/TDR-0005-redact-until-idle.md)）

```elixir
plugins: [
  {Shifu.Plugins.Secrets,
   variables: %{
     "org" => "acme",
     "model" => {MyApp.Settings, "agent/model"}
   },
   secrets: %{
     "deepseek" => {:env, "DEEPSEEK_API_KEY"},
     "github" => {MyApp.Vault, "kv/agents/github"},
     "slack" => {:env, "SLACK_TOKEN", optional: true}
   }},
  {MyApp.GitHub, org: Shifu.Plugins.Secrets.variable("org"), token: Shifu.Plugins.Secrets.secret("github")},
  {Shifu.Plugins.Model,
   provider: {Shifu.Plugins.Model.OpenAI,
     base_url: "https://api.deepseek.com/v1",
     api_key: Shifu.Plugins.Secrets.secret("deepseek")}},
  {Shifu.Plugins.DefaultLoop, model_params: %{model: Shifu.Plugins.Secrets.variable("model")}}
]
```

- **引用。** `Shifu.Plugins.Secrets.secret/1` 和 `Shifu.Plugins.Secrets.variable/1` 只给出一个带名字的 struct，写进日志和 Tape 都没关系。插件的选项里收到的就是它，所以插件要认得引用。只收普通字符串的插件，变量照旧直接写值。
- **放在第一个。** 和别的去密钥的插件一样，见[问谁，按什么顺序](../../../shifu/docs/architecture/plugins.md#问谁按什么顺序)。
- **一条线上只配一个。** 配两个会带来重名的工具，启动失败。

| 来源 | 写法 | 要知道的 |
| --- | --- | --- |
| 固定的值 | `"acme"` | 只有变量能这样写。会原样存进 Tape |
| 环境变量 | `{:env, "NAME"}` | 整个节点共用。工具启动的命令会继承它 |
| vault、配置中心 | `{模块, 键}` | 模块写 `Shifu.Plugins.Secrets.Source` 这个 behaviour |
| 函数 | `&MyApp.Tokens.slack/0` | 要是具名函数，因为[选项要能存](../../../shifu/docs/architecture/plugin-list.md#选项要能存) |

要声明 `optional` 时，在最后加上 `optional: true`，函数写成 `{&MyApp.Tokens.slack/0, optional: true}`。（已定）函数的回答和 behaviour 的一样。第一个元素是原子的二元组当作 `{模块, 键}`。（已定）

## 来源

```elixir
defmodule MyApp.Vault do
  @behaviour Shifu.Plugins.Secrets.Source

  # {:ok, 值}、{:error, :not_found} 或 {:error, :unavailable}
  @impl true
  def fetch(path), do: MyApp.VaultCache.read(path)
end
```

- **每次用时都调，Shifu 不缓存。** 更新、续期和缓存由来源自己解决。（已定）
- **什么时候换成新值，由来源决定。** 它给什么就用什么，Shifu 不规定生效的时间。（已定）
- **vault 只带接口和一个例子。** 仓库里不放具体服务的适配器。例子带缓存。（已定）
- **在要值的那个调用里跑。** 所以来源慢，只拖住这个调用，停止也照样有效。用时和启动时一样，超过 `:source_timeout` 没有回答就当作连不上，默认 5 秒。（已定）

## 取值

```elixir
run: fn %{"title" => title}, context ->
  with {:ok, org} <- Shifu.Plugins.Secrets.fetch(context, opts[:org]),
       {:ok, token} <- Shifu.Plugins.Secrets.fetch(context, opts[:token]) do
    GitHub.open_issue(org, title, token)
  end
end
```

`fetch` 是普通函数。（已定）它在里面[调用另一个工具](../../../shifu/docs/architecture/tools.md#在工具里再调用工具)：`Shifu.Plugins.Secrets` 带来的内部工具 `read_secret` 或 `read_variable`，等它读完再返回。这次调用不排队，和要它的调用属于同一个 Run，不然要它的工具和 Run 会互相等。（提案）模型看不到这两个工具。

- **`required_tools`。** 要用密钥的插件写上 `"read_secret"`，没配 `Shifu.Plugins.Secrets` 就启动失败。
- **插件自带的进程没有 `context`，** 用 `Shifu.Plugins.Secrets.fetch(thread, ref)`。
- **`init` 里不能取。** 那时这条线还没就绪，会互相等。`apply_entry` 里也不能取，因为状态要能从 Tape 重算，而值随时会变。别的回调不能调自己的 Session，所以也不行。只在工具和自带的进程里取。
- **fork 里取，** 记在工具所在的那条线上。

### 每次读都记在 Tape 上

读取是一次真的调用，经过所有插件，写进 Tape。密钥的结果只写 `[secret:名字]`，变量的结果写当时的值。（已定，[TDR-0004](../tdr/calls/TDR-0004-a-read-is-a-recorded-call.md)）

| 主线的编号 | 写入 |
| --- | --- |
| 6 | `call_requested` `open_issue` |
| 7 | `call_requested` `read_secret`，参数 `%{name: "github"}`，`source` 是 `{:call, {"main", 6}}` |
| 8 | `call_finished` 7，`ok`，`"[secret:github]"` |
| 9 | `call_finished` 6，`ok` |

- **值从来不放进结果。** `read_secret` 经 `Shifu.Plugins.Secrets` 自带的进程把值交给要它的调用，自己只返回占位符。所以这条记录不靠遮，关掉 `redact` 也没有值。
- **不进对话。** 这次调用注明 `message: false`，见[对话](default-loop.md#对话)。自己写的 Loop 要认它，不然会把读取当成一个新的结果。
- **别的插件能管。** 在 `check_entry` 里拒绝或要求等，`fetch` 就返回 `{:error, {:rejected, reason}}` 或 `{:error, {:held, reason}}`，不会一直等。和应用推来的调用一样，被拒绝的不写进 Tape。要拦就拦读取的请求：看到结果时，值已经交出去了，再拒绝也没有用。
- **没取到也记。** 读取记 `error`，内容是 `:not_found` 或 `:unavailable`。
- **停止。** 读到一半停下，读取和要它的调用都记 `cancelled`。
- **读取记完，`fetch` 才返回。** 所以读取的结果排在要它的调用的结果前面。没拿到值就结束的读取，`fetch` 返回 `{:error, :cancelled}`。（已定）
- **调用在读的时候转到后台，** 读取跟着转过去。（已定）

代价：

- 每读一次多两条 Entry，在后台调用里读多三条。模型每次请求都要读 key，所以每次请求也多两条。
- 每次读取要用一个新的 ID，它会一直留在 `ids` 里，见[去重](../../../shifu/docs/architecture/tape.md#去重)。
- 没有 Run 时读，会开一个很短的 `:call` 的 Run，不请求模型。只有插件自带的进程会这样读，读完就又空闲了，它之后写进 Entry 的值不再遮。

## 遮

工具可能把密钥写进自己的结果或报错。`Shifu.Plugins.Secrets` 在写入前把它换成 `[secret:名字]`。

- **读过以后，遮到空闲为止。** Run 1 读的，Run 2、Run 3 里也遮，不然 `curl -v` 把它打印出来就会写进 Tape，也发给模型。后台调用读过的，遮到它有结局为止，哪怕已经空闲。（已定，[TDR-0005](../tdr/plugins/TDR-0005-redact-until-idle.md)）从 `run_started` 的 [`fresh`](../../../shifu/docs/architecture/runs.md#开始和结束) 看得出是不是空闲过。（提案）
- **没读过密钥时，不花时间。** 每条线各算各的。（已定）
- **可以关。** `redact: false` 只读不遮，默认开着。（已定）中途关掉，之前读过的仍然遮到原定的时候，之后读的不遮。（已定）所以关着时，读过密钥之后写条目也要问保管值的进程，它不在就写不成。
- **`revise_entry` 最后把关，`prepare_entry` 也遮一遍。** 只在 `revise_entry` 里改模型的回答，会被拒绝，原因是 `{:changed_after, Shifu.Plugins.Model}`，见[回答](model.md#回答)。两遍都遮，别的插件也看不到密钥。
- **遮哪些。** 输入、参数、结果、`custom_recorded`、`assigns_changed` 的内容，和每种 Entry 的 `meta`。只有 `read_secret` 和 `read_variable` 自己的参数不动，不然名字里正好有很短的密钥时，就取不到值了。（已定）
- **转义后的样子也认。** 打印、JSON 和网址里的都认。（已定）几个值重叠时整段一起换掉，用其中最长那个的名字。（已定）
- **看哪些地方。** 字符串、map 的键和值、列表、元组和 struct 的字段。iodata 拆成几段的、charlist 里的认不出。（已定）
- **太短的照样遮，同时警告。** 少于 8 个字节就在日志里警告，只写名字，不写值。启动检查时警告，跑的时候换成了短的，读到时也警告。（已定）代价是误伤普通文字：密钥是 `1234`，空闲之前所有的 1234 都会变成占位符。

### 值留在哪里

`Shifu.Plugins.Secrets` 自带一个进程，留着读过的密钥，只用来遮，不会再拿给别人用。空闲就丢掉。（已定）`redact: false` 时交出去就丢掉。

- **怎么知道该丢了。** 有值要留时，这个进程另起一个小进程订阅 Session，收到空闲的通知或后台调用有结局就丢。没有值要留时停掉它，所以之后什么都不发给它。回调只看 `session.private` 里记的读取，没读过密钥就不问这个进程。（已定）
- **中途换了密钥，新旧两个值都遮。**
- **先登记，再交给工具。** 所以工具拿到值时，它已经遮得住。
- **改了 `Shifu.Plugins.Secrets` 的选项，** 留着的值要交给新的一份，接着遮。（已定）
- **藏好自己的状态。** 用 `format_status/1` 和 `Process.flag(:sensitive, true)`，崩溃日志和 crash dump 里看不到值。
- **进程不在，** 读过或要过密钥之后，到空闲为止都写不进 Entry，按[插件坏了](../../../shifu/docs/architecture/plugins.md#插件坏了)处理，不会放行没遮的：`Shifu.Plugins.Secrets` 标着 `:fail_run`，所以试 5 次后 Run 失败。没要过密钥就不问它，照常。这时要读密钥的工具也等着，直到进程回来，或 Run 失败。Session 已经关闭的，收到 `{:error, :cancelled}`。关闭时它先停了的话，内核不再写任何 Entry，见[关闭](../../../shifu/docs/architecture/processes.md#关闭)。（已定）
- **重启以后不再取。** 进程崩溃，或 `Thread` 重启，留着的值就丢了，之前读过的不再遮，除非又有工具读它。（已定）这是 `Shifu.Plugins.Secrets` 自己的做法，内核不管。比如工具取了 `DB_PASSWORD`，写进 `.env`，这时节点重启。重启后工具读 `.env`，密码原样写进 Tape，也发给模型。怕这样的，不要让工具把密钥写进文件，或写插件拦住读这些文件。

### 遮不到的

| 从哪里露出 | 怎么办 |
| --- | --- |
| 日志里异常的说明 | 日志不经过插件。不要把密钥写进异常 |
| `emit` 的流式输出 | 也不经过插件。工具发之前自己调 `Shifu.Plugins.Secrets.redact(context, piece)`，被拆在两段里的仍认不出。`Shifu.Plugins.Bash` 不调，原样发 |
| 编码过的，比如 base64；拆开的；只露出一部分的 | 认不出 |
| 空闲以后再露出来的，和没读过的 | 认不出。比如上次写进文件、这次才读出来的，或用户自己贴进来的 |
| ID、名称和停止的 `meta` | 插件不能改 |
| 插件列表 | 由内核直接写，不经过插件。直接写了值就会存进 Tape |
| Finch 的 telemetry | 请求头里有 key，应用记录时要自己去掉 |

### 能跑命令的工具

模型可以让命令先编码再打印，所以遮不住。

- **启动命令时去掉环境变量。** `System.cmd("bash", args, env: Shifu.Plugins.Secrets.hidden_env(context))`，用 `{:env, name}` 起过名字的密钥都不带过去。（已定）
- **还不够。** 同一个系统用户的命令，能从 `/proc` 读到节点启动时的环境变量。真要挡住，命令要放进沙箱，或换一个系统用户跑。

### 不让模型填占位符

不做“模型在参数里写 `[secret:github]`，Shifu 换成真值”，因为那样模型能把密钥发到任何地方。要让模型在几个账号里挑，就给工具加一个参数，由工具对应到密钥。

## 启动和取不到

启动时，`init` 把每个来源都调一遍，只看有没有，不留值。缺了就启动失败，声明了 `optional` 的除外。（已定）

| 发生什么 | 怎样 |
| --- | --- |
| 启动时，来源说没有 | 启动失败，原因里写名字 |
| 启动时，来源暂时连不上，或超过 `:source_timeout` 没有回答，默认 5 秒 | 照常启动，在日志里警告。几个来源同时问，免得超过 `init_timeout`（已定） |
| 取到空字符串 | 没法遮，当作没有（已定） |
| 用时没有 | `{:error, {:secret_not_found, "slack"}}`，由工具决定怎么办。变量是 `:variable_not_found` |
| 用时连不上 | `{:error, {:secret_unavailable, "github"}}`，不带来源返回的内容。变量是 `:variable_unavailable` |
| 来源抛异常，或返回不认识的东西 | 当作连不上。日志里写名字和错误的类型，比如 `RuntimeError`，不写异常的说明，因为里面可能有密钥。Tape 上只写名字（已定） |
| 启动时，来源的函数或模块不存在 | 启动失败，原因里写名字和 `UndefinedFunctionError`。重试也不会好（已定） |
| 用了没起过的名字 | `{:error, {:unknown_secret, "githbu"}}`。变量是 `:unknown_variable`。启动时查不出来，因为插件看不到别的插件的选项 |
| 没配 `Shifu.Plugins.Secrets` | 有 `required_tools` 就启动失败，没有就在用时返回 `{:error, :not_configured}` |

模型要的值取不到时，`model` 调用的回答按下表。`reason` 是上表里的错误。（已定）

| 发生什么 | 回答 |
| --- | --- |
| 来源说没有、名字没起过、没配 `Shifu.Plugins.Secrets`、插件拒绝或要求等读取 | `{:no_retry, reason}`，不重试 |
| 暂时连不上 | `reason`，照常[重试](model.md#失败和重试) |
| 声明了 `optional`，来源说没有 | 不带它发：key、那个请求头，或 `model_params` 里的那一项 |

## 存进 Tape 的插件列表

[插件列表](../../../shifu/docs/architecture/plugin-list.md)连同选项一起存。引用和来源都是普通数据，所以 Tape 上看得到密钥的名字、环境变量名和 vault 的键，看不到值。重启后照着列表恢复，值重新去取。

- **运行时加名字。** `Shifu.update_plugin` 会问 `init`，所以新名字当场就查，缺了就报错，什么都不变。
- **去掉 `Shifu.Plugins.Secrets`。** 还有插件在 `required_tools` 里要它的工具，就不能去掉。没有的话，和别的插件一样，[空闲时才能去掉](../../../shifu/docs/architecture/plugin-list.md#运行时改)，那时已经没有值要遮。
- **直接写进选项的密钥，Shifu 认不出来。** `Shifu.Plugins.Model` 拒绝直接写的 `api_key`，也拒绝直接写在 `authorization`、`x-api-key` 这类请求头里的值，见[请求](model.md#请求)。别的地方认不出来。
- **rewind 退列表，不退值。** 名字和来源跟着退，加回来的先问 `init`。值仍然用时现取。

## 和 `assigns` 怎么分

| | 变量 | 密钥 | `assigns` |
| --- | --- | --- | --- |
| 放什么 | 不保密的配置 | 保密的值 | 跑的过程中的状态 |
| 在哪里改 | 来源那边 | 来源那边 | 应用、插件和工具，经过 Tape |
| 什么时候取值 | 每次用时 | 每次用时 | 从 Tape 算出来 |
| Tape 上 | 读取的结果里有值 | 只有名字 | 有值 |
| rewind | 不退 | 不退 | 一起退 |

变量和密钥这样配对，和 GitHub Actions 的 `vars` 与 `secrets` 一样。不一样的是没有字符串模板，要拼就在代码里拼。

## 第一版不做

- 一个密钥带几个值，比如一对 AWS key。
- 现成的“哪个插件能取哪些”的设置。要限制就写插件在 `check_entry` 里拒绝。
- fork 时只换几个变量。要换就给 fork 一份改过的插件列表。

[`Redactor`](../../../../examples/plugins/redactor.ex) 留着，给自己有一份密钥清单、或要按规则去掉内容的应用。来源带缓存的例子见 [`Vault`](../../../../examples/plugins/vault.ex)。
