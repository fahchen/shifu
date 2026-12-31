---
id: TDR-0044
title: 一条线一个 Thread，协调、保存状态和写 Tape 合在一起
status: accepted
date: 2026-12-31
summary: 每条线一个 SessionSupervisor，rest_for_one，依次是 Thread、Plugins、Workers 和 Forks。Thread 对外、保存 Session、写自己的线。Run 和 Task 都是 Workers 下的临时进程。Thread 崩溃时，后面的全部停掉，从 Tape 重来。代价是正在跑的工具会被打断，写 Tape 时 Thread 停着等。
---

取代 [TDR-0013](../calls/TDR-0013-local-tasks-survive-the-agent.md)、[TDR-0038](TDR-0038-coordinate-or-work.md) 和 [TDR-0039](TDR-0039-a-supervisor-per-line.md)。每条线自带一整套进程，这一点没有变。

## Context

- 一条线由三个协调的进程一起推进：一个对外，一个保存这条线的状态，一个写 Tape。写一组 Entry 要在它们之间走一圈，算好的一组可能过期，要重算。
- 它们各自崩溃时，工具和插件的进程照跑，回来以后要按名字一个个接上。这部分代码最难写对。
- 主线多一层，和 fork 的结构不完全一样。
- 一次模型请求和它的工具没有自己的进程，步骤散在保存状态的那个进程里。

## Options

**一条线几个协调的进程**

1. **一个 `Thread`。** 状态只有一份，写之前不用和谁对。代价是写 Tape 时它停着等，`status` 和停止也要等到写完，或等到存储适配器超时。
2. **对外、状态、写 Tape 各一个。** 存储卡住时照样答得出 `status`。但一组 Entry 多过两个进程，过期了要重算。

**`Thread` 崩溃时，正在跑的怎么办**

1. **后面的全部停掉，从 Tape 重来。** 恢复只有一种，和节点重启一样，没结束的 Run 接着跑，见 [TDR-0051](../calls/TDR-0051-an-unfinished-run-goes-on.md)。代价是正在跑的工具被打断，做没做完说不清。
2. **工具照跑，回来以后接上。** 不丢进度。但要记住谁在跑、结果送到哪里，两边对不上时很难查。

**Run 和 Task 放哪里**

1. **放在同一个 `Workers` 下。** 对 supervisor 来说两种都一样：临时开，干完就没，坏了不自动重启。
2. **各一个 supervisor。** 一眼分得清。但多一层，没有别的用处。

**谁重启插件**

1. **`Thread`。** 按列表的顺序启动，隔一会儿再试，最多 5 次。
2. **`Plugins` 自己。** 不用写代码。但 `DynamicSupervisor` 的重启次数是合着算的，一个插件一直崩，会带走别的插件。

## Decision

都选 1，2026-12-31 确定。

- `SessionSupervisor` 用 `rest_for_one`，顺序是 `Thread`、`Plugins`、`Workers`、`Forks`。关闭按反序，先停的总是没人再用的。
- fork 是开它的那条线的 `Forks` 下的又一个 `SessionSupervisor`，里面和主线一样。
- 编排一次模型请求和它的工具，单独一个进程，叫 `Run`，见 [TDR-0047](../calls/TDR-0047-one-model-request-per-run.md)。
- `Thread` 只协调和写 Tape，不跑插件的代码。插件的代码由 `Plugin` 开 Task 去跑，见 [TDR-0045](../plugins/TDR-0045-the-plugin-runs-every-execution.md)。

见[监督树](../../architecture/processes.md#监督树)。

## Consequences

- 跑几个小时的事不要放在调用里。放到外面去跑，插件带一个进程从 Tape 上看着它。
- 存储适配器必须自己带时限，不然 `Thread` 会一直停着。
- 停一条线只停一棵子树，它开的 fork 也一起停。
- `Thread` 每次恢复都要重放 Tape。它不跑别人的代码，很少会崩溃。
- 每条线多几个空闲的进程。
