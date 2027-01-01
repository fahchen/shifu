# 默认 Loop

`Shifu.Plugins.DefaultLoop` 是普通插件，应用可以换掉。（已定，[TDR-0001](../../../shifu/docs/tdr/architecture/TDR-0001-kernel-loop-application.md)）下面都是它的做法，不是内核规则。

## 下一步做什么

有 Run 时被问到，按顺序做第一件符合的事：

1. 模型的回答里有还没创建的工具调用：创建它们。
2. 还有前台调用没结束：等。算出来是 [`unknown`](../../../shifu/docs/architecture/calls.md#没有结局的) 的，算结束了。
3. 这个 Run 的 `kind` 是 `:model`，还没请求过模型，而且有模型没看过的内容：请求模型。
4. 这个 Run 的模型请求失败了：回答 `{:fail, reason}`，Run 记 `:failed`。
5. 都没有：放过，Run 正常结束，不等后台调用。

没有 Run 时，有[该告诉模型的](../../../shifu/docs/architecture/runs.md#谁要的结果就告诉谁)结局或输入它还没看过，就回答 `:run`，开下一个请求模型的 Run。否则放过。

一个 Run 只请求一次模型，是已定的规则。这里怎样分成几步、`:run` 和 `{:fail, reason}` 这两种回答，是（提案）。

一次成功的模型请求，看过它的意图之前的全部内容。（已定，[TDR-0001](../tdr/loop/TDR-0001-ask-when-something-is-unseen.md)）

- **一次一个请求。** 所以模型请求不能转到后台，background Run 也不请求模型。（已定）
- **意图里只存模型和参数。** 不存整份内容。请求模型的工具按写下意图那一刻的 Session 生成内容。默认看不到当时发出的原文，要审计的应用可以自己在参数里多存。（已定）
- **不因为它们开 Run 的。** 应用自己要的调用，注明 `wake: false` 的，被单独停掉的后台调用，[断在重启时的后台调用](../../../shifu/docs/architecture/runs.md#谁要的结果就告诉谁)，和停止 Run 时结束的前台调用。它们留在对话里，下次请求时一起带上。（已定）

## 请求模型的工具

请求模型就是调用一个叫 `model` 的工具。默认 Loop 不带它，只用 `required_tools` 说明离不开它。它由一个插件带来，通常是 `Shifu.Plugins.Model`，见[模型](model.md)。没有插件带来，启动失败。（已定）

- **自己写的，** 要写 `internal: true`，`output_schema` 用 `DefaultLoop.answer_schema()`。不合格的回答就算一次失败的请求。（已定）
- **回答可以缺 `text` 或 `tools`，** 当作没有。（已定）Loop 在写入前补上 `nil` 和 `[]`，所以从 Tape 上读到的两个都有。
- **Loop 读不懂的回答，** 比如只有一段文字、键是字符串、工具名不是字符串，也算一次失败的请求。（已定）
- **模型只能要求 `session.tools` 里的工具。** 要求别的就拒绝，原因是 `:unknown_tool`。只有 Loop 知道哪些调用是模型要的，所以换掉它的人要自己做这个检查。（已定）

## 失败之后

（已定，[TDR-0031](../../../shifu/docs/tdr/calls/TDR-0031-retry-by-kind.md)）

- **模型请求的重试不归 Loop。** 由 `Shifu.Plugins.Model` 写次数，它的 `Plugin` 去做，见[失败和重试](model.md#失败和重试)。Loop 看到的已经是最后的结局。
- **还是失败，这个 Run 就记 `:failed`，** 不自动开下一个。应用推来新的输入，或用 `append` 写一条 `DefaultLoop.retry_model/0`，就再请求。（提案）被停掉的不算失败。
- **工具的每个结局都交给模型，由它决定要不要再试。** 崩溃、超时和 `unknown` 会附一句说明：可能已经做了一部分，先看看再决定。说明放在工具消息的 `note` 里。（已定）
- **总是失败的调用。** 同一个工具、同样的参数，连续失败 3 次后，再要求就拒绝，并告诉模型原因。模型要求的调用有一次成功，或来了新的输入，就重新数。`unknown` 和被插件拒绝的结果也算失败。所以模型每次重试前都先成功地看一眼，就永远不会被拒绝；工具做成了、但结果总被拒绝，也会数到 3 次。原因是 `{:keeps_failing, times}`，次数可配。（已定）
- **不限制连着开几个 Run。** 要限制就用插件，比如 [`Budget`](../../../../examples/plugins/budget.ex)。（已定）没有带这样的插件时，模型一直要求被拒绝的东西，每次请求都要花钱。
- **想让人先看，再接着跑。** 在默认 Loop 前面放一个插件，没有 Run 时看到 `unknown` 就回答 `{:wait, :unknown_outcome}`，比如 [`KeepUnclear`](../../../../examples/plugins/keep_unclear.ex)。它不开下一个 Run，直到用户说话。（提案）

## 对话

- **放在 `assigns.messages`。** 第一条 Entry 之前它是 `nil`。别的插件能读。工具消息存数据，由请求模型的工具写成文字，见 [message](model.md#message)。（已定）
- **结论放在 `assigns.conclusion`。** 模型的最后一条回答，[fork 空闲时](../../../shifu/docs/architecture/forks.md#带回结论)带回去。（提案）
- **转到后台的调用有两条消息。** 先是 `call_deferred` 里的说明，比如“测试在后台运行”，结局回来后再加一条，那时可能已经是另一个 Run。模型要求每个工具调用后面紧跟一个结果，所以要先有说明。（已定）
- **应用写错的 `compacted`。** 格式不对就拒绝，把原因回给应用，不写进 Tape。由默认 Loop 的 `check_entry` 来查，只查应用写的。插件附加的写错了只警告，因为拒绝它会连原来那条一起拒绝。（已定）
- **Run 崩溃后接着跑，** 还没创建的调用照样创建。来源没变，所以之前的批准仍然有效。（提案）
- **Run 停止、失败或 `:crashed` 时还没创建的调用。** 不再创建，在对话里各留一条 `cancelled`，说明没有启动过，因为模型要求每个工具调用都有结果。（已定）
- **开始新的对话。** 应用用 `Shifu.assign(session, :messages, [])` 清空，要等空闲。工具还在跑时清空，它的结果在对话里就找不到对应的要求，模型会拒收。（已定）
- **结果不进对话。** 调用注明 `message: false`，结果不放进对话，也不触发模型请求。模型自己要求的调用仍保留结果，因为它要看到结果。（已定，[#16](https://github.com/fahchen/shifu/pull/16)）

## 压缩对话

由单独的插件决定，由 Loop 执行，内核不参与。（已定，[TDR-0002](../tdr/loop/TDR-0002-compaction-plugin-decides-loop-replaces.md)）插件的例子是 [`Compaction`](../../../../examples/plugins/compaction.ex)。

```text
Compaction   太长了 → 叫 LLM 写摘要 → 写一条 compacted
默认 Loop     看到 compacted → 把旧消息换成摘要
内核          照常写 Tape，不知道这是压缩
```

- **插件决定什么时候压缩、留最近几条、用哪个模型写摘要。** 写好后写一条叫 `compacted` 的 `custom_recorded`，带 `upto` 和 `summary`。应用也能自己写。（已定）
- **默认 Loop 应用它时，把 `upto` 及以前可替换的消息换成摘要。** 模型请求里的摘要总排第一；原来的内容都在 Tape 上。（已定）
- **留下什么。** 模型还没看过的都留下。一条回答和它那些工具的结果不拆开，不然模型会拒收，所以 `upto` 以前的也可能留下：有的结果在 `upto` 之后，或有的工具还在后台跑。`DefaultLoop.split_messages/2` 能算出换掉哪些。没有可换的，就什么都不变。（已定，[#16](https://github.com/fahchen/shifu/pull/16)）
- **不要用 `assign` 换掉整个对话来压缩。** 写摘要时写下的消息会被盖掉。
