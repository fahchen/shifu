---
id: TDR-0041
title: 每种重试都有上限，到了就往上交
status: accepted
date: 2026-12-28
summary: 进程不在自己里面一直重试，也不全靠 supervisor 立刻重启。由监视它的进程隔一会儿再试，到了上限就往上交。存储 1 分钟，插件的回调和 init 各 5 次。插件坏到上限，默认跳过它照跑，标了 :fail_run 的让这个 Run 失败。
---

## Context

- 存储、插件的回调和 `init` 坏了以后，内核都一直重试，没有上限。应用只看到越来越稀的通知，不知道什么时候该动手。
- 坏掉的插件默认停住这条线所有新的调用（[TDR-0017](../plugins/TDR-0017-plugins-run-in-tasks.md)）。一个只记笔记的插件坏了，整个 Session 也一直停着。
- 分支启动不了时，不声不响地一直再试，开它的调用等不到结局。
- 只靠 supervisor 也不行。它立刻重启，几毫秒就用完次数。在草稿里试过：`init` 一直坏，或存储断开，14 毫秒内整个 Session 就没了，存储停几秒也会停掉跑了几小时的工具。

## Options

**谁来重试**

1. **监视它的进程隔一会儿再试，有上限，到了往上交。** 存储停几秒没事，坏久了也有结果。代价是内核要自己数次数。
2. **全部交给 supervisor。** 代码最少。但立刻重启，短的故障也会结束整个 Session。
3. **一直重试，应用自己看通知。** 和以前一样。没有人看通知，就一直停着。

**插件的回调坏到上限**

1. **默认跳过它照跑，插件能标成让这个 Run 失败。** 大多数插件坏了不影响把事做完，把关的自己写上标记。代价是忘了写标记，把关的坏了也会照跑。
2. **一直停住新的调用。** 最安全。但任何一个小插件都能停住整个 Session。
3. **默认让 Run 失败。** 安全，也有结果。但一个只记笔记的插件坏了，每个 Run 都做不成。

## Decision

都选 1，2026-12-28 确定。

- 重试由监视的进程或上面的 supervisor 负责，应用不参与，直到整个 Session 被放弃，见 [TDR-0042](TDR-0042-give-up-the-session-and-tell.md)。
- 存储连续坏满 1 分钟放弃 Session，固定，不做选项。
- 回调在第一次之后再试 5 次，约 6 秒。`init` 一共 5 次，约 3 秒。
- 插件用 `on_crash` 标，默认 `:skip`，把关的写 `:fail_run`。应用配置时写的为准。
- `Shifu.Secrets` 和 `Shifu.DefaultLoop` 标 `:fail_run`。`Shifu.Model` 和把关的例子也标（提案）。
- 分支启动不了，开它的调用马上记 `error`，不再试。

各种情况见[重试的上限](../../architecture/processes.md#重试的上限)和[坏了以后照跑，还是让 Run 失败](../../architecture/plugins.md#坏了以后照跑还是让-run-失败)。

取代 [TDR-0017](../plugins/TDR-0017-plugins-run-in-tasks.md) 里的“坏了怎么办”，和 [TDR-0026](../tape/TDR-0026-rebuild-when-the-tape-cannot-be-written.md) 里没有上限的重建。

## Consequences

- 忘了写标记的审批插件，坏了 6 秒后没批准的调用会执行。所以有 `check_entry` 或 `revise_entry` 却没写标记的，启动时警告，但只写在日志里（提案）。
- 以前的 `on_crash: :skip` 第一次坏就跳过，现在也先试 5 次。
- 以前的默认值 `:stop` 去掉。Tape 上的旧列表里写着它的，读成 `:fail_run`，因为那时坏了不会放行。
- 次数按插件和 Entry 的种类分开数。不然别的调用一直成功，坏的那个就永远数不到上限。
- `init` 的结果 `Branch` 留着，所以只有 `PluginManager` 重启时不用再问，坏掉的 `init` 影响不到正在跑的 Session。
