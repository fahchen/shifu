# 模型

默认 Loop 只知道有一个叫 `model` 的工具。`Shifu.Plugins.Model` 是 Shifu 自带的插件，带来这个工具，和 `Shifu.Plugins.DefaultLoop` 并列配置。它只是一个普通的插件，内核不认识它，应用可以换成自己的。

```elixir
plugins: [
  MyApp.Files,
  {Shifu.Plugins.Model,
   provider: {Shifu.Plugins.Model.OpenAI, base_url: "http://localhost:11434/v1"},
   system: "You review Elixir code."},
  {Shifu.Plugins.DefaultLoop, model_params: %{model: "qwen3"}}
]
```

`:request_timeout` 是一个请求最多花多少毫秒，按每一次尝试算，默认不限，因为 Provider 会发现服务不出声。不叫 `:timeout`，因为那是内核给每个插件的选项。选项写错，`init` 崩溃，Session 启动失败。

HTTP 用 Req。自带三个 Provider：`Shifu.Plugins.Model.OpenAI` 接 OpenAI Chat Completions 兼容接口，`Shifu.Plugins.Model.OpenAI.Responses` 接 OpenAI Responses API，`Shifu.Plugins.Model.Anthropic` 接 Anthropic Messages API。历史上的先接兼容接口决定见 [TDR-0003](../tdr/loop/TDR-0003-openai-compatible-first.md)。下面标（已定）的，最早的随 [#10](https://github.com/fahchen/shifu/pull/10) 定下，后来的随各自的 PR 定下。有一套连真实服务的测试，三种接口都能跑，默认不跑，见 [README](../../README.md#test-against-a-real-model)。OpenAI 和 Anthropic 自己的服务还没有试过，见 [TDR-0003](../tdr/loop/TDR-0003-openai-compatible-first.md#后续实现)。

## 分成三层

| 层 | 做什么 |
| --- | --- |
| `Shifu.Plugins.Model` | 对每种服务都一样的事：从 Session 取对话和工具，做成一个请求 |
| `Shifu.Plugins.Model.Provider` | 一种服务的 behaviour，两个回调：`init` 检查选项，`request` 发请求并等到完整的回答 |
| `Shifu.Plugins.Model.OpenAI` | 接 OpenAI Chat Completions 兼容接口，比如 Ollama、llama.cpp、vLLM 和 DeepSeek |
| `Shifu.Plugins.Model.OpenAI.Responses` | 接 OpenAI Responses API，以 Tape 中的对话重放请求，不依赖服务端保存状态 |
| `Shifu.Plugins.Model.Anthropic` | 接 Anthropic Messages API |

换一种服务，只写一个 Provider。

## 请求

- **参数原样发出。** `Shifu.Plugins.DefaultLoop` 的 `:model_params` 里写什么，每个请求就发什么，比如 `model` 和 `temperature`。Loop 只看它是不是 map，不看里面。它在 Loop 启动时定下，整个 Session 都不变。它作为调用的参数写进 Tape，所以里面不能直接放密钥。密钥放在带来 `model` 工具的插件的选项里，写成引用或具名函数，因为[选项也要存](../../../shifu/docs/architecture/plugin-list.md#选项要能存)。
- **参数里可以写引用。** map 和列表里任意深处的[引用](secrets.md)，在每次请求时取值再发出。Tape 上的参数还是引用，值在读取的结果里。
- **来源。** `source` 是 `"user"` 的输入照原样发。别的带上来源，比如“来自 sensor：温度 62 度”。（提案）
- **迟到的后台结果写成一条用户消息。** 那个调用已经有了“在后台运行”的结果，不能再有第二个。插件自己发起的调用也这样写。（已定）
- **密钥只能是函数或引用。** 直接写密钥，启动失败，因为进程崩溃时选项会出现在日志里。服务返回的错误里带着密钥的话，会先去掉，原文、打印出来的样子、JSON 和 URL 里的写法都去掉。错误正文最多留 8,000 字节。（已定）
- **引用由 `Shifu.Plugins.Model` 换成函数。** `api_key` 和 `headers` 里某个头的值都能写引用，每次请求时取值，读取记在这次 `model` 调用名下。自己写的 Provider 不用改。它的 `init` 在启动时调一次，这时还没有值；选项里有引用的，每次请求再调一次。有引用的 `Shifu.Plugins.Model` 要 `read_secret` 或 `read_variable`，没配 `Shifu.Plugins.Secrets` 就启动失败。（已定）
- **请求头的值原样发出。** `{"authorization", Shifu.Plugins.Secrets.secret("x")}` 的密钥里要自己带上 `"Bearer "`。
- **这些请求头不能直接写值。** `authorization`、`x-api-key`、`api-key`、`x-goog-api-key`、`proxy-authorization` 和 `cookie`，不分大小写。直接写了，启动失败，报错里只有头的名字。别的头照样能直接写，整个 `headers` 写成一个函数也照样。（已定）
- **取不到时。** 见[启动和取不到](secrets.md#启动和取不到)。

## message

`message` 是发给模型的对话里的一条，由 `Shifu.Plugins.Model.Conversation` 从 `assigns.messages` 整理出来。（已定，[TDR-0029](../../../shifu/docs/tdr/calls/TDR-0029-one-model-request-per-run.md)）有三种：

```elixir
{:user, "修好登录测试"}                               # 外面来的输入
{:assistant, answer, ["A 的内容", "B 的内容"]}        # 模型的一次回答，和它要的工具的结果
{:note, "Result of run_tests: 2 failed"}              # 接不到回答后面的结果，比如后台的晚到了
```

- **回答和工具结果放在一起。** 两样必须成对发，少一个结果，服务就报错。（已定）
- **发送前由 Provider 拆开。** 一条 `:assistant` 发给 Chat Completions 是一条回答加上每个结果各一条，发给 Anthropic 是两条，发给 Responses 是每个调用和每个结果各一项。（已定）
- **和 Entry 不一样。** Entry 是流水账，发生什么记什么，不会改。message 是每次请求前整理出来的：几条 Entry 合成一条，Run 的开始和结束不放进去。

## 失败和重试

- **次数写在 `Shifu.Plugins.Model` 的选项里，** `max_retries: 3`、`retry_delay: 2_000`、`max_retry_delay: 60_000`，由它的 `Plugin` 去做，和别的工具一样。（已定，[TDR-0031](../../../shifu/docs/tdr/calls/TDR-0031-retry-by-kind.md)）默认失败后再试 3 次，加上第一次一共 4 次，分别等 2、4、8 秒。（已定）次数调大以后，每次最多等 60 秒。（提案）
- **Req 自己的重试关掉了，** 不然片段会重复。（已定）
- **由 Provider 说明重试有没有用。** 只有它知道错误是什么意思。原因写成 `{:no_retry, 原因}`，表示同样的请求还会失败；写成 `{:retry_after, 毫秒, 原因}`，表示服务要求先等，超过 `max_retry_delay` 就不再试。别的原因照常重试。（已定）三种协议用同一套规则：
  - **不重试：** 300 到 499 的状态码，密钥不能用，额度用完（也用 429，但等多久都没用），以及回答到一半时服务说请求本身有错。
  - **重试：** 408、409、425、429、500 以上，超时、断线和不完整的回答。
  - **服务自己说的优先：** 响应头 `x-should-retry` 盖过状态码，`retry-after-ms` 和 `retry-after` 说明等多久。
- **请求时 Run 崩溃或节点重启，** 接着跑时重新发，还是同一个调用，不算进次数。（提案）
- **都失败了，** 这次请求记 `error`，Run 记 `:failed`，见[失败之后](default-loop.md#失败之后)。（已定）

## 回答

- **边生成边显示。** 回答的片段用 `emit` 发出，见[流式输出](../../../shifu/docs/architecture/tools.md#流式输出)。
- **不完整的回答算失败。** 断掉的、工具调用读不出来的、两个调用同一个 ID 的，整条回答作废，再请求一次。（已定）服务自己说中断了的也一样：`finish_reason` 是 vLLM 的 `abort` 和 `error`，或 DeepSeek 的 `insufficient_system_resource` 和 `aborted`。只是文字到了长度上限的，照样留下。
- **停止就断开连接。** 服务不会接着生成没人看的回答。（已定）
- **并发。** 同一个服务默认最多同时 50 个请求，超过就排队。代理、证书和超时都通过 `:req_options` 传给 Req。（已定）
- **原样发回。** Responses 和 Anthropic 的回答里，除了文字和工具调用，还有加密或签名的推理内容，下次请求要带上。Provider 把服务发来的每一项原样存在回答的 `:native` 里，回答没被改过就原样发回。别家的服务读不了，换了服务就只发文字和工具调用。
- **回答被插件改过，`:native` 就整份去掉。** 不写进 Tape，也不发回。因为里面有同样的文字，而加密的推理内容可能也提到了插件去掉的东西，读不了也改不了。[Anthropic 的文档](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking/change-tools-or-instructions#remove-sensitive-content)也要求把它删掉。代价是模型丢了这条回答的推理，只改工具名字也一样。（已定）
  - **怎么算改过。** `:text`、`:tools`、`:reasoning` 或 `:native` 本身和 Provider 给出时不一样，用一个 hash 比较。
  - **谁来去掉。** `Shifu.Plugins.Model` 的 `revise_entry`。排在它前面的插件如果只在 `revise_entry` 里改回答，就改得太晚，这条回答会被拒绝，原因是 `{:changed_after, Shifu.Plugins.Model}`。这时把 `Shifu.Plugins.Model` 排到第一个。`prepare_entry` 里也改的，比如 [`Redactor`](../../../../examples/plugins/redactor.ex)，排在哪都行。
  - **插件要自己看的。** `:reasoning` 是另一个字段，会留在 Tape 上。Chat Completions 没有 `:native`，它的推理内容在 `:extra` 里，会写进 Tape，也会发回。
- **压缩之后。** 摘要换掉了旧消息，在那之前要来的回答如果还留着，它们的推理就对不上前文了。[Anthropic 的新模型](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking/prefix-checks#outcomes)会因此返回 400，所以 `Shifu.Plugins.Model.Anthropic` 发回这些回答时不带推理，别的都照原样。Tape 上的不变。OpenAI 的服务会自己丢掉这样的推理，不报错，所以 Responses 照旧发。（已定）
