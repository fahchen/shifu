---
id: TDR-0043
title: 每个插件自己启动它的进程，child_spec 坏了只停这个插件
status: superseded
date: 2026-12-28
summary: child_spec 不再在 PluginManager 里算。每个插件用一个临时的进程启动自己的子进程，写坏的或卡住的只影响它自己，记 :stopped 并通知，start_session 照样成功。改选项时先停旧的，再启动新的。
---

被 [TDR-0045](TDR-0045-the-plugin-runs-every-execution.md) 取代：插件自带的进程由它的 `Plugin` 启动，写坏了仍只停它自己。

## Context

- `child_spec/1` 是插件的代码，却在 `PluginManager` 里跑，外面包着 `rescue`。它卡住，整条线就停在 `:starting`，`close_session` 也没有回答。
- 子进程的 `start_link` 也由 `PluginManager` 等着，一个慢的挡住所有改动。
- 协调的进程不该跑可能慢或会崩溃的代码（[TDR-0038](../architecture/TDR-0038-coordinate-or-work.md)）。

## Options

**在哪里算**

1. **每个插件一个临时的进程，算 `child_spec`，再启动子进程。** 坏了就是它崩溃，`PluginManager` 收到 `:DOWN`。不用 `rescue`。代价是 `start_session` 返回时还不知道写没写坏。
2. **放在问 `init` 的那个 Task 里算。** 写坏了启动失败，早发现。但启动还是由 `PluginManager` 等着。

**写坏了怎么办**

1. **只停这个插件，记 `:stopped`，通知应用。** 和子进程起不来一样。
2. **`start_session` 失败。** 早发现，和以前一样。但一个插件的进程写坏了，整个 Session 都用不了。

**改选项时，新的写坏了**

1. **先停旧的，再启动新的。** 两份从不同时在跑。写坏了的话，旧的已经没了。
2. **新的算好了才停旧的。** 旧的能留着。但 `child_spec` 可能依赖旧的已经退出，比如同一个端口。

## Decision

都选 1，2026-12-28 确定。

仍然按列表的顺序，一个插件好了才轮到下一个，所以后面的能用前面的进程。定义没变的子进程接着跑，不停。

改了 [TDR-0002](../architecture/TDR-0002-strict-only-where-data-would-be-wrong.md) 里“启动时的早报错都留下”的一处：`children` 写坏了不再让启动失败。

## Consequences

- 应用要看 `{:plugin_processes_failed, plugin, reason}` 或 `status`，才知道 `child_spec` 写坏了。
- 改选项时 `update_plugin` 回 `:ok`，只表示新列表写进了 Tape。
- 关闭时正在启动的那个插件马上结束，不等它。监督进程在启动子进程时谁也不理，所以由 `PluginStarter` 强行结束它。
- 卡住的插件会挡住后面的，所以启动它的全部进程最多用 `init_timeout`，默认 30 秒，和问 `init` 一样，超时就停这个插件（提案）。
