---
id: TDR-0046
title: 每条线自己编号，自己写
status: accepted
date: 2026-12-31
summary: 一份 Tape 里有几条线，每条线的 Entry 从 1 开始自己编号，位置是“哪条线的第几条”。只有这条线的 Thread 写它，所以几条线不用互相等。不同的线之间没有先后。写不进时 Thread 不退出，隔一会儿再试，满 1 分钟放弃整个 Session。旧的 Tape 读到就报错。
---

取代 [TDR-0026](TDR-0026-rebuild-when-the-tape-cannot-be-written.md) 和 [TDR-0033](../calls/TDR-0033-number-in-the-line-as-call-id.md)。写不进时不退出、调用 ID 按线编号，这两点没有变。

## Context

- 以前每条 Entry 有两个数：整份 Tape 上的位置，和这条线上的编号。读的人要分清用哪个。
- 位置要求所有线排成一队来写，只能由一个进程写。
- 每条线有自己的 `Thread`（[TDR-0044](../architecture/TDR-0044-one-thread-per-line.md)）。都写同一份 Tape，还要一个统一的位置，就得抢着写。

## Options

**怎样编号**

1. **每条线从 1 开始，位置就是线加编号。** 只有一种位置，几条线同时写也不冲突。代价是不同线上的两条，分不出谁先谁后，只能看 `written_at`。
2. **整份 Tape 一个编号。** 先后很清楚。但所有线要排队写。
3. **每个 fork 一份自己的 Tape。** 写起来互不相干。但历史分散，关系容易断，见 [TDR-0032](TDR-0032-lines-on-one-tape.md)。

**谁写**

1. **这条线的 `Thread`。** 不用再对“算的时候和写的时候是不是同一个状态”。代价是写的时候它停着等。
2. **单独一个进程。** 存储慢时 `Thread` 照样能回答。但多一趟来回。

**fork 的结论写在哪里**

1. **两条线各写一遍。** fork 先写 `fork_reported`，开它的那条线再写这次调用的结局。各写各的，不用一起提交。第二条没写成时，恢复以后照着第一条接着写。
2. **只写在一条线上。** 不重复。但另一条线要去读别人的，恢复时两条线要互相等。

**旧的 Tape**

1. **读到就报错。** 还没有发布，没有必须留着的旧数据。
2. **写转换。** 要一直维护一种不会再有人写的格式。

## Decision

都选 1，2026-12-31 确定。

- 调用 ID 就是 `call_requested` 的位置。
- 数据库的主键是 Session、线和编号。文件存储里一份 Tape 是一个目录，每条线一个文件。
- 每条 Entry 仍有 `version`，读到不认识的就报错，见 [TDR-0027](TDR-0027-refuse-unknown-versions.md)。
- 写入失败时，先读出这条线实际写到哪里，再决定要不要重写。连续坏满 1 分钟放弃整个 Session，见 [TDR-0041](../architecture/TDR-0041-every-retry-has-a-limit.md)。

见[几条线](../../architecture/tape.md#几条线)和[写入失败](../../architecture/kernel.md#写入失败)。

## Consequences

- 从头读一份 Tape，要按线读，再按 `fork_started` 和 `thread_rewound` 接起来。
- 订阅时要按线记住看到哪里。
- 存储适配器要能按线追加和读取，并且自己带时限。
- 用过的编号不会再用，rewind 之后也接着往下排，所以幂等键不会重复。
- 两个节点误开同一个 Session 时会一直抢写。Tape 不会乱，但两边都做不成事。
