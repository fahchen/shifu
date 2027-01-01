---
id: TDR-0040
title: 发输入先返回，写进 Tape 再告诉发送的人
status: superseded
date: 2026-12-27
summary: send_input 马上返回 {:ok, ref}，之后恰好有一个结果，写进去了、被拒绝或出错。用 OTP 的 send_request。脚本和测试可以等。代价是发送的人要留着输入，直到收到结果。
---

被 [TDR-0048](TDR-0048-one-way-in.md) 取代：仍是先返回再通知，但先回的是“已排队”，下一个 Run 开始时才写进 Tape。

## Context

- `send_input` 现在要等问过插件、写进 Tape 才返回。插件或存储慢的时候，发送的进程一起等，5 秒后超时。
- Session 启动时，输入要排队到就绪（[TDR-0038](../architecture/TDR-0038-coordinate-or-work.md)），可能更久。
- 写进 Tape 才算收到（[TDR-0003](../tape/TDR-0003-log-of-facts-without-cursor.md)）。先回答 `:ok` 又丢了，发送的人不会知道。

## Options

1. **先返回 `{:ok, ref}`，写进 Tape 再通知一次。** 发送的进程从不等，也不会悄悄丢。代价是它要能收消息，还要留着这条输入。
2. **等写进 Tape 才返回。** 写起来最简单，但慢的时候会超时。
3. **先返回 `:ok`，结果只从订阅里看。** 接口最简单。但被拒绝不会出现在订阅里，`Agent` 崩溃了也没人说。

## Decision

选 1，2026-12-27 确定。另外给一个等结果的写法，就是在它上面多等一步。

`:gen_server.send_request` 正好是这样：发出去就返回，同时监视对方，对方不在或崩溃也会有结果。

见[发输入](../../architecture/runs.md#shifupush)。

## Consequences

- `{:ok, ref}` 不表示收到。要告诉外面“已经收到”的，等第二个结果。
- 用到 `send_input` 的应用和插件都要改，包括 README 和三个例子。
- 去重不变，重发用同一个 ID（[TDR-0006](../tape/TDR-0006-application-ids-for-deduplication.md)）。
