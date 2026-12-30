---
id: TDR-0013
title: Agent 崩溃时，本地任务接着跑
status: superseded
date: 2026-12-23
summary: Agent 崩溃只重启 Agent，正在跑的调用不停，重启后按调用 ID 找回。只有节点重启才会丢，丢了记 unknown。
---

被 [TDR-0044](../architecture/TDR-0044-one-thread-per-line.md) 取代：`Thread` 崩溃时，正在跑的全部停掉，从 Tape 重来。

## Context

- 后台的开发服务器或测试可能跑很久，不该因为 Agent 出一次错就停掉。
- Agent 会因为写入冲突、超时或自己的错误丢掉内存里的状态，从 Tape 重建。
- 原来的监督策略是 `one_for_all`：Agent 崩溃，所有任务一起停。这和“后台任务单独停”冲突。

## Options

1. **`rest_for_one`，任务登记调用 ID，Agent 重启后找回。** 任务先留着结果，等 Agent 写进 Tape 才退出。代价是内核多一条恢复路径。
2. **`one_for_all`，一起停。** 恢复简单，所有没结束的都当作丢了。但一次偶然的错误会停掉几小时的工作。

## Decision

选 1，2026-12-23 确定。所有 Session 共用一个 `Registry`，本地任务放在 `DynamicSupervisor` 下，2026-12-26 确定。之前说的是每个 Session 有自己的 `Registry` 和 `Task.Supervisor`。`Registry` 的名字必须是 atom，每个 Session 建一个，这些 atom 永远不会释放。

本地任务用 GenServer，不手动管理进程，2026-12-26 确定。不用 Task，因为结果写进 Tape 之前进程要留着。工具的 `run` 就在这个 GenServer 里跑：再为它开一个 Task 的话，停止时要结束两个进程，捕获退出信号的工具可能停不下来。

节点重启后找不到进程的，记 `unknown`，内容是 `:lost`。

结构见[进程结构](../../architecture/processes.md)，步骤见[崩溃恢复](../../architecture/kernel.md#恢复)。

## Consequences

- 同一个调用不会有两份同时跑。
- 共用的 `Registry` 崩溃时，这个节点上的 Session 和本地任务全停，要由应用重新启动。
- 任务在 Agent 重启期间的结果和崩溃都不会丢。
- 要跑几个小时、要活过节点重启的事，不能靠调用本身，见[外面的工作](../../architecture/tools.md#外面的工作)。
