---
id: TDR-0014
title: 不要生命周期 Hook，插件看 Session 上的状态决定
status: accepted
date: 2026-12-23
summary: 没有 turn_start、turn_end 这类 Hook。插件像 Plug 那样在 Session 上记状态，共享的放 assigns，自己的放 private，被问到时根据状态提议下一步。
---

## Context

- 最初的设计按 Run 和 Turn 的边界触发 Hook，参考了 [Pi](../../research/pi-state-hooks-lifecycle.md)。
- 重启时要从 Tape 重建，重放的 Entries 不能再触发一次 Hook。下一步做什么，要能从状态重新得出。
- 内核不认识 Turn（[TDR-0001](../architecture/TDR-0001-kernel-loop-application.md)），也就没有地方触发它。
- 插件之间要配合，比如改完代码先 lint，lint 通过才能发布。

## Options

1. **状态加提议。** 插件用一个回调更新状态，用另一个回调根据状态提议下一步。重启后状态从 Tape 重建，决定也一样。代价是没有现成的 `turn_end` 可挂，要从状态判断。
2. **生命周期 Hook。** 写起来直观。但重启后要另外定哪些该再触发，内核也要认识 Turn。
3. **每个插件只看自己的状态，不看 Session。** 插件之间互不影响。但它们没法配合。

## Decision

选 1，2026-12-23 确定。

- 状态像 Plug 那样分 `assigns` 和 `private`。`private` 只有自己的插件能读写，比 Plug 更严。
- 插件不自己启动任务。它提议启动一个调用，或停掉一个调用，由内核来跑，别的插件能否决。
- 插件可以自带长期的进程，比如监听一个频道，放在单独的 Supervisor 下。

状态见 [state.md](../../architecture/state.md)，回调见 [TDR-0015](TDR-0015-six-optional-callbacks.md)。

## Consequences

- 插件的顺序会影响状态，因为后面的看得到前面写的 `assigns`。
- 写入后没有回调。要在写入后做事，就用 `Shifu.subscribe`。
- 不能在更新状态的回调里启动进程或发消息，因为重建时会再算一遍。
- `assigns` 一开始只有插件能写，后来放开，见 [TDR-0018](TDR-0018-assign-through-the-tape.md)。
