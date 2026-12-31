---
id: TDR-0004
title: 只用 Entry 一个词，写入前后是同一个结构
status: accepted
date: 2026-12-23
summary: 不再分 Event、Draft 和 Entry。只有 Entry，number 和 written_at 在写入前是 nil，由内核填。有编号的才是事实。
---

## Context

最初的设计里，插件产生 Event，提交后成为 Entry。两个词指同一件事的两个阶段，字段几乎一样。写插件的人要在两种结构之间转换，文档里也要解释区别。

## Options

1. **只有 Entry。** 一个词，一个结构。代价是要看 `number` 才知道写没写入。
2. **Event 和 Entry。** 类型上分得清。但每个回调都要说明拿到的是哪一种。
3. **给没写入的另起名字，比如 Draft。** 和 2 一样，只是换个词。

## Decision

选 1，2026-12-23 确定。写入时间的字段叫 `written_at`，2026-12-25 确定，取代原来的 `at`。

哪条线的第几条由 `line` 和 `number` 说明，见 [TDR-0046](TDR-0046-each-line-writes-its-own.md)。字段见 [tape.md](../../architecture/tape.md#结构)。

## Consequences

- 插件提议、改写、检查和应用的，都是同一种结构。
- `number` 是 `nil` 时不能拿来比大小：Elixir 里 `nil` 比任何数字都大，不会报错。
- 内核里曾有一个临时的 `mark` 字段，用来认出插件返回的哪条是原来的。它不写进 Tape，2026-12-25 去掉，改由返回值的位置说明，见 [TDR-0016](../plugins/TDR-0016-change-first-then-check.md)。
