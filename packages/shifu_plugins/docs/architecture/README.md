# 自带的插件

包 `shifu_plugins` 里的插件，都在 `Shifu.Plugins` 下面。它们只用内核公开的接口，应用可以一个个换掉。内核的设计和（已定）、（提案）这两个标记的意思，见 [Shifu 设计总览](../../../shifu/docs/architecture/README.md)。为什么这样定，写在 [TDR](../tdr/README.md) 里。

| 文件 | 内容 |
| --- | --- |
| [default-loop.md](default-loop.md) | 什么时候请求模型、失败之后做什么、压缩对话 |
| [model.md](model.md) | 请求模型的工具、message、重试，和自带的三种接口 |
| [secrets.md](secrets.md) | 给密钥和变量起名字，用时才取，写入前遮掉 |
| [forking.md](forking.md) | 给模型用的 fork 和 rewind |
| [files-and-bash.md](files-and-bash.md) | 给模型用的文件和命令 |

`Shifu.Plugins.default/1` 把常用的排好：应用自己的插件，然后是 `Shifu.Plugins.Model` 和 `Shifu.Plugins.DefaultLoop`。返回的就是一份普通的列表。（已定）

## 还没确认的写法

标着（提案）的都在这里，确认后改标（已定）。

- [Loop 在 Run 里和没有 Run 时各做什么](default-loop.md#下一步做什么)，[请求失败后怎样再来，`KeepUnclear` 怎样等人](default-loop.md#失败之后)，[结论放在哪里，Run 崩溃后接着创建](default-loop.md#对话)
- [请求模型每次最多等多久](model.md#失败和重试)，[来源怎样写给模型](model.md#请求)
- [读取和要它的调用属于同一个 Run](secrets.md#取值)，[怎样看出空闲过](secrets.md#遮)
- [插件 `Shifu.Plugins.Forking` 的名字](forking.md)
- [不碰 `.env`，大小的上限](files-and-bash.md#shifupluginsfiles)，[命令跑完时结束它留下的，输出只留最后一段](files-and-bash.md#shifupluginsbash)
