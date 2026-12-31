---
id: TDR-0009
title: 用 Tape 上的位置作调用 ID
status: superseded
date: 2026-12-23
summary: call_id 就是 call_requested 在 Tape 上的位置，不用 make_ref。它只在一个 Session 内唯一，交给外部服务时和 Session ID 合成幂等键。
---

被 [TDR-0033](TDR-0033-number-in-the-line-as-call-id.md) 取代：调用 ID 按线编号。现在的规则见 [TDR-0046](../tape/TDR-0046-each-line-writes-its-own.md)。

## Context

每个调用要有一个 ID，把意图、转到后台和结局连起来，重启后也要找得回来。原来打算用 `make_ref()`。

## Options

1. **意图在 Tape 上的位置。** 天然唯一，重启后不变，看到 ID 就能找到那条 Entry。代价是只在一个 Session 内唯一。
2. **`make_ref()`。** 生成简单。但它只在一次运行里保证唯一，要另写检查，写进 Tape 也不好读。

## Decision

选 1，2026-12-23 确定。内存里用监视进程时得到的 ref 对应正在跑的进程，不写进 Tape。

外部服务要的幂等键由 `Context.idempotency_key/1` 用 Session ID 和 `call_id` 合成，2026-12-24 确定。

## Consequences

- 审批发生在写入意图之前，那时调用还没有 ID，所以批准要用来源和参数指明是哪个调用，见 [TDR-0010](TDR-0010-ask-before-writing-the-intent.md)。
- 再试一次是新的调用，ID 和幂等键都是新的。想让服务认出两次是同一件事，键要从参数里来。
