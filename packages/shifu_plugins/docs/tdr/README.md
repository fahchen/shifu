# 技术决策记录（TDR）

自带的插件的决定，写法和[内核的](../../../shifu/docs/tdr/README.md)一样，编号各排各的。设计现在是什么样，写在[总览](../architecture/README.md)里。

## Loop 和模型

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0001](loop/TDR-0001-ask-when-something-is-unseen.md) | 有模型没看过的内容，就请求模型 | 2026-12-23 |
| [TDR-0002](loop/TDR-0002-compaction-plugin-decides-loop-replaces.md) | 压缩对话由单独的插件决定，由 Loop 替换消息 | 2026-12-25 |
| [TDR-0003](loop/TDR-0003-openai-compatible-first.md) | 先接 OpenAI 兼容接口，HTTP 用 Req | 2026-12-25 |

## 密钥

| 编号 | 决策 | 日期 |
| --- | --- | --- |
| [TDR-0004](calls/TDR-0004-a-read-is-a-recorded-call.md) | 每次读密钥和变量都是一次记在 Tape 上的调用，密钥的值不放进结果 | 2026-12-27 |
| [TDR-0005](plugins/TDR-0005-redact-until-idle.md) | 密钥读过以后，遮到空闲为止 | 2026-12-31 |
