---
id: TDR-0011
title: 调用分前台和后台，后台的单独停
status: accepted
date: 2026-12-23
summary: 前台调用属于 Run，停止 Run 时取消。后台调用属于 Session，停止 Run 不影响它，要单独停。前台调用随时可以转到后台，任务不重启。
---

## Context

开发服务器、完整的测试这类任务，比一个 Run 活得久。用户停止 Run，多半是不想让模型接着做，不是要停掉服务器。最初的规则是停止时取消所有没结束的工具。

## Options

1. **分前台和后台，后台的单独停，前台的能转过去。** 代价是停止 Run 之后，可能还有任务在跑。
2. **停止时全部取消。** 最好懂。但开发服务器会跟着停。
3. **启动时就定死在前台还是后台。** 少一种 Entry。但用户没法在等得太久时“放到后台”。

## Decision

选 1，2026-12-23 确定。

- 转到后台写一条 `call_deferred`。插件、应用都能要求转。
- 转到后台和停止 Run 同时发生，以 Tape 上先写的为准。
- 任何调用都能注明 `wake: false`，跑完不叫模型。没注明就默认叫。这个标记曾建议去掉，为了扩展性留下。
- 单个调用也能指定一启动就在后台，2026-12-25 确定。写法见 [TDR-0030](TDR-0030-background-of-a-single-call.md)。

规则见[前台和后台](../../architecture/calls.md#前台和后台)。

## Consequences

- 后台调用在停止之后跑完，默认 Loop 会为它开始新的 Run，见 [TDR-0022](../loop/TDR-0022-ask-when-something-is-unseen.md)。
- 注明 `wake: false` 的任务意外退出时，模型不会马上知道。
- 后台调用要活过 Agent 的崩溃，见 [TDR-0013](TDR-0013-local-tasks-survive-the-agent.md)。活不过节点的重启。
