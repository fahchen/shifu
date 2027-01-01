# 技术决策记录（TDR）

每份写一个已经确定的决策：背景、比较过的方案、选了什么、代价是什么。设计现在是什么样，写在[设计总览](../architecture/README.md)里。

- **只写已经确定的。** 还是提案的规则，在设计里标（提案），确定后再写进来或补一份。
- **写法。** 文件放在 `docs/tdr/<领域>/`，编号不分领域，一直往下排。开头的 `summary` 是结论，正文依次是 Context、Options、Decision、Consequences。
- **改决定时，** 写一份新的，旧的把 `status` 改成 `superseded`，并链接到新的那份。再把它移到最后一张表。2026-12-26 之前的反复，直接写在同一份里。

## 架构

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0001](architecture/TDR-0001-kernel-loop-application.md) | Shifu 只做基础框架，分内核、默认 Loop 和应用三层 | 2026-12-23 |
| [TDR-0002](architecture/TDR-0002-strict-only-where-data-would-be-wrong.md) | 内核只在数据会出错的地方严格，其余给默认 | 2026-12-25 |
| [TDR-0005](architecture/TDR-0005-typed-structor.md) | 用 typed_structor 定义结构 | 2026-12-25 |
| [TDR-0041](architecture/TDR-0041-every-retry-has-a-limit.md) | 每种重试都有上限，到了就往上交 | 2026-12-28 |
| [TDR-0042](architecture/TDR-0042-give-up-the-session-and-tell.md) | 放弃的 Session 由应用再启动，停下时要让应用知道 | 2026-12-28 |
| [TDR-0044](architecture/TDR-0044-one-thread-per-line.md) | 一条线一个 Thread，协调、保存状态和写 Tape 合在一起 | 2026-12-31 |
| [TDR-0054](architecture/TDR-0054-isolate-by-session-id.md) | Session 之间用 ID 隔离，等旧进程不占用共用的 supervisor | 2027-01-01 |

## Tape

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0003](tape/TDR-0003-log-of-facts-without-cursor.md) | Tape 只记录事实，没有消费进度，写进去才算收到 | 2026-12-23 |
| [TDR-0004](tape/TDR-0004-one-word-entry.md) | 只用 Entry 一个词，写入前后是同一个结构 | 2026-12-23 |
| [TDR-0006](tape/TDR-0006-application-ids-for-deduplication.md) | 应用发来的都带 ID 去重，收过的 ID 全部留着 | 2026-12-24 |
| [TDR-0007](tape/TDR-0007-jsonl-with-erlang-term.md) | 文件存储用 JSON Lines，每行带 Erlang term，以 term 为准 | 2026-12-25 |
| [TDR-0027](tape/TDR-0027-refuse-unknown-versions.md) | 读到不认识的 Entry 版本就报错，不做转换 | 2026-12-26 |
| [TDR-0032](tape/TDR-0032-lines-on-one-tape.md) | fork 和主线写在同一份 Tape 上，用线区分，只带回结论 | 2026-12-27 |
| [TDR-0035](tape/TDR-0035-rewind-takes-back-the-whole-state.md) | rewind 退整个状态，应用和模型用同一个 | 2026-12-27 |
| [TDR-0046](tape/TDR-0046-each-line-writes-its-own.md) | 每条线自己编号，自己写 | 2026-12-31 |

## 调用

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0008](calls/TDR-0008-one-outcome-per-call.md) | 每个调用只有一个结局，共六种 | 2026-12-25 |
| [TDR-0010](calls/TDR-0010-ask-before-writing-the-intent.md) | 先问插件，再写入意图，轮到时才启动 | 2026-12-23 |
| [TDR-0011](calls/TDR-0011-foreground-and-background.md) | 调用分前台和后台，后台的单独停 | 2026-12-23 |
| [TDR-0012](calls/TDR-0012-stop.md) | 停止不问插件，盖住它之前的一切，按真实结果记录 | 2026-12-25 |
| [TDR-0030](calls/TDR-0030-background-of-a-single-call.md) | 单个调用用自己的 background 指定后台，内核在写入前补全 | 2026-12-27 |
| [TDR-0037](calls/TDR-0037-a-read-is-a-recorded-call.md) | 每次读密钥和变量都是一次记在 Tape 上的调用，密钥的值不放进结果 | 2026-12-27 |
| [TDR-0047](calls/TDR-0047-one-model-request-per-run.md) | 一个 Run 是一次模型请求加上它的工具，有开始也有结束 | 2026-12-31 |
| [TDR-0048](calls/TDR-0048-one-way-in.md) | 外面来的只有一个入口，叫 push，都排队 | 2026-12-31 |
| [TDR-0049](calls/TDR-0049-retry-by-kind.md) | 按种类决定重试几次，都由 Plugin 去做 | 2026-12-31 |
| [TDR-0051](calls/TDR-0051-an-unfinished-run-goes-on.md) | 没结束的 Run 接着跑，连续崩溃才放弃 | 2026-12-31 |
| [TDR-0052](calls/TDR-0052-every-task-belongs-to-a-run.md) | 工具的 Task 属于一个 Run，后台的归常驻的 background Run | 2026-12-31 |
| [TDR-0053](calls/TDR-0053-an-idle-fork-can-go-on.md) | fork 空闲时告诉开它的那条线，还能接着做 | 2026-12-31 |

