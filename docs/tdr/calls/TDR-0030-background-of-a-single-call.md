---
id: TDR-0030
title: 单个调用用自己的 background 指定后台，内核在写入前补全
status: accepted
date: 2026-12-27
summary: call_requested 多一个字段 background。不写就照工具的默认，由内核在问插件之前补成 true 或 false。插件和应用直接写，模型用工具自己的参数选，由带来工具的插件转过去。Tape 的版本仍是 1。
---

## Context

同一个工具，这次可能要等结果，下次不想等：`bash` 跑 `ls` 要等，跑开发服务器不能等。原来只有工具能写 `background: true`，要两种就得带两个工具。单个调用也能指定，盖过工具的默认，2026-12-25 已定，见 [TDR-0002](../architecture/TDR-0002-strict-only-where-data-would-be-wrong.md)。写在哪里、模型怎样选，还没定。

## Options

**写在哪里**

1. **调用自己的字段，`background`。** 内核、插件和 Tape 上看到的是同一个东西，插件能改能拒绝。代价是 `call_requested` 多一个键，旧 Tape 上没有。
2. **写在 `meta` 里。** 结构不变。但内核从不读 `meta`，它是给插件和应用的。开了这个口子，写错的键也没人发现。
3. **工具的 `background` 可以是一个函数，看参数决定。** Tape 完全不用动。但只有写工具的人能决定，插件和应用只能靠塞参数。

**模型怎样选**

1. **工具自己带一个参数，由带来工具的插件在 `prepare_entry` 里转成 `background`。** 不用新的接口，模型看到的说明由写工具的人写。代价是每个工具要自己写几行。
2. **每个工具都自动多一个参数。** 省事。但会混进工具的参数，不收多余参数的 schema 会冲突，不该在后台跑的工具也会被这样要求。

## Decision

都选 1。能指定是 2026-12-25 确定的，写法是实现时定的。

- 不写就是 `nil`，内核在问插件之前按工具的默认补成 `true` 或 `false`。所以插件不用再去查工具，Tape 上也总是明确的。
- 是 `true` 时，内核照旧在同一组里写 `call_deferred`。之后和别的后台调用没有区别。
- 插件能在 `prepare_entry` 和 `revise_entry` 里改它，在 `check_entry` 里拒绝。工具没有单独的“不许后台”开关。
- 默认 Loop 拒绝在后台的模型请求，不然它会一直发新的。
- Tape 的版本不变。调用在不在后台，仍然只看 `call_deferred`，重放时不读 `background`。所以旧 Tape 照样能读，旧代码读新 Tape，算出来的 Session 也一样。

规则见[前台和后台](../../architecture/calls.md#前台和后台)。

## Consequences

- 看 `call_requested` 的插件，读旧 Tape 时要用 `data[:background]`，和以前加 `meta` 时一样。
- 一启动就在后台的调用，插件只在 `call_requested` 上看得到，`call_deferred` 不另外问，和工具写 `background: true` 时一样。
- 以前在 `Shifu.Plugin.call` 里写 `background: true`，会进 `meta`，没有作用。现在有用了。
