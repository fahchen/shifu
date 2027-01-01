---
id: TDR-0054
title: Session 之间用 ID 隔离，等旧进程不占用共用的 supervisor
status: accepted
date: 2027-01-01
summary: 进程的名字由 Session ID 推出，ID 不同就互不相干，不另外加 name 参数，也不给每个测试单独的 Registry。Session 可以直接放在调用方自己的 supervisor 下。等上一个同 ID 的 Session 留下的进程退出，由调用 start_session 的进程来等，不在 Shifu.Sessions 里等。
---

## Context

- 所有 Session 共用 `Shifu.Registry`，用 `Shifu.start_session/1` 启动的还共用 `Shifu.Sessions`。测试大多是 async，也都用这两个，所以要弄清楚它们会不会互相影响。
- 名字是按 Session ID 取的。`Shifu.SessionCase` 给每个测试自己的 ID 和自己的 Tape，没有测试故意共用一个 Session。
- 但 `SessionSupervisor` 被强行杀掉时，会留下还没退出的子进程。下一个同 ID 的在 `init` 里等它们，每个最多 5 秒。`init` 跑在 `Shifu.Sessions` 的 `start_child` 里，这段时间别的 Session 都启动不了。实测，另一个 Session 平时不到 1 毫秒就启动，这时等了 4956 毫秒。
- 这不只是测试的问题。应用里一个 Session 退出得慢，也会这样拖住别的。

## Options

**怎样隔离**

1. **靠 Session ID。** 现在就是这样，不用加接口。代价是 ID 必须唯一，测试里不能写死同一个。
2. **`start_link` 再收一个 `name`。** 这是常见的 OTP 写法。但 Session 是一棵子树，里面的进程要按名字互相找到，只给最外面的起名字不够，里面的名字还是要从 ID 推出来。
3. **每个测试一个 `Registry`。** 隔离得最彻底。但 `Shifu.thread/1`、`Shifu.Plugin.name/2` 和内核里找进程的地方都要知道用哪一个，只为测试不值得。

**测试里的 Session 放在哪里**

1. **默认用 `Shifu.start_session/1`，需要时放在测试自己的 supervisor 下。** 测试走的路和应用一样。
2. **全部放在测试自己的 supervisor 下。** 不碰 `Shifu.Sessions`。但 `Shifu.close_session/1` 对这样的 Session 返回 `{:error, :not_found}`，关掉再启动的测试都要改。`Shifu.Sessions` 自己的问题也测不出来了。

**在哪里等旧进程退出**

1. **在调用 `start_session` 的进程里。** 只有要启动这个 Session 的人在等。
2. **在 `init` 里。** 写法简单，但拖住同一个 supervisor 下的所有 Session。

## Decision

都选 1，2027-01-01 确定。

- 不加 `name` 参数。要让 Session 跟着自己的 supervisor 走，用已有的 `{Shifu, options}`，测试里是 `start_supervised!({Shifu, options})`。
- 调用方先等旧进程退出，再调用 `start_child`。`init` 里的等待留着兜底：调用方等完以后，还可能有别人抢先启动同一个 ID 又被杀掉。

## Consequences

- 等待已经挪到调用方。`plugin_processes_test.exs` 里有测试守着：一个 Session 在等旧进程时，另一个能马上启动。
- 等待会杀掉拖得太久的进程，所以先查出旧进程的 pid，再确认这个 ID 没有 Session 开着。反过来查，可能杀掉别人刚启动的。
- 会启动 Session 的测试要用唯一的 ID。`readme_test.exs` 和 `tape/jsonl_test.exs` 都是 async，原来都用 `"s_1"`，后一个已经改掉。
- `capture_log` 在 async 测试里也会收到别的测试的日志，ID 隔离不了它。断言日志时要带上 Session ID，或别的只有这个测试才有的内容。
- 放在自己 supervisor 下的 Session，等旧进程时仍会拖住那个 supervisor。
