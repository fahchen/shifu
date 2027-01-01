---
id: TDR-0022
title: fork 和主线写在同一份 Tape 上，用线区分，只带回结论
status: accepted
date: 2026-12-27
summary: 每条 Entry 注明在哪条线上，fork_started 写明从哪里分出来。fork 空闲时，结论就是开它的那个调用的结局，过程留在 Tape 上，不进主线的对话。
---

## Context

- 要能同时做几件事，做完合回来，像 subagent 那样，但仍是一个 Session。
- 也要能退回更早的位置，换个做法接着走。Tape 只追加，不能删（[TDR-0003](TDR-0003-log-of-facts-without-cursor.md)）。
- tape.systems 的图把 fork 画成另一条 Tape，合并时把新增的追加回来。Bub 实际上写进同一份，用 `fork_id` 区分。

## Options

1. **同一份 Tape，用线区分。** 历史只有一份，过程随时能查，应用只订阅一处。代价是读的时候要按线分开。
2. **每个 fork 复制一份 Tape。** 内核几乎不用改，在本地试过。但历史重复，关系容易断，合回来要跨 Session。

每条线怎样编号、由谁写，见 [TDR-0028](TDR-0028-each-line-writes-its-own.md)。

合并时带回什么：

1. **只带回结论。** 主线的对话不会变长。代价是主线看不到过程，要看得去 Tape 上查。
2. **过程也合进对话。** 几个 fork 的消息混在一起很长，模型不好读，fork 里 Run 的开始和结束也和主线的对不上。

## Decision

都选 1，2026-12-27 确定。一条线从自己更早的位置接着写就是 rewind，见 [TDR-0023](TDR-0023-rewind-takes-back-the-whole-state.md)。

fork 空闲以后留着、能接着做，2026-12-31 确定，见 [TDR-0034](../calls/TDR-0034-an-idle-fork-can-go-on.md)。

规则见 [fork 和 rewind](../../architecture/forks.md)。

## Consequences

- Session 不再对应整条 Tape，每条线对应自己的路径。
- 要整条采用某个 fork，就把主线 rewind 到它的末尾，主线在分开之后写的不算了。
- 从中间接着写，要先放下没做完的，不然同一件事会再做一遍。
