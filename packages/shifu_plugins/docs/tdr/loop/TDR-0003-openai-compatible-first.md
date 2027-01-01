---
id: TDR-0003
title: 先接 OpenAI 兼容接口，HTTP 用 Req
status: accepted
date: 2026-12-25
summary: 自带的模型工具先接 chat completions 接口，一套代码能用 OpenAI 和 Ollama、vLLM 这类本地服务。请求用 Req 发，它自己的重试关掉。
---

## Context

默认 Loop 只知道有一个叫 `model` 的工具，还要有人真的去请求模型。第一个接哪一家，决定了大多数人开箱能用什么。

## Options

**先接哪一家**

1. **OpenAI 兼容接口。** 一套代码能接很多服务，包括本地模型。代价是各家支持的功能不一样，迟到的后台结果要写成普通消息。
2. **Claude API。** 工具可以先回“运行中”，以后再给结果，和后台调用一致。但只能接一家。
3. **OpenAI Responses API。** 新模型也支持以后再给结果。但它的做法是接着服务那边保存的对话往下走，和 Tape 会有两份状态。

**怎么发 HTTP**

1. **[Req](https://hex.pm/packages/req)。** 连接池、代理和证书都有，选项直接传过去。代价是多一个依赖。
2. **Erlang 自带的 `:httpc`。** 没有依赖，第一版用的就是它。但每个请求要单独开一个连接，代理只能全局设置。

## Decision

都选 1。接口 2026-12-24 确定，Req 2026-12-25 确定。

- 每种服务写成一个 `Shifu.Plugins.Model.Provider`，以后加别的不用动 Loop。
- Req 自己的重试关掉，由 `Shifu.Plugins.Model` 的 `Plugin` 重试，见 [TDR-0031](../../../../shifu/docs/tdr/calls/TDR-0031-retry-by-kind.md)。

做法见 [model.md](../../architecture/model.md)。

## Consequences

- 迟到的后台结果是一条用户消息，不是那次调用的结果。
- 同一个服务默认最多同时 50 个请求，更多要应用自己调大。
- 做决定时只对着假的本地服务测过，还没有连过真的模型。后来的情况见下面。

## 后续实现

本决定记录的是 2026-12-25 的首发选择，仍保留为历史决策。之后在不改 Loop 的前提下，另加了 `Shifu.Plugins.Model.OpenAI.Responses` 和 `Shifu.Plugins.Model.Anthropic` 两种 Provider。Responses 从 Tape 重放对话并关闭服务端存储；两种新 Provider 都保留原生回答数据，供同一种协议原样发回。回答被插件改过，就只发 Tape 上的文字和工具调用。三种协议都用 Req。

三种接口的真实服务测试（[#31](https://github.com/fahchen/shifu/pull/31)）2026-12-27 都连着 DeepSeek 跑过，全部通过。那是在 [#36](https://github.com/fahchen/shifu/pull/36)、[#38](https://github.com/fahchen/shifu/pull/38)、[#41](https://github.com/fahchen/shifu/pull/41) 和 [#42](https://github.com/fahchen/shifu/pull/42) 改动请求和推理内容之前。OpenAI 和 Anthropic 自己的服务还没有试过。
