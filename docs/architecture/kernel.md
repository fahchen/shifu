# 内核

内核在每条线上只有三种进程：`Thread`、`Run` 和 `Plugin`。`Run` 有两个：前台的，和常驻的 background Run。它们都是普通的 GenServer，没有手写的 `receive`，彼此只发消息。可能慢或会崩溃的代码都在 `Task` 里跑。整棵树见[进程](processes.md)。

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
- **没有前台 Run 时也能写。** 后台的结局由 background Run 走同样的几步。`append` 和 `assign` 不属于哪个 Run，`Thread` 开一个 Task 来走。`Thread` 自己不跑插件的代码。（提案）
- **先写意图，再启动。** 调用先写进 Tape，再交给 `Plugin`。（已定，[TDR-0010](../tdr/calls/TDR-0010-ask-before-writing-the-intent.md)）
- **停止不走这条路。** 不问插件，见[停止](calls.md#停止)。（已定）
- **内核自己写的，只走 `apply_entry`。** 停止、`run_started`、`run_finished`、`forked`、`rewound`、`fork_finished` 和 `configured`。（已定）`closed` 连 `apply_entry` 也不走，因为写它时插件已经停了；下次重放时插件看得到它。（提案）

`Thread` 一次只处理一条消息，只在写 Tape 时停着等。Run 在跑、插件在答时，它照样回应 `status` 和停止。

## 写入失败

- **`Thread` 不退出，隔一会儿再试。** 不知道写没写成，所以先从 Tape 读出这条线实际写到哪里，再决定要不要重写。正在跑的 Run 和 Task 照跑，它们的结果先等着。（已定，[TDR-0046](../tdr/tape/TDR-0046-each-line-writes-its-own.md)）
- **满 1 分钟就放弃。** 通知应用，结束整个 Session，见[放弃 Session](processes.md#放弃-session)。（已定）
- **存储恢复之前，不收新的输入。** 发送的人收到错误，要重发。（已定）
- **停止仍然有效。** 它盖住的进程马上结束。停止先记在内存里，存储恢复后最先写。应用这时收到的是错误，要用同一个 ID 再发，直到收到 `:ok`。（已定，[TDR-0012](../tdr/calls/TDR-0012-stop.md)）
- **写的时候 `Thread` 停着等。** 所以[适配器](tape.md#存储)必须自己带时限，不能一直不返回。（已定）
- **两个节点误开同一个 Session。** 每条线都会抢写，后写的收到冲突。Tape 不会乱，但两边都做不成事。同一个节点上不会发生，因为名字只能登记一次。（已定）

## 恢复

恢复就是接着做，不把缺的补上，只有断掉的后台调用例外。有 `run_started`、没有 `run_finished`，说明这个 Run 还没结束，所以还是它，接着跑。（已定，[TDR-0051](../tdr/calls/TDR-0051-an-unfinished-run-goes-on.md)）

`Thread` 每次启动都这样做，不管是第一次、崩溃以后，还是节点重启：

1. 读出 Tape，从 Snapshot 或开头重放这条线的[路径](tape.md#几条线)，得到 Session。
2. 启动插件，把没做完的 fork 开回来，它们各自恢复。（已定）
3. 有没结束的 Run，就写一条 `run_restarted`，让它[接着跑](runs.md#崩溃以后接着跑)。没有就照平时看要不要[开下一个](runs.md#什么时候开)。（已定）
4. 开 background Run。它给断掉的后台调用各补一条结局，每个只补一次。（已定）写了 `max_retries` 的重跑。

- **没有结局的前台调用，不写结局。** `Thread` 启动时，之前在跑的都没了，算 `unknown`，由内核在 Session 里算出来，见[没有结局的](calls.md#没有结局的)。（提案）
- **内容要写全。** fork 的结论和交代的话是内容，不是结局，所以还没写的照样写，见 [fork](forks.md#带回结论)。（已定）
- **重放由一个 Task 做，** 按顺序跑完所有插件的 `apply_entry`，不为每条 Entry 每个插件各开一个。不然一条长的 Tape 要复制几十万次 Session。（提案）
- **还没写进 Tape 的都没了。** 排队的输入由发送的人重发，见[排队](runs.md#排队)。插件定的等待时间重新问。

### 还没有答案的

- **后台调用重跑过几次，记在哪里。** 写了 `max_retries` 的后台工具，节点崩溃后会重跑，但 background Run 不写 `run_restarted`，Tape 上数不出次数。比如一个测试每次都用光内存、弄垮节点，就会一直重跑下去。
- **两次之间等多久。** supervisor 马上重启，外面的服务只断一秒，也可能用完全部次数。

## 旁边的事

- **空闲的 Session 少占内存。** `Thread` 和 `Plugin` 15 秒没有消息就休眠。
- **所有 Session 共用一个 `Registry`。** 它的名字必须是 atom，每个 Session 建一个，这些 atom 永远不会释放。（已定）
- **插件自带的进程要自己重新订阅。** `Thread` 恢复时它们也一起重来，启动后从上次的位置接着读。
