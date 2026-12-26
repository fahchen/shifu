# Shifu 设计总览

Shifu 是一个基础框架，开发者在上面做自己的 Agent 应用。它只提供应用自己很难做对的能力：写进 Tape 的数据都正确，崩溃后能接着跑。暂停、审批、排队这类功能由应用实现。

这个目录写设计现在是什么样。为什么这样定、放弃了哪些方案、代价是什么，写在 [TDR](../tdr/README.md) 里。

| 文件 | 内容 |
| --- | --- |
| [tape.md](tape.md) | Entry 有哪些、怎样去重、怎样存 |
| [kernel.md](kernel.md) | 一轮处理、写入失败、崩溃恢复、进程结构 |
| [calls.md](calls.md) | 调用的结局、前台和后台、停止 |
| [plugins.md](plugins.md) | 六个回调、写入前的顺序、插件出错时 |
| [state.md](state.md) | Session 上有什么、谁能改、怎样改 |
| [tools.md](tools.md) | 工具的写法、参数和结果的检查、流式输出、外面的工作 |
| [default-loop.md](default-loop.md) | 什么时候请求模型、失败之后做什么、压缩对话 |
| [model.md](model.md) | 请求模型的工具和 OpenAI 兼容接口 |
| [application.md](application.md) | 应用的接口，以及怎样做暂停、审批和排队 |
| [timelines.md](timelines.md) | 几种情况下 Tape 上依次写了什么，在哪里崩溃会怎样 |

## 标记

