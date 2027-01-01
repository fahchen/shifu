---
id: TDR-0003
title: Tape 只记录事实，没有消费进度，写进去才算收到
status: accepted
date: 2026-12-23
summary: Tape 是只追加的事实日志，不是队列。一条消息产生的 Entries 整组写入，写入时已经应用完。处理没处理过从状态推导。不保证记录每个输入，写进 Tape 才算收到，之前丢了由发送方重发。
---

## Context

- 最初的设计里，Tape 既是日志又是队列：每条 Entry 依次走完整的流程，用 Ack 记录消费到哪里。
- 这样 Session 会落后于 Tape。重启后要区分已确认和未确认的 Entries，一条每次处理都崩的 Entry 会让进程无限重启。
- 要保证的不是记下用户的每个输入，而是没有错误的数据，或者可以恢复。
- 输入不先落 Tape 以后，Tape 上“未处理”的只剩自己刚写的几条，为它们留一套队列不值得。
- pi 和 Bub 默认也把等待中的消息只放在内存里。

## Options

1. **Tape 只是日志，等待的消息在内存里排队。** Session 永远等于写下的这条线，写插件的人要懂的最少。代价是还没写入的输入会随进程丢失，要由发送方重发。
2. **Tape 既是日志又是队列，用 cursor 和 Ack。** 每条 Entry 单独提交，插件可以一步步接力。但要维护消费进度，还要处理重复的意图和总是崩溃的 Entry。
3. **所有输入先落 Tape。** 输入不会丢。但每个输入多写一次，也不能在写入前拦下错误的输入。

## Decision

选 1。“写进 Tape 才算收到”2026-12-22 确定，去掉消费进度 2026-12-23 确定。

- 输入先排队，再检查、写入，写进去才算收到。没收到结果就用同一个 ID 重发，见 [TDR-0006](TDR-0006-application-ids-for-deduplication.md)。
- 一组 Entries 一起写入，要么全有，要么全无。
- 一条输入处理过没有，由 Loop 从状态判断，见 [TDR-0001](../../../../shifu_plugins/docs/tdr/loop/TDR-0001-ask-when-something-is-unseen.md)。

规则见 [tape.md](../../architecture/tape.md) 和[写一组 Entry](../../architecture/kernel.md#写一组-entry)。

## Consequences

- 插件不能靠 Entry 一步步接力，要看状态决定下一步，见 [TDR-0012](../plugins/TDR-0012-no-lifecycle-hooks.md)。
- 一组里有一条不合格，同组的都不写。
- 写入后不能悄悄撤回，只能再写一条。
- “某条 Entry 每次处理都崩，无限重启”基本消失了：没写入的消息不会在重启后重来，写进 Tape 的都成功应用过一次，停止除外。
- 取代了 2026-12-22 定的几条：衍生的 Entries 和 Ack 一起提交，请求期间的模型意图作废并留下标记。
