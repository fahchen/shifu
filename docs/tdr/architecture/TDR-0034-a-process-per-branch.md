---
id: TDR-0034
title: 每条分支一个独立的进程，挂在 Agent 下面
status: superseded
date: 2026-12-27
summary: 分支自己保存状态、问插件、决定下一步，由排在 Agent 后面的 BranchSupervisor 监督。Agent 开分支、停分支、合并，也只有它写 Tape。Worker 不挂在分支下面。
---

被 [TDR-0039](TDR-0039-a-supervisor-per-line.md) 取代：主线也是一条分支，每条线自带一整套进程，工具放在自己那条线下面。现在的规则见 [TDR-0044](TDR-0044-one-thread-per-line.md)。

## Context

- 分支要并行，数量不限，分支里还能再开分支。
- Tape 只能有一个写的人（[TDR-0003](../tape/TDR-0003-log-of-facts-without-cursor.md)）。
- Agent 崩溃时，本地任务要接着跑（[TDR-0013](../calls/TDR-0013-local-tasks-survive-the-agent.md)）。

## Options

1. **每条分支一个进程，由 Agent 调度。** 能同时问插件，一条分支坏了不影响别的线，一条线的代码基本不用改。代价是每条分支有一份自己的对话，调用 ID 要换成线上的编号。
2. **分支只是 Agent 里的状态。** 进程不变，不用复制对话。但问插件要排队，内核的错误影响所有线，内核里到处要分线。
3. **Worker 也挂在各自的分支下面。** 停一条分支只停一棵子树。但分支一崩溃，跑到一半的工具也没了。

## Decision

选 1，2026-12-27 确定。

- `BranchSupervisor` 排在 Agent 后面，Agent 重启时分支一起重来。不让 Agent 直接管子进程，因为它是 GenServer，那样要手写一遍监督。
- 分支都放在同一层。分支 21 开的 21/25，关系写在 Tape 上，不靠监督树，所以 21 崩溃时 21/25 照跑。
- 对开它的那条线来说，分支像一个 Worker：报告结论，等写进 Tape 才退出。

现在的写法见[进程](../../architecture/forks.md#进程)。

## Consequences

- 分支的进程没了，不能记 `unknown`。它做过什么都在 Tape 上，开回来就行。
- 插件会被几条线同时问。回调里用到共用的进程或文件，要自己处理好。
- 分支越开越多时，内存和费用都会涨。内核不设上限，由应用用插件来限制。
