---
id: TDR-0015
title: 工具、插件和应用都能改 assigns，但要经过 Tape
status: accepted
date: 2026-12-25
summary: 加一种 Entry，叫 assigns_changed。工具随结果带上新值，插件提议或附加，应用直接写。它走一遍全部插件，由内核放进 assigns，记下是谁写的。任何键都没有主人。
---

## Context

- 原来只有插件的 `apply_entry` 能写 `assigns`。想改一个简单的值，要写一条 `custom_recorded`，再写一个插件去处理它。工具完全改不了。
- Session 从 Tape 算出来。绕过 Tape 改，重启后就没了，也查不到是谁改的。

## Options

1. **一种新的 Entry，三方都能写，内核来应用。** 改动留在 Tape 上。代价是多一种 Entry，把关和去密钥的插件也要看它。
2. **维持现状，写 `custom_recorded` 加插件。** 不加东西。但每个简单的值都要写一个插件。
3. **让工具和应用直接改内存里的 Session。** 最方便。但重启后丢失，工具拿到的也只是一份拷贝。

要不要给键定主人，比如只有 Loop 能改 `messages`：考虑过，没有采用。直接覆盖也允许，后果由应用负责，文档里说明推荐的做法。

## Decision

选 1，2026-12-25 确定。

具体写法在 [#14](https://github.com/fahchen/shifu/pull/14) 中确认并合并，见[改 `assigns`](../../architecture/state.md#改-assigns)：

- 工具把新值作为返回值的第三个元素，和结果一起写，或都不写。
- 插件用 `assign(key, value)` 做一条 Entry，提议或附加。
- 应用用 `Shifu.assign`；要防重复或一次改几个，用 `Shifu.append`。
- 内核先放好值，再问各插件的 `apply_entry`。

## Consequences

- `Redactor` 和 `Guard` 这样的插件也要处理 `assigns_changed`。
- 每次写整个新的值。1,000 项的列表这样写约 2 MB，每项写一条 `custom_recorded` 是 0.17 MB。
- 两个工具同时读出一个数再加一，会少一次。计数要放在 `apply_entry` 里。
- 写错的插件能改坏别人的值。
