---
id: TDR-0038
title: 按 Session 组织进程，协调和干活分开
status: superseded
date: 2026-12-27
summary: 外面只放所有 Session 共用的。Agent 和 Branch 只保存状态、排先后，从不跑可能慢或会崩溃的代码。读写 Tape、问插件、跑工具各有专门的进程，按处理的对象取名。代价是一组 Entry 多过两个进程。
---

被 [TDR-0044](TDR-0044-one-thread-per-line.md) 取代：协调、保存状态和写 Tape 合成一个 `Thread`。

## Context

- 现在 `Agent` 什么都管：对外的接口、写 Tape、插件的状态、下一步、工具和订阅。它自己读写存储，数据库一慢，连停止都收不到。
- 插件的 `init` 在 Session 外面问，用一个所有 Session 共用的 `Task.Supervisor`。它坏了，和它无关的 Session 也受影响。
- 插件的进程启动得慢，会拖住 `start_session`。没起来之前，回调就可能去问它们，然后出错。

## Options

**一条线由谁推进**

1. **协调的进程只收结果，活都交给别的进程。** 谁卡住都不影响停止和 `status`。代价是多几个进程，多复制几次 Entry。
2. **都留在 `Agent` 里，只有插件和工具在外面。** 就是现在。存储仍然能卡住它，加了分支以后它要管的更多。
3. **按 Run 拆一个进程。** Run 是现成的概念。但 Run 结束以后还有事要问插件，比如后台的结果和 `assigns`，一条输入能不能收也在 Run 开始之前就要问，状态要来回交接。
4. **按线拆，插件的回调直接在那个进程里跑。** 不用复制状态。但一个卡住的插件，会让整条线从 Tape 重来。

**怎样停**

1. **按启动的反序。** 后面启动的用前面的，监督树自己就停得对。
2. **加一个专门安排关闭的进程，** 像 Broadway 的 Terminator。`Agent` 能早一点知道要关了，但顺序排好以后只剩这一个作用，不值得多一个进程。

**一个坏了，别的怎么办**

1. **`one_for_one`。** 工具和插件的进程活过 `Agent` 和 `Branch` 的崩溃，回来以后按名字接上，和 [TDR-0013](../calls/TDR-0013-local-tasks-survive-the-agent.md) 一样。
2. **`rest_for_one`，`Agent` 排在最前面。** 它崩溃一次，正在跑的工具全停。

## Decision

都选 1，2026-12-27 确定。

- 按处理的对象和方式来拆：Tape 归 `TapeWriter`，Entry 归 `EntryPipeline`，调用归 `ToolRunner`，插件的启动和停止归 `PluginManager`。插件不单独算一类。
- `Agent` 最先启动。插件的 `init`、线的状态和插件的进程都准备好了，才开始处理，之前的输入先排队。
- 只装同类进程的 supervisor 用复数取名，不加后缀。

规则见[进程](../../architecture/processes.md)。

## Consequences

- 存储卡住时，`Agent` 照样能停止。时限由 `Agent` 来管，存储适配器不用自己带。
- 算好的一组可能过期，要重算一次。
- `Agent`、`TapeWriter` 和主线在同一层，重启次数合在一起算，5 秒内超过 3 次就放弃 Session。
- 关闭时，工具和插件的进程先停，`Branch` 还在。它要先分清是关闭还是坏了，才能记结局。
- 正好在关闭那一刻写下、还没启动的调用，重开后记 `unknown`。
