# Shifu 设计总览

Shifu 是一个基础框架，开发者在上面做自己的 Agent 应用。它只提供应用自己很难做对的能力：写进 Tape 的数据都正确，崩溃后能接着跑。暂停、审批、要不要打断这类事由应用决定。

这个目录写设计现在是什么样。为什么这样定、放弃了哪些方案、代价是什么，写在 [TDR](../tdr/README.md) 里。

| 文件 | 内容 |
| --- | --- |
| [processes.md](processes.md) | 监督树、每个进程做什么、超时和重试、启动和关闭、谁坏了会怎样 |
| [runs.md](runs.md) | Run 怎样开始和结束，外面来的怎样排队，`Shifu.push`，空闲 |
| [kernel.md](kernel.md) | 一组 Entry 怎样经过插件写进 Tape，写入失败，恢复 |
| [calls.md](calls.md) | 调用的结局、前台和后台、改时限、停止 |
| [tape.md](tape.md) | Entry 有哪些、几条线、怎样去重、怎样存 |
| [forks.md](forks.md) | fork 和 rewind，给模型用的工具 |
| [plugins.md](plugins.md) | 六个回调、写入前的顺序、插件坏了时 |
| [plugin-list.md](plugin-list.md) | 插件列表存进 Tape，运行时能改 |
| [state.md](state.md) | Session 上有什么、谁能改、怎样改 |
| [tools.md](tools.md) | 工具的写法、参数和结果的检查、流式输出、外面的工作 |
| [default-loop.md](default-loop.md) | 什么时候请求模型、失败之后做什么、压缩对话 |
| [model.md](model.md) | 请求模型的工具、message、重试，和自带的三种接口 |
| [secrets.md](secrets.md) | 给密钥和变量起名字，用时才取，写入前遮掉 |
| [application.md](application.md) | 应用的接口，以及怎样做暂停、审批和插队 |
| [timelines.md](timelines.md) | 几种情况下 Tape 上依次写了什么，在哪里崩溃会怎样 |

## 标记

