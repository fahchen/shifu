---
id: TDR-0005
title: 用 typed_structor 定义结构
status: accepted
date: 2026-12-25
summary: Shifu.Entry、Shifu.Tool、Shifu.Session 等结构都用 typed_structor 定义，字段、类型、默认值和必填写在一处。它只在编译时用。
---

## Context

Shifu 的公开接口有一半是结构：Entry、Tool、Session、Context。每个都要写字段、类型、默认值和哪些必填。Dialyzer 每次提交前都会跑，类型写错或漏写会报错。

## Options

1. **[typed_structor](https://github.com/elixir-typed-structor/typed_structor)。** 一个字段一行，类型、默认值和必填都在那一行。代价是多一个编译时的依赖。
2. **`defstruct`、`@enforce_keys` 和 `@type` 分开写。** 没有依赖。但同一个字段要写三处，改了一处容易忘掉别处。

## Decision

选 1，2026-12-25 确定。框架里的结构都这样写。

## Consequences

- 加一个字段只改一行。
- 只在编译时用，不进运行时。
- 用 Shifu 的应用和插件不必跟着用。
