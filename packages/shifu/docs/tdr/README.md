# 技术决策记录（TDR）

每份写一个已经确定的决策：背景、比较过的方案、选了什么、代价是什么。设计现在是什么样，写在[设计总览](../architecture/README.md)里。

- **只写已经确定的。** 还是提案的规则，在设计里标（提案），确定后再写进来或补一份。
- **写法。** 文件放在 `docs/tdr/<领域>/`，编号不分领域，一直往下排，每个包各排各的。自带的插件的在[那边](../../../shifu_plugins/docs/tdr/README.md)。开头的 `summary` 是结论，正文依次是 Context、Options、Decision、Consequences。
- **改决定时，** 写一份新的，把旧的那份里仍然成立的理由移过来，再删掉旧的。旧的在 Git 历史里。

## 架构

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0001](architecture/TDR-0001-kernel-loop-application.md) | Shifu 只做基础框架，分内核、默认 Loop 和应用三层 | 2026-12-23 |
| [TDR-0002](architecture/TDR-0002-strict-only-where-data-would-be-wrong.md) | 内核只在数据会出错的地方严格，其余给默认 | 2026-12-25 |
| [TDR-0005](architecture/TDR-0005-typed-structor.md) | 用 typed_structor 定义结构 | 2026-12-25 |
| [TDR-0024](architecture/TDR-0024-every-retry-has-a-limit.md) | 每种重试都有上限，到了就往上交 | 2026-12-28 |
| [TDR-0025](architecture/TDR-0025-give-up-the-session-and-tell.md) | 放弃的 Session 由应用再启动，停下时要让应用知道 | 2026-12-28 |
| [TDR-0026](architecture/TDR-0026-one-thread-per-line.md) | 一条线一个 Thread，协调、保存状态和写 Tape 合在一起 | 2026-12-31 |
| [TDR-0035](architecture/TDR-0035-isolate-by-session-id.md) | Session 之间用 ID 隔离，等旧进程不占用共用的 supervisor | 2027-01-01 |
| [TDR-0036](architecture/TDR-0036-two-packages.md) | 内核和自带的插件分成两个包 | 2027-01-01 |
| [TDR-0037](architecture/TDR-0037-options-have-a-schema.md) | 每组选项都有 schema，用 NimbleOptions 检查 | 2027-01-02 |

## Tape

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0003](tape/TDR-0003-log-of-facts-without-cursor.md) | Tape 只记录事实，没有消费进度，写进去才算收到 | 2026-12-23 |
| [TDR-0004](tape/TDR-0004-one-word-entry.md) | 只用 Entry 一个词，写入前后是同一个结构 | 2026-12-23 |
| [TDR-0006](tape/TDR-0006-application-ids-for-deduplication.md) | 应用发来的都带 ID 去重，收过的 ID 全部留着 | 2026-12-24 |
| [TDR-0007](tape/TDR-0007-jsonl-with-erlang-term.md) | 文件存储用 JSON Lines，每行带 Erlang term，以 term 为准 | 2026-12-25 |
| [TDR-0019](tape/TDR-0019-refuse-unknown-versions.md) | 读到不认识的 Entry 版本就报错，不做转换 | 2026-12-26 |
| [TDR-0022](tape/TDR-0022-lines-on-one-tape.md) | fork 和主线写在同一份 Tape 上，用线区分，只带回结论 | 2026-12-27 |
| [TDR-0023](tape/TDR-0023-rewind-takes-back-the-whole-state.md) | rewind 退整个状态，应用和模型用同一个 | 2026-12-27 |
| [TDR-0028](tape/TDR-0028-each-line-writes-its-own.md) | 每条线自己编号，自己写 | 2026-12-31 |

## 调用

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0008](calls/TDR-0008-one-outcome-per-call.md) | 每个调用只有一个结局，共六种 | 2026-12-25 |
| [TDR-0009](calls/TDR-0009-ask-before-writing-the-intent.md) | 先问插件，再写入意图，轮到时才启动 | 2026-12-23 |
| [TDR-0010](calls/TDR-0010-foreground-and-background.md) | 调用分前台和后台，后台的单独停 | 2026-12-23 |
| [TDR-0011](calls/TDR-0011-stop.md) | 停止不问插件，盖住它之前的一切，按真实结果记录 | 2026-12-25 |
| [TDR-0029](calls/TDR-0029-one-model-request-per-run.md) | 一个 Run 是一次模型请求加上它的工具，有开始也有结束 | 2026-12-31 |
| [TDR-0030](calls/TDR-0030-one-way-in.md) | 外面来的只有一个入口，叫 push，都排队 | 2026-12-31 |
| [TDR-0031](calls/TDR-0031-retry-by-kind.md) | 按种类决定重试几次，都由 Plugin 去做 | 2026-12-31 |
| [TDR-0032](calls/TDR-0032-an-unfinished-run-goes-on.md) | 没结束的 Run 接着跑，连续崩溃才放弃 | 2026-12-31 |
| [TDR-0033](calls/TDR-0033-every-task-belongs-to-a-run.md) | 工具的 Task 属于一个 Run，后台的归常驻的 background Run | 2026-12-31 |
| [TDR-0034](calls/TDR-0034-an-idle-fork-can-go-on.md) | fork 空闲时告诉开它的那条线，还能接着做 | 2026-12-31 |
| [TDR-0038](calls/TDR-0038-every-line-writes-that-it-is-closed.md) | 关一个 fork 从最下面开始，每条线都写自己的 `fork_closed` | 2027-01-02 |

## 插件

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0012](plugins/TDR-0012-no-lifecycle-hooks.md) | 不要生命周期 Hook，插件看 Session 上的状态决定 | 2026-12-23 |
| [TDR-0013](plugins/TDR-0013-six-optional-callbacks.md) | 一个 behaviour，六个回调，都可以不写 | 2026-12-25 |
| [TDR-0014](plugins/TDR-0014-change-first-then-check.md) | 写入前先全部改完，再检查，附加的也走一遍全部插件 | 2026-12-25 |
| [TDR-0015](plugins/TDR-0015-assign-through-the-tape.md) | 工具、插件和应用都能改 assigns，但要经过 Tape | 2026-12-25 |
| [TDR-0020](plugins/TDR-0020-plugin-and-alias.md) | 同一个插件配多次时用别名区分，Tape 上插件和别名都记 | 2026-12-26 |
| [TDR-0021](plugins/TDR-0021-plugin-list-on-the-tape.md) | 插件列表写进 Tape，运行时能加、改、去掉 | 2026-12-27 |
| [TDR-0027](plugins/TDR-0027-the-plugin-runs-every-execution.md) | 每个插件一个 Plugin 进程，管它的每一次执行 | 2026-12-31 |

## 工具

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0016](tools/TDR-0016-plugins-bring-plain-functions.md) | 工具由插件带来，只是普通函数，调用由内核来跑 | 2026-12-25 |
| [TDR-0017](tools/TDR-0017-json-schema-checked-by-the-kernel.md) | 工具的参数和结果用 JSON Schema，由内核用 JSV 检查 | 2026-12-25 |
| [TDR-0018](tools/TDR-0018-streamed-output-is-not-kept.md) | 流式输出只给人看，不写进 Tape | 2026-12-25 |
