---
id: TDR-0037
title: 每组选项都有 schema，用 NimbleOptions 检查
status: accepted
date: 2027-01-02
summary: 公开函数、插件和适配器的每组选项都写成 NimbleOptions 的 schema，类型、默认值和必填写在一处。报错只说是哪个选项，不带值。
---

## Context

选项有三种查法：`Keyword.validate!/2` 只管名字和默认值，类型另外手写判断，有的干脆不查。同一个选项的规则散在几处，漏查的要到用的时候才出错。报错里也常带着整份选项，里面可能有密钥。

## Options

1. **[NimbleOptions](https://github.com/dashbitco/nimble_options)。** 名字、类型、默认值和必填写在一份 schema 里。`redact: true` 让报错不带值。代价是内核多一个运行时的依赖，它自己没有别的依赖。Req 也要用它，所以自带的插件本来就有。
2. **自己写一个检查的模块。** 没有依赖，但类型要一个个自己写。
3. **JSV，检查工具参数的那个。** 已经有了，但 JSON Schema 说不了函数、模块和元组。

## Decision

选 1，2027-01-02 确定。公开函数、`use Shifu.Plugin`、自带的适配器、自带的插件和示例，都这样写。

## Consequences

- 两个包各有一个内部的 `Options`，给每个选项加上 `redact: true`，报错是 `ArgumentError`，只留文字。写成默认，就不会有哪个选项忘了。示例直接用 NimbleOptions。
- `start_session` 里值不对，仍然是 `{:error, {:invalid_option, option}}`，因为值可能来自配置，应用能处理。缺了必填的、写了没有的，是代码写错了，直接抛。
- 不认识的选项一律报错。包着别的适配器的适配器，只能把对方认识的选项传过去。
- 选项之间的规则 schema 写不了，比如 fork 的 `:config` 和 `:plugins` 只能给一个，仍然手写。
- 传给 Req 的选项由 Req 检查。
- 应用自己的插件不必跟着用。