## 插件

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0014](plugins/TDR-0014-no-lifecycle-hooks.md) | 不要生命周期 Hook，插件看 Session 上的状态决定 | 2026-12-23 |
| [TDR-0015](plugins/TDR-0015-six-optional-callbacks.md) | 一个 behaviour，六个回调，都可以不写 | 2026-12-25 |
| [TDR-0016](plugins/TDR-0016-change-first-then-check.md) | 写入前先全部改完，再检查，附加的也走一遍全部插件 | 2026-12-25 |
| [TDR-0018](plugins/TDR-0018-assign-through-the-tape.md) | 工具、插件和应用都能改 assigns，但要经过 Tape | 2026-12-25 |
| [TDR-0028](plugins/TDR-0028-plugin-and-alias.md) | 同一个插件配多次时用别名区分，Tape 上插件和别名都记 | 2026-12-26 |
| [TDR-0031](plugins/TDR-0031-plugin-list-on-the-tape.md) | 插件列表写进 Tape，运行时能加、改、去掉 | 2026-12-27 |
| [TDR-0045](plugins/TDR-0045-the-plugin-runs-every-execution.md) | 每个插件一个 Plugin 进程，管它的每一次执行 | 2026-12-31 |
| [TDR-0050](plugins/TDR-0050-redact-until-idle.md) | 密钥读过以后，遮到空闲为止 | 2026-12-31 |

## 工具

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0019](tools/TDR-0019-plugins-bring-plain-functions.md) | 工具由插件带来，只是普通函数，调用由内核来跑 | 2026-12-25 |
| [TDR-0020](tools/TDR-0020-json-schema-checked-by-the-kernel.md) | 工具的参数和结果用 JSON Schema，由内核用 JSV 检查 | 2026-12-25 |
| [TDR-0021](tools/TDR-0021-streamed-output-is-not-kept.md) | 流式输出只给人看，不写进 Tape | 2026-12-25 |

## Loop 和模型

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0022](loop/TDR-0022-ask-when-something-is-unseen.md) | 有模型没看过的内容，就请求模型 | 2026-12-23 |
| [TDR-0024](loop/TDR-0024-compaction-plugin-decides-loop-replaces.md) | 压缩对话由单独的插件决定，由 Loop 替换消息 | 2026-12-25 |
| [TDR-0025](loop/TDR-0025-openai-compatible-first.md) | 先接 OpenAI 兼容接口，HTTP 用 Req | 2026-12-25 |

## 已经被取代的

正文保留当时的说法和名字，只用来查为什么改，不是现在的规则。

| 编号 | 当时的决策 | 现在看 |
| --- | --- | --- |
| [TDR-0009](calls/TDR-0009-tape-position-as-call-id.md) | 用 Tape 上的位置作调用 ID | [TDR-0046](tape/TDR-0046-each-line-writes-its-own.md) |
| [TDR-0013](calls/TDR-0013-local-tasks-survive-the-agent.md) | Agent 崩溃时，本地任务接着跑 | [TDR-0044](architecture/TDR-0044-one-thread-per-line.md) |
| [TDR-0017](plugins/TDR-0017-plugins-run-in-tasks.md) | 插件在 Task 里跑，坏了默认停住新的调用 | [TDR-0045](plugins/TDR-0045-the-plugin-runs-every-execution.md) |
| [TDR-0023](loop/TDR-0023-the-model-decides-after-a-failure.md) | 失败之后由 Loop 决定，默认交给模型 | [TDR-0049](calls/TDR-0049-retry-by-kind.md) |
| [TDR-0026](tape/TDR-0026-rebuild-when-the-tape-cannot-be-written.md) | 写不进 Tape 时，Agent 不退出，原地重建 | [TDR-0046](tape/TDR-0046-each-line-writes-its-own.md) |
| [TDR-0029](calls/TDR-0029-calls-of-the-application.md) | 应用启动工具也走 shifu，被要求等就不写，由应用再发 | [TDR-0048](calls/TDR-0048-one-way-in.md) |
| [TDR-0033](calls/TDR-0033-number-in-the-line-as-call-id.md) | 用线上的编号作调用 ID | [TDR-0046](tape/TDR-0046-each-line-writes-its-own.md) |
| [TDR-0034](architecture/TDR-0034-a-process-per-branch.md) | 每条分支一个独立的进程，挂在 Agent 下面 | [TDR-0044](architecture/TDR-0044-one-thread-per-line.md) |
| [TDR-0036](plugins/TDR-0036-a-plugin-reads-and-redacts-secrets.md) | 密钥和变量统一起名字，由一个插件用时读取，只遮当前 Run 读过的 | [TDR-0050](plugins/TDR-0050-redact-until-idle.md) |
| [TDR-0038](architecture/TDR-0038-coordinate-or-work.md) | 按 Session 组织进程，协调和干活分开 | [TDR-0044](architecture/TDR-0044-one-thread-per-line.md) |
| [TDR-0039](architecture/TDR-0039-a-supervisor-per-line.md) | 主线也是一条分支，每条线自带一整套进程 | [TDR-0044](architecture/TDR-0044-one-thread-per-line.md) |
| [TDR-0040](calls/TDR-0040-send-first-learn-later.md) | 发输入先返回，写进 Tape 再告诉发送的人 | [TDR-0048](calls/TDR-0048-one-way-in.md) |
| [TDR-0043](plugins/TDR-0043-each-plugin-starts-its-own-processes.md) | 每个插件自己启动它的进程，child_spec 坏了只停这个插件 | [TDR-0045](plugins/TDR-0045-the-plugin-runs-every-execution.md) |
