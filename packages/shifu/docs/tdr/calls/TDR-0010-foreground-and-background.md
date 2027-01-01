---
id: TDR-0010
title: 调用分前台和后台，后台的单独停
status: accepted
date: 2026-12-23
summary: 前台调用属于当前的 Run，停止 Run 时取消。后台调用属于常驻的 background Run，停止 Run 不影响它，要单独停。两边随时可以互相转，任务不重启。单个调用用 background 指定一启动就在后台，不写就照工具的默认。
---

## Context

开发服务器、完整的测试这类任务，比一个 Run 活得久。用户停止 Run，多半是不想让模型接着做，不是要停掉服务器。最初的规则是停止时取消所有没结束的工具。

同一个工具，这次可能要等结果，下次不想等：`bash` 跑 `ls` 要等，跑开发服务器不能等。

## Options

**停止 Run 时**

1. **分前台和后台，后台的单独停，两边能互相转。** 代价是停止 Run 之后，可能还有任务在跑。
2. **停止时全部取消。** 最好懂。但开发服务器会跟着停。
3. **启动时就定死在前台还是后台。** 少一种 Entry。但用户没法在等得太久时“放到后台”。

**单个调用怎样指定后台**

1. **调用自己的字段，`background`。** 内核、插件和 Tape 上看到的是同一个东西，插件能改能拒绝。代价是 `call_requested` 多一个键。
2. **写在 `meta` 里。** 结构不变。但内核从不读 `meta`，它是给插件和应用的。开了这个口子，写错的键也没人发现。
3. **工具的 `background` 可以是一个函数，看参数决定。** Tape 完全不用动。但只有写工具的人能决定，插件和应用只能靠塞参数。

**模型怎样选后台**

1. **工具自己带一个参数，由带来工具的插件在 `prepare_entry` 里转成 `background`。** 不用新的接口，模型看到的说明由写工具的人写。代价是每个工具要自己写几行。
2. **每个工具都自动多一个参数。** 省事。但会混进工具的参数，不收多余参数的 schema 会冲突，不该在后台跑的工具也会被这样要求。

## Decision

都选 1，2026-12-23 确定。

- 后台调用属于 background Run，2026-12-31 确定，见 [TDR-0033](TDR-0033-every-task-belongs-to-a-run.md)。
- 转到后台写一条 `call_deferred`。插件、应用都能要求转。
- 也能转回前台，意思是当前的 Run 等它。没有 Run 时，开一个只等它的 Run。2026-12-31 确定，见 [TDR-0029](TDR-0029-one-model-request-per-run.md)。
- 转到后台和停止 Run 同时发生，以 Tape 上先写的为准。
- 任何调用都能注明 `wake: false`，跑完不叫模型。没注明的，模型要的才叫，应用要的只通知应用，见 [TDR-0030](TDR-0030-one-way-in.md)。这个标记曾建议去掉，为了扩展性留下。
- 单个调用也能指定一启动就在后台，2026-12-25 确定：
  - 不写就是 `nil`，内核在问插件之前按工具的默认补成 `true` 或 `false`。所以插件不用再去查工具，Tape 上也总是明确的。
  - 是 `true` 时，内核照旧在同一组里写 `call_deferred`。之后和别的后台调用没有区别。
  - 插件能在 `prepare_entry` 和 `revise_entry` 里改它，在 `check_entry` 里拒绝。工具没有单独的“不许后台”开关。
  - 默认 Loop 拒绝在后台的模型请求，不然它会一直发新的。
  - 调用在不在后台，只看 `call_deferred` 和 `call_awaited`，重放时不读 `background`。

规则见[前台和后台](../../architecture/calls.md#前台和后台)。

## Consequences

- 一启动就在后台的调用，插件只在 `call_requested` 上看得到，`call_deferred` 不另外问。
- 后台调用在停止之后跑完，默认 Loop 会为它开始新的 Run，见 [TDR-0001](../../../../shifu_plugins/docs/tdr/loop/TDR-0001-ask-when-something-is-unseen.md)。
- 注明 `wake: false` 的任务意外退出时，模型不会马上知道。
- 后台调用活过要它的 Run，活不过插件、background Run 和 `Thread` 的崩溃，也活不过节点的重启，见 [TDR-0026](../architecture/TDR-0026-one-thread-per-line.md)。
