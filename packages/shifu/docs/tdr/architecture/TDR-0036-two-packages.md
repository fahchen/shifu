---
id: TDR-0036
title: 内核和自带的插件分成两个包
status: accepted
date: 2027-01-01
summary: shifu 是内核，shifu_plugins 是自带的插件，都在 Shifu.Plugins 下面。依赖只有一个方向，内核不认识任何插件。两个包各有版本、文档和测试，各自的测试都要覆盖 100%。代价是改动跨两个包时要分两次发布。
---

## Context

- 内核不引用默认 Loop（[TDR-0001](TDR-0001-kernel-loop-application.md)），但它们在一个包里，没有什么拦着内核去认识某个插件。
- 换掉自带的模型插件的应用，也得带上 Req。
- 内核的测试用默认 Loop 来跑，看不出只用公开的接口够不够。

## Options

**怎样分**

1. **两个独立的 mix 项目。** 依赖的方向由编译器守着。代价是一个改动可能要改两个包。
2. **umbrella。** 一条命令跑全部。但发布到 Hex 时每个仍要能单独编译，umbrella 帮不上忙。
3. **不分，靠约定。** 不用改。但约定没人守。

**`shifu_plugins` 怎样找到 `shifu`**

1. **默认用 Hex 上的，`SHIFU_LOCAL=1` 才用仓库里的。** 忘了去掉变量也发不出去，因为 Hex 不收有 path 依赖的包。代价是开发时要设这个变量。
2. **看 `../shifu` 在不在。** 不用设变量。但同时用两个包的应用，`deps/` 里正好也有 `../shifu`。

## Decision

都选 1，2027-01-01 确定。

- 内核的测试用 `test/support` 里的小 Loop 和小工具，不用自带的插件。
- `examples` 是第三个项目，不发布，跑测试，但不要求覆盖率。

## Consequences

- `shifu_plugins` 发布前，还要对着 Hex 上的 `shifu` 跑一遍测试，不然看不出它用了还没发布的能力。