- **（已定）** 定下来的规则：讨论里确认过的，和写代码时定下、随 PR 合并的细节。
- **（提案）** 建议，还没有确认。都列在[还没确认的写法](#还没确认的写法)里。
- 没有标记的句子只是解释。

## 框架保证什么

- **没有错误的数据。** 一组 Entries 要么全部写入，要么都不写。（已定）
- **崩溃后能恢复。** 状态都从 Tape 重放出来，没结束的 Run 接着跑，见[恢复](kernel.md#恢复)。（已定）
- **不擅自重试。** 工具默认只跑一次，写了 `max_retries` 的才再试，崩溃时正在跑的也一样。（已定）
- **能停止。** 用户或应用发的停止，任何插件都拦不住。（已定）
- **插件坏了不拖垮内核。** 它崩溃或卡住，影响不到 `Thread`，停止也照样能用。（已定）
- **重试都有上限。** 到了就往上交，由监视的进程或 supervisor 处理，见[重试的上限](processes.md#重试的上限)。（已定）
- **不保证记录每个输入。** 写进 Tape 才算收到，在那之前崩溃，由发送方重发。（已定）
- **不保证外部副作用只发生一次。** 这取决于工具和应用。（已定）

内核只在四件事上严格，因为不守就会有错误的数据：改状态要经过 Tape，一组全写或全不写，每个调用一个结局，停止一定有效。其余都给合理的默认，最多警告，后果由应用负责。（已定，[TDR-0002](../tdr/architecture/TDR-0002-strict-only-where-data-would-be-wrong.md)）写错了就跑不起来的配置，启动时就报错，不等到跑起来才发现。

## 三层

| 层 | 负责什么 | 能否替换 |
| --- | --- | --- |
| 内核 | 整组写入 Tape，恢复状态，给外面来的排队，把每个调用从头跑到尾并写下结局，停止一个 Run 或一个调用 | 不能 |
| 默认 Loop 插件 | 什么时候请求模型，失败或结果不明之后做什么 | 能 |
| 应用 | 暂停、审批、权限、要不要打断正在跑的 Run | 由应用自己写 |

这个分层已定（[TDR-0001](../tdr/architecture/TDR-0001-kernel-loop-application.md)）。

- **内核里没有“暂停”，也不区分模型和工具。** 它们都是调用。`run_started` 上的 `:model` 只说这个 Run 为什么开，见[什么时候开](runs.md#什么时候开)。
- **默认 Loop 是内核之外的独立实现。** 它只用公开接口，内核不引用它，也不认识模型。要靠内核开后门才写得出 Loop，就说明公开接口不够，要补接口。（已定）
- **没有 Loop 也能运行。** 内核照样接收输入、写 Tape、停止和恢复。只是没有人提议新的调用，输入开始的 Run 马上结束。

## 概念

| 概念 | 是什么 | 标记 |
| --- | --- | --- |
| Tape | 只追加的事实日志。每个 Session 一份 | 已定 |
| 线 | Tape 上的一条线，主线或一个 fork。自己编号，只有它的 `Thread` 写 | 已定 |
| Entry | 一条记录，写进 Tape 才是事实。位置是“哪条线的第几条” | 已定 |
| Session | 从 Tape 算出来的当前状态，每条线一份。相同的 Tape、代码和插件配置得到相同的 Session | 已定 |
| Thread | 协调一条线的进程：对外的接口，保存 Session，写 Tape，启动插件，开 Run | 已定 |
| Run | 一次模型请求加上它要的工具，或不请求模型，只等应用要的、转到前台的工具。每条线同时最多一个，有一条开始和一条结束 | 已定 |
| background Run | 每条线一个，常驻，管所有后台的调用 | 已定 |
| 空闲 | 没有前台 Run 要跑了 | 已定 |
| 调用 | 运行一次工具，请求模型也是。前台的属于当前的 Run，后台的属于 background Run | 已定 |
| 插件 | 决定下一步，改写、放行或否决，并带来工具。每条线上每个插件一个 `Plugin` 进程，管它的每一次执行 | 已定 |
| 工具 | 插件带来的 `%Shifu.Tool{}`，每次尝试都在自己的 `Task` 里 | 已定 |
| fork | 从一条线的某个位置分出来的新线。空闲时带回结论，还能接着做 | 已定 |
| message | 发给模型的对话里的一条，每次请求前从 Entry 整理出来 | 已定 |

## 实现的顺序

这里写的是定下来的设计，代码还没有跟上。每一步一个 PR，第 6 步两个，合并后 `main` 照常能用，前一步合并了才开始下一步。（提案）可以有不兼容的改动，因为还没有发布，旧的 Tape 读到就报错。（已定）

1. **名字。** `message`、线和 fork 的名字，行为不变。
2. **Tape。** 每条线各自编号，一份 Tape 一个目录，适配器自己带时限。
3. **每个插件一个 `Plugin` 进程。** `init`、自带的进程和重启。
4. **工具由 `Plugin` 跑。** Task、时限、改时限、重试，请求模型的重试也搬过来。
5. **回调由 `Plugin` 跑。**
6. **Run 和 `Shifu.push`。** Run 进程，开始、结束和接着跑的记录，空闲，默认 Loop 跟着改，密钥遮到空闲。然后另一个 PR 做 `push` 和排队。
7. **`Thread` 和新的监督树。** 一条线一个 `SessionSupervisor`，`Thread` 自己写 Tape。
8. **background Run 和转到前台。**
9. **fork 接着做。** 空闲时报告，留着，不要了才结束。
10. **收尾。** README、例子、压力测试，再查一遍旧的名字。

## 还没确认的写法

标着（提案）的都在这里，确认后改标（已定）。

**进程和重试**

- [插件崩溃时，自带的进程一起停，等着的 Run 收到失败；background Run 崩溃几次才放弃；三个 supervisor 自己坏了；`Thread` 5 秒内最多崩溃几次；内核发错消息就崩溃](processes.md#谁坏了会怎样)
- [从里面发起的调用不排队，和要它的调用属于同一个 Run](processes.md#控制一次执行)，和[它的函数](tools.md#在工具里再调用工具)
- [重试前通知](processes.md#失败和重试)，[`retry_delay`，用原因说明重试有没有用](tools.md)，[请求模型每次最多等多久](model.md#失败和重试)
- [存储怎样算连续坏，fork 里坏满也放弃整个 Session，放弃时的 `reason`](processes.md#重试的上限)
- [正常关闭时什么情况写 `session_closed`](processes.md#关闭)
- [`append` 和 `assign` 由 `Thread` 开一个 Task 来过插件](kernel.md#写一组-entry)，[重放由一个 Task 做](kernel.md#恢复)

**Run 和输入**

- [Run 的 ID，`reason` 的写法，`fresh`](runs.md#开始和结束)
- [`kind` 怎样定，Loop 用 `:run` 开 Run](runs.md#什么时候开)
- [`run_restarted` 的 `reason`，上限的选项，停止也清零，工具都停了才接着跑，请求已经失败的不再请求，已经要求停止的不接着跑](runs.md#崩溃以后接着跑)
- [background Run 不写自己的开始和结束，Task 在两个 Run 之间交接](runs.md#background-run)
- [没有结局的调用怎样算，`resend`，`Shifu.call_state`](calls.md#没有结局的)，[还没有 `fork_started` 的现在开](kernel.md#恢复)
- [`run_finished` 只由内核写，`{:fail, reason}`，不在 Run 里等用户](runs.md#里面怎样走)
- [`source`，`push` 的选项](runs.md#shifupush)，[队列只在内存里](runs.md#排队)，[先回“已排队”再通知](runs.md#先回已排队写进去再通知)
- [正常关闭断掉的后台调用也不开 Run；插件要的调用默认请求模型，应用能用 `wake` 盖过](runs.md#谁要的结果就告诉谁)，[`append` 和 `assign` 不排队](runs.md#不排队的)
- [空闲的通知](runs.md#空闲)，[改时限的函数](calls.md#改时限)，[应用用 Session 的 ID，按线订阅](application.md)
- [只记最后一次尝试的结果](calls.md#每个调用只有一个结局)

**Tape 和 fork**

- [做一条 Entry 的函数和它同名](tape.md#entry-有哪些)，[`line` 和 `number`，调用 ID 是位置，发起调用的 `source`](tape.md#结构)
- [每条线各记各的 ID](tape.md#去重)，[适配器的 `:timeout`](tape.md#存储)，[按线找 Snapshot](tape.md#snapshot)
- [线的名字](forks.md#fork-和-rewind)，[放下没做完的 Run](forks.md#先放下没做完的)，[`assigns.conclusion`，结论里带上断掉的后台调用](forks.md#带回结论)，[空闲的 fork 怎样接着做、怎样结束](forks.md#接着做)，[模型 rewind 时写什么](forks.md#工具-mark-和-rewind)，[插件 `Shifu.Forking`](forks.md#让模型自己用)，[fork 里 `Plugin` 各开各的](forks.md#进程)

**插件和 Loop**

- [插件拒绝转到前台时怎样](plugins.md#check_entry-的回答)
- [坏在哪里就怎样写，哪些插件标了 `:fail_run`，没标的警告](plugins.md#插件坏了)
- [Loop 在 Run 里和没有 Run 时各做什么](default-loop.md#下一步做什么)，[请求失败后怎样再来，`KeepUnclear` 怎样等人](default-loop.md#失败之后)

## 讨论来源

- [设计事件溯源框架](chatgpt-conversation://6b015dfd-3804-83ec-83e3-832d37c18d2c)
- [内核、异步工具与 Hook 讨论](codex://threads/01a2453d-63be-73c2-b059-f1f01884ae90)，存档在 [docs/sessions](../sessions/01a2453d-63be-73c2-b059-f1f01884ae90.md)
- [DeepSeek Harness Cordis 教程](https://deepseek-harness.github.io/deepseek-harness/develop/cordis-tutorial/)，最初的插件分层参考了它
- [Pi 状态、Hook 与生命周期研究](../research/pi-state-hooks-lifecycle.md)
