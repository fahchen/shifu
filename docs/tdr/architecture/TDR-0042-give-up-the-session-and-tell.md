---
id: TDR-0042
title: 放弃的 Session 由应用再启动，停下时要让应用知道
status: accepted
date: 2026-12-28
summary: 存储坏满 1 分钟，或进程反复崩溃，就放弃整个 Session。Shifu 不自己把它启动回来。内核放弃前先发通知，应用也能用 Shifu.monitor_session/1 从外面监视整个 Session。
---

## Context

- 重试有了上限（[TDR-0041](TDR-0041-every-retry-has-a-limit.md)），到了就要放弃整个 Session。
- 原来 Session 停下时，订阅的人什么都收不到。应用拿到的是 Session 的 ID，没有能监视的 pid。
- 放弃有两种：内核自己放弃时，`Thread` 还在。进程反复崩溃、由 supervisor 放弃时，已经没有进程能发通知。

## Options

**谁再启动**

1. **应用。** 应用知道存储什么时候好，也知道这个 Session 还要不要。代价是应用不管，它就一直停着。
2. **Shifu 自己，每个 Session 多一个进程，隔 1、2、4、8、16 分钟各试一次。** 不用应用管。但外面多一个进程，它自己也要有上限，不要了的 Session 还会回来。
3. **放在应用自己的 supervisor 下，立刻重启。** 不用新东西。但存储还没好时马上失败，用完那个 supervisor 的次数，旁边的进程也停。

**怎样让应用知道**

1. **先发通知，再加一个监视整个 Session 的函数。** 通知带原因，监视不管怎么停都收得到。代价是多一个公开的函数。
2. **只发通知。** 进程反复崩溃时收不到。
3. **只能监视。** 总收得到，但 `:DOWN` 里没有原因。

## Decision

都选 1，2026-12-28 确定。通知是 `{:session_failed, reason}`，函数是 `Shifu.monitor_session/1`。

3 仍然能用，应用自己决定，见[放弃 Session](../../architecture/processes.md#放弃-session)。

## Consequences

- 重新启动后从 Tape 接着跑，没结束的 Run 也接着跑，见 [TDR-0051](../calls/TDR-0051-an-unfinished-run-goes-on.md)。
- `close_session` 停下的，监视的人也收到 `:DOWN`。要不要再启动，应用自己分清。
- `:DOWN` 里的原因是 `:shutdown`，不说明为什么。原因在通知和日志里。