- **（已定）** 讨论里确认过的规则。
- **（提案）** 建议，还没有确认。都列在[还没确认的写法](#还没确认的写法)里。
- 没有标记的句子只是解释。

## 框架保证什么

- **没有错误的数据。** 一轮处理产生的 Entries 要么全部写入，要么都不写。（已定）
- **崩溃后能恢复。** 状态都从 Tape 重建，没跑完的 Run 接着跑。（已定）
- **不擅自重试。** 内核只写下每个调用的结局，从不自己再跑一次。之后做什么由 Loop 决定。（已定）
- **能停止。** 用户或应用发的停止，任何插件都拦不住。（已定）
- **插件坏了不拖垮内核。** 它崩溃或卡住，影响不到 Agent，停止也照样能用。（已定）
- **不保证记录每个输入。** 写进 Tape 才算收到，在那之前崩溃，由发送方重发。（已定）
- **不保证外部副作用只发生一次。** 这取决于工具和应用。（已定）

内核只在四件事上严格，因为不守就会有错误的数据：改状态要经过 Tape，一组全写或全不写，每个调用一个结局，停止一定有效。其余都给合理的默认，最多警告，后果由应用负责。（已定，[TDR-0002](../tdr/architecture/TDR-0002-strict-only-where-data-would-be-wrong.md)）写错了就跑不起来的配置，启动时就报错，不等到跑起来才发现。

## 三层

| 层 | 负责什么 | 能否替换 |
| --- | --- | --- |
| 内核 | 整组写入 Tape，重建状态，把每个调用从头跑到尾并写下结局，停止一个 Run 或一个调用 | 不能 |
| 默认 Loop 插件 | 什么时候请求模型，什么时候结束 Run，失败或结果不明之后做什么 | 能 |
| 应用 | 暂停、审批、权限、新消息插队还是排队 | 由应用自己写 |

这个分层已定（[TDR-0001](../tdr/architecture/TDR-0001-kernel-loop-application.md)）。

- **内核里没有“暂停”，也不区分模型和工具。** 它们都是调用。
- **默认 Loop 是内核之外的独立实现。** 它只用公开接口，内核不引用它，也不认识模型和 Turn。要靠内核开后门才写得出 Loop，就说明公开接口不够，要补接口。（已定）
- **没有 Loop 也能运行。** 内核照样接收输入、写 Tape、停止和恢复。只是没有人提议新的调用，输入开始的 Run 会一直开着，直到停止。

## 概念

| 概念 | 是什么 | 标记 |
| --- | --- | --- |
| Tape | 只追加的事实日志。每个 Session 一条，只有它的 Agent 能写 | 已定 |
| Entry | 一条记录，写进 Tape 才是事实。位置从 1 递增，写入前是 `nil` | 已定 |
| Session | 从 Tape 算出来的当前状态。相同的 Tape、代码和插件配置得到相同的 Session | 已定 |
| Agent | 持有 Session 的 GenServer，一次处理一条消息 | 已定 |
| 调用 | 运行一次工具，请求模型也是。前台的属于当前 Run，转到后台的属于 Session | 已定 |
| Run | 从第一条输入或调用意图到 `run_finished`。一个 Session 同时只有一个 Run | 已定 |
| Turn | 一次模型请求加上它触发的工具调用。只是 Loop 插件的说法，内核不认识 | 已定 |
| 插件 | 决定下一步，改写、放行或否决，并带来工具。状态放在 Session 上，回调都在 Task 里跑 | 已定 |
| 工具 | 插件带来的 `%Shifu.Tool{}`，每次运行都在自己的 Task 里 | 已定 |

Run 和 Turn 的说法沿用 [Pi](../research/pi-state-hooks-lifecycle.md)。

## 设计走在代码前面的地方

下面这些写进了设计，main 上的代码还没有：

| 设计 | main 上现在 | 在哪里做 |
| --- | --- | --- |
| [改 `assigns`](state.md#改-assigns) 的 `assigned` 和 `Shifu.assign` | 只有 `apply_entry` 能写 `assigns`，Entry 有 7 种 | [#14](https://github.com/fahchen/shifu/pull/14)，还在 review |
| [压缩对话](default-loop.md#压缩对话)和 `message: false` | 默认 Loop 不认 `compacted` | [#16](https://github.com/fahchen/shifu/pull/16)，还在 review |
| [TDR-0002](../tdr/architecture/TDR-0002-strict-only-where-data-would-be-wrong.md) 里放松和收严的各条 | F2 已实现第一批放松；收严和每种 Entry 的 `meta` 仍待后续 PR | F2 (`feat/loosen-kernel`) |
| 读取旧格式的 Entry 时先转换 | 没有这一步。现在只有版本 1 | 还没有安排 |

## 还没确认的写法

决定都已经定了，下面是写代码时才出现的细节，跟着各自的 PR 确认：

- **`assigns` 怎么改。** `assigned` 的内容，以及工具、插件和应用的写法，见[改 `assigns`](state.md#改-assigns)。用它清空对话也算。代码在 [#14](https://github.com/fahchen/shifu/pull/14)。
- **压缩时留下哪些消息，以及 `message: false`。** 见[默认 Loop 的对话](default-loop.md#对话)。代码在 [#16](https://github.com/fahchen/shifu/pull/16)。
- **`needs`。** 插件说明离不开哪些工具，见[启动时](plugins.md#启动时)。
- **写错的撤回只拦应用写的。** 见[对话](default-loop.md#对话)。
- **应用启动的工具被要求等。** 不写，由应用再发，见[应用](application.md)。
- **同一个插件配多次时，Tape 上写哪个名字。** 见[启动时](plugins.md#启动时)。

## 讨论来源

- [设计事件溯源框架](chatgpt-conversation://6b015dfd-3804-83ec-83e3-832d37c18d2c)
- [Run、Turn、异步工具与 Hook 讨论](codex://threads/01a2453d-63be-73c2-b059-f1f01884ae90)，存档在 [docs/sessions](../sessions/01a2453d-63be-73c2-b059-f1f01884ae90.md)
- [DeepSeek Harness Cordis 教程](https://deepseek-harness.github.io/deepseek-harness/develop/cordis-tutorial/)，最初的插件分层参考了它
- [Pi 状态、Hook 与生命周期研究](../research/pi-state-hooks-lifecycle.md)
