# 时间线

几种情况下，Tape 上依次写了什么，在哪里崩溃会怎样。规则在别的文件里，这里只是把它们走一遍。

都在主线上，数字是编号，1 是插件列表。提交前崩溃，就等于上一行的状态，所以表里只写提交后崩溃。这里的崩溃指整个节点崩溃后重启，`Thread` 自己崩溃也一样：没结束的 Run 先写一条 `run_restarted`，后面的编号顺延。表里只写它接着做什么。工具都没有写 `max_retries`。

## 两个 Run，中间跑一次工具

用户问“这个函数在哪定义？”

| 编号 | 写入 | 这里崩溃，恢复后 |
| --- | --- | --- |
| 2 | `run_started` `:model` | 没有要做的，Run 2 正常结束。输入还没写进 Tape，发送方收到错误，重发，进下一个 Run |
| 3 | `input_received` | 请求模型。发送方重发会被输入 ID 挡住 |
| 4 | `call_requested` 模型 | 重新发这次请求，还是调用 4 |
| 5 | `call_finished` 4，要求搜索 | 创建搜索 |
| 6 | `call_requested` 搜索 | 6 算 `unknown`，不写。Run 2 结束，下一个 Run 里模型决定要不要再搜 |
| 7 | `call_finished` 6 | Run 2 结束 |
| 8 | `run_finished` 2 `:completed` | 没有断掉的 Run。模型没看过 7，开下一个 |
| 9 | `run_started` `:model` | 请求模型 |
| 10 | `call_requested` 模型 | 重新发这次请求 |
| 11 | `call_finished` 10，最终回答 | Run 9 结束 |
| 12 | `run_finished` 9 `:completed` | 空闲，等新输入 |

## 等批准

用户说“发布”。`Approval` 拦住 deploy，等人批准。这个 Run 一直开着。

| 编号 | 写入 | 这里崩溃，恢复后 |
| --- | --- | --- |
| 5 | `call_finished` 4，要求发布 | deploy 肯定没启动过。再提议一次，又被拦住，接着等批准 |
| 6 | `custom_recorded` `approved`，应用用 `append` 写的，注明来源是 5 的第 1 个工具和当时的参数 | 来源没变，批准仍然有效，启动 deploy |
| 7 | `call_requested` deploy | 可能启动过，算 `unknown`。下一个 Run 里模型先看发布了没有 |

等的时候用户又说了一句话，它就排队，等 deploy 有了结局再进下一个 Run。用户等不及，应用就停止这个 Run。

等的时候发一次新版本，应用正常关掉再打开：

| 编号 | 写入 | |
| --- | --- | --- |
| 6 | `session_closed` | 有没结束的 Run，所以记一笔 |
| 7 | `run_restarted`，`:session_closed` | 不算崩溃，一天发几次都行 |
| 8 | `custom_recorded` `approved` | 接着等到了批准，启动 deploy |

## 停止时有两个工具在跑

6 是跑测试，7 是建工单，同一组写入，都已启动，都在前台。

| 编号 | 写入 | 这里崩溃，恢复后 |
| --- | --- | --- |
| 8 | `stop_requested` | 停止已记下，所以不接着跑，写 `run_finished` `:cancelled`。两个调用没有结局，算 `cancelled`。空闲 |
| 9、10 | `call_finished` 6 和 7 `cancelled`，同一组 | 写 `run_finished` `:cancelled`。空闲 |
| 11 | `run_finished` `:cancelled` | 空闲，等新输入。有排着的，发送方收到错误，重发 |

工单可能已经建好了。模型下次会看到，这两个调用被停掉，可能做了一部分。

- **停止在写入前丢了。** 没有回复，要用同一个 ID 再发一次。
- **工具还没启动。** 两个工具都不会启动，直接记 `cancelled`。
- **工具的结果比停止先到。** 按 `ok` 记录。

## Run 在跑时来了新消息

用户说“改这个函数”，模型在想的时候，又说“顺便把测试也改了”。

| 编号 | 写入 | 排着的 |
| --- | --- | --- |
| 4 | `call_requested` 模型 | |
| | | “顺便把测试也改了” |
| 5 | `call_finished` 4，要求改文件 | 同上 |
| 6、7 | 改文件，有了结局 | 同上 |
| 8 | `run_finished` `:completed` | 同上 |
| 9、10 | `run_started`，`input_received` “顺便把测试也改了” | |
| 11 | `call_requested` 模型，内容含 7 和 10 | |

在 10 之前崩溃，排着的就没了，发送方收到错误，重发。

如果用户说完这句又按了停止，停的只是第一个 Run，8 是 `:cancelled`。9 到 11 照样马上来，模型去改测试。

## 崩溃丢了工具结果

6 是建工单，启动后节点重启，结果没写入，进程也没了。

| 编号 | 写入 | 谁决定的 |
| --- | --- | --- |
| 7 | `run_restarted` 2 | 内核，恢复时。6 从这里起算 `unknown` |
| 8 | `run_finished` 2 `:completed` | 内核：没有别的要做了 |
| 9 到 14 | 下一个 Run：请求模型，附上“没人知道做没做成，先看看”，模型查工单列表 | Loop：模型没看过 6 怎样了 |
| 15 到 18 | 再一个 Run：模型看到工单已经建好，回答“已建好” | Loop |

查不到的话，模型再建一次，那是一个新的调用。没有查工单的工具时，它只能问用户。

## 每次都崩溃

模型的回答里有一段内容，每次处理都让 Run 的进程崩溃。

| 编号 | 写入 | 连续几次 |
| --- | --- | --- |
| 2、3 | `run_started`，`input_received` | 0 |
| 6 | `run_restarted` 2，`:run_crashed` | 1 |
| 7 到 10 | 又崩溃 4 次，每次一条 `run_restarted` | 5 |
| 11 | `run_finished` 2 `:crashed` | 超过上限，不再试。空闲，等新的输入 |
| 12、13 | 用户换了个说法：`run_started`，`input_received` | 从 0 数起 |

## 后台任务比 Run 活得久

| 编号 | 写入 | 这里崩溃，恢复后 |
| --- | --- | --- |
| 6、7 | `call_requested` 跑完整测试，`call_deferred` 6，同一组 | 测试断了，给 6 补一条 `unknown`。Run 2 结束，不为它开新的 Run，通知应用 |
| 8 | `run_finished` `:completed` | 没有断掉的 Run。给 6 补一条 `unknown`，通知应用。空闲，用户下次说话时模型会看到 |
| 9 到 12 | 下一个 Run：模型回答“测试在跑” | 同 6、7 |
| | 空闲，测试还在跑，属于 background Run | 同 8。只补一次，以后重启不再提 |
| 13 | `call_finished` 6，2 个测试失败 | 模型没看过 13，开一个 Run |
| 14 到 16 | `run_started`，`call_requested` 模型，内容含 13，回答 | 同正常的 Run |

- **停止 Run。** 测试继续跑，跑完后照样自动开新的 Run。
- **前台的 Run 崩溃。** 它自己的工具停掉，测试继续跑。
- **background Run 或带来测试的插件崩溃。** 测试停掉。
- **单独停掉 6。** 写入 `stop_requested` 和 6 的结局 `cancelled`，不开新的 Run。下次有输入时模型会看到。
- **应用把 6 转到前台。** 没有 Run 时开一个 `:call` 的 Run，写下 13 以后结束它，再开 14。
- **结局到来时已有别的 Run。** 13 马上写进 Tape，那个 Run 结束后再开一个。
