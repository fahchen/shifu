# 内核

内核在每条线上只有三种进程：`Thread`、`Run` 和 `Plugin`。它们都是普通的 GenServer，没有手写的 `receive`，彼此只发消息。可能慢或会崩溃的代码都在 `Task` 里跑。整棵树见[进程](processes.md)。

## 写一组 Entry

一条输入、一个提议或一个结局，变成一组 Entry，整组写进 Tape：

```text
Run 拿到一条，和这条线现在的 Session
  → 检查，变成一组 Entry
  → 每条依次过一遍插件，每一步都由那个插件的 Plugin 开 Task 来跑：
       prepare_entry    所有插件按顺序改写，或附加 custom 和 assigned。
                        附加的也从第一个插件开始走一遍
       revise_entry     写了它的插件倒着再改一次，不能附加
       检查参数          内核对照工具的 schema 检查一次
       check_entry      所有插件检查将要写入的内容，包括附加的
       apply_entry      在草稿 Session 上更新，所以后一条看得到前一条
  → 整组交给 Thread，带上算的时候这条线写到哪里
  → Thread 追加到 Tape，换上新的 Session，通知订阅的人，回复 Run
```

- **一条消息，一组写入。** 要么全写，要么都不写，中间没有任何外部动作。（已定，[TDR-0003](../tdr/tape/TDR-0003-log-of-facts-without-cursor.md)）
- **先在草稿上算。** 没写成就整个丢掉，外面看不到。（已定）
- **算好之后这条线又写了别的，就重算。** 比如中间来了停止，或后台的结局。`Thread` 拒绝过期的那一组，重新算一遍。别的线写了什么不影响。（已定）
- **没有 Run 时也能写。** 后台的结局、`append` 和 `assign` 可能在没有 Run 时到。`Thread` 开一个 Task，走同样的几步。`Thread` 自己不跑插件的代码。（提案）
- **先写意图，再启动。** 调用先写进 Tape，再交给 `Plugin`。（已定，[TDR-0010](../tdr/calls/TDR-0010-ask-before-writing-the-intent.md)）
- **停止不走这条路。** 不问插件，见[停止](calls.md#停止)。（已定）
- **内核自己写的，只走 `apply_entry`。** 停止、`run_started`、`run_finished`、`forked`、`rewound`、`fork_finished` 和 `configured`。（已定）

`Thread` 一次只处理一条消息，只在写 Tape 时停着等。Run 在跑、插件在答时，它照样回应 `status` 和停止。

## 写入失败

- **`Thread` 不退出，隔一会儿再试。** 不知道写没写成，所以先从 Tape 读出这条线实际写到哪里，再决定要不要重写。正在跑的 Run 和 Task 照跑，它们的结果先等着。（已定，[TDR-0046](../tdr/tape/TDR-0046-each-line-writes-its-own.md)）
- **满 1 分钟就放弃。** 通知应用，结束整个 Session，见[放弃 Session](processes.md#放弃-session)。（已定）
- **存储恢复之前，不收新的输入。** 发送的人收到错误，要重发。（已定）
- **停止仍然有效。** 它盖住的进程马上结束。停止先记在内存里，存储恢复后最先写。应用这时收到的是错误，要用同一个 ID 再发，直到收到 `:ok`。（已定，[TDR-0012](../tdr/calls/TDR-0012-stop.md)）
- **写的时候 `Thread` 停着等。** 所以[适配器](tape.md#存储)必须自己带时限，不能一直不返回。（已定）
- **两个节点误开同一个 Session。** 每条线都会抢写，后写的收到冲突。Tape 不会乱，但两边都做不成事。同一个节点上不会发生，因为名字只能登记一次。（已定）

## 恢复

`Thread` 每次启动都这样做，不管是第一次、崩溃以后，还是节点重启：

1. 读出 Tape，从 Snapshot 或开头重放这条线的[路径](tape.md#几条线)，得到 Session。
2. 没有结局的调用，记 `unknown`，内容是 `:lost`。正在停止的记 `cancelled`。不自动重跑。已经开起来的 fork，开它的调用不算丢，这里不写，见第 4 步。（已定）
3. 没有结束的 Run，补写 `run_finished`。Tape 上已经有停这个 Run 的 `stop_requested`，`status` 就是 `:cancelled`，否则是 `:aborted`。（已定）
4. 没做完的 fork 开回来，它们各自恢复。已经写下结论、但开它的线还没收到的，补上。（已定）
5. 之后和平时一样，由 Loop 决定要不要开下一个 Run，见[什么时候开](runs.md#什么时候开)。

- **重放由一个 Task 做，** 按顺序跑完所有插件的 `apply_entry`，不为每条 Entry 每个插件各开一个。不然一条长的 Tape 要复制几十万次 Session。（提案）
- **写下意图之后、启动之前崩溃，** 分不清启动过没有，也记 `:lost`。（已定）
- **停止不会因为崩溃而失效。** 第 3 步补成 `:cancelled` 的，和平时停止一样，不接着开新的 Run，第 2 步补写的结局也不算新的。（已定）
- **还没写进 Tape 的都没了。** 排队的输入由发送的人重发，见[排队](runs.md#排队)。插件定的等待时间重新问。

## 旁边的事

- **空闲的 Session 少占内存。** `Thread` 和 `Plugin` 15 秒没有消息就休眠。
- **所有 Session 共用一个 `Registry`。** 它的名字必须是 atom，每个 Session 建一个，这些 atom 永远不会释放。（已定）
- **插件自带的进程要自己重新订阅。** `Thread` 恢复时它们也一起重来，启动后从上次的位置接着读。
