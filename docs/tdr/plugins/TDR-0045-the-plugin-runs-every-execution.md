---
id: TDR-0045
title: 每个插件一个 Plugin 进程，管它的每一次执行
status: accepted
date: 2026-12-31
summary: 工具调用和回调都算一次执行，由带来它的插件的 Plugin 进程开一个 Task 去跑，时限、重试、放弃、前台和后台都在这里管。Run 只等结果。Plugin 进程由 Shifu 自带，写插件的人只写回调和配置。代价是每次执行多复制两次 Session。
---

取代 [TDR-0017](TDR-0017-plugins-run-in-tasks.md) 和 [TDR-0043](TDR-0043-each-plugin-starts-its-own-processes.md)。插件的代码在 Task 里跑、插件自带的进程坏了只停它自己，这两点没有变。

## Context

- 工具、回调、`init` 和插件自带的进程，原来各有一套启动、计时和放弃的代码。
- 应用想在工具跑的时候改时限，或把它转到前台、后台，没有一个进程专门管着这一次执行。
- 所有插件共用一个进程来启动和停止，一个慢的会挡住别的。

## Options

**谁管一次执行**

1. **带来它的插件，每个插件一个进程。** 时限、重试和切换都在一处，插件之间互不挡。代价是每次执行多复制两次 Session。
2. **`Run`。** 少一次转手。但执行会从一个 Run 交给另一个，状态也要跟着搬。
3. **每次执行一个专门的进程。** 分得最细。但同一个插件的次数和状态没有地方放。

**这个进程由谁写**

1. **Shifu 自带。** 计时、重试和放弃只写一遍，写插件的人只写回调。
2. **写插件的人。** 最灵活。但每个人都要重新做对超时和停止。

**改时限和切换前台后台，走哪条路**

1. **应用找 `Thread`，`Thread` 直接找 `Plugin`。** 转到后台以后，原来的 Run 可能已经结束了，直接找一样有效。
2. **经过当前的 Run。** 和启动时走同一条路。但没有 Run 时就断了。

## Decision

都选 1，2026-12-31 确定。

- `Plugin` 不在自己的进程里跑慢的代码。它开 Task，监视 Task，记下每次执行的状态。
- `Thread` 写下 `call_requested` 时，记住调用 ID 归哪个插件。
- 结果给它属于的那个 Run，见 [TDR-0052](../calls/TDR-0052-every-task-belongs-to-a-run.md)。
- `init` 也在它的 Task 里跑。插件自带的进程放在旁边的 `PluginChildren` 里，按 `Plugin` 的要求启动。
- `child_spec` 写坏了只停这个插件的进程，记 `:stopped` 并通知，Session 照样启动。改选项时先停旧的，再启动新的。这两点沿用 2026-12-28 定的。

见[谁做什么](../../architecture/processes.md#谁做什么)和[控制一次执行](../../architecture/processes.md#控制一次执行)。

## Consequences

- 一个插件很忙或崩溃，影响不到别的插件。
- `Plugin` 崩溃时，它的 Task 全部停掉。等着的 Run 要收到一个失败，不然会一直等（提案）。
- 坏到上限以后跳过它，还是让 Run 失败，仍由插件的标记决定，见 [TDR-0041](../architecture/TDR-0041-every-retry-has-a-limit.md)。
- 复制一千条消息约 0.5 毫秒。Shifu 不以性能为先，能接受。
