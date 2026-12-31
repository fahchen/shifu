---
id: TDR-0052
title: 工具的 Task 属于一个 Run，后台的归常驻的 background Run
status: accepted
date: 2026-12-31
summary: 每条线最多一个前台的 Run，另有一个常驻的 background Run 管所有后台调用。Run 或插件崩溃，属于它的 Task 就停掉。前台的 Run 崩溃，后台的照跑。代价是 background Run 崩溃时，后台的一起停。
---

改了 [TDR-0011](TDR-0011-foreground-and-background.md) 里的一点：后台调用原来不属于任何 Run。

## Context

- Run 崩溃时，它在等的工具可能还在跑。要说清楚这些工具归谁，不然会没人管，或同一个工具跑两份。
- 后台的调用比要它的那个 Run 活得久。没有 Run 管它，结局来了要另找人写。
- 插件崩溃时，它启动的 Task 没有人计时、重试了。

## Options

**Run 崩溃时，它的工具怎么办**

1. **都停掉。** 规则只有一条：Task 跟着它的 Run。代价是快做完的也断在一半。
2. **接着跑，由接着跑的 Run 继续等。** 不丢进度。但要记住谁在等谁，重新接上。

**后台的调用归谁**

1. **一个常驻的 background Run。** 前台和后台用同一条规则，前台的崩溃碰不到后台。代价是它崩溃时，后台的一起停。
2. **每个后台调用一个 Run。** 互不影响。但一条线上会有很多个 Run，只为了等。
3. **`Thread`。** 不用多一个进程。但 `Thread` 要多管一种事。

**插件崩溃时，它启动的 Task**

1. **全部停掉，前台和后台的都一样。** 没有人管的 Task 不留下。
2. **接着跑，等插件重启后接上。** 不丢进度。但重启的插件不知道它们试到第几次、还剩多久。

## Decision

都选 1，2026-12-31 确定。

- 每条线同时最多一个前台的 Run，和一个 background Run。background Run 负责调度，常驻。
- `Plugin` 知道自己的每个 Task 属于哪个 Run，那个 Run 没了就停掉。
- 插件崩溃只影响这条线上的这个插件。

见 [background Run](../../architecture/runs.md#background-run) 和[谁坏了会怎样](../../architecture/processes.md#谁坏了会怎样)。

## Consequences

- 转到后台或前台，就是把 Task 从一个 Run 交给另一个，Task 不重启（提案）。
- background Run 在 Tape 上没有自己的开始和结束（提案）。崩溃时丢了的后台调用记在哪里，[还没有答案](../../architecture/kernel.md#还没有答案的)。
- 转到前台的调用跟着前台的 Run，那个 Run 停止或崩溃，它也停。
- fork 不是 Task，进度在自己的线上，等它的 Run 崩溃时不停（提案）。
