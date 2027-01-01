---
id: TDR-0019
title: 读到不认识的 Entry 版本就报错，不做转换
status: accepted
date: 2026-12-26
summary: 内核自己的 Entry 只认当前的版本，读到别的就报错，整份 Tape 都不用。写之前也查。custom_recorded 的版本归写它的人管。发布之前改格式，不写转换。
---

## Context

- 每条 Entry 都有 `version`，但读的时候没人检查。
- 以后格式变了，旧代码读到新格式的 Entry，会按旧的含义算出错误的 Session，再接着往后写。
- 还没有发版，也没有必须留着的旧数据。

## Options

1. **不认识就报错，不转换。** 只加一处检查。代价是格式变了，旧数据就用不了。
2. **现在就做转换的接口。** 以后改格式更省事。但还没有第二种格式，接口只能凭猜。
3. **什么都不管。** 不用改代码。但出错时没有声音，正是内核该严格的那种情况，见 [TDR-0002](../architecture/TDR-0002-strict-only-where-data-would-be-wrong.md)。

## Decision

选 1，2026-12-26 确定。2026-12-31 又确定：还没有发布，Entry 的格式可以直接改，旧的 Tape 读到就报错。

- `Shifu.Tape.read/2` 返回 `{:error, {:unknown_version, position, version}}`。
- 写之前也查：插件给出别的版本，算不合规则；应用用 `Shifu.append` 发来的，直接抛异常。不然写进去就再也读不出来。
- `custom_recorded` 的 `version` 归写它的人管，内核不看。

## Consequences

- Session 启动失败，返回这个错误。换成认识这个版本的 Shifu 再启动就能接着跑。
- 有能用的 Snapshot 时，只查它后面的 Entries。所以版本加 1 时，Snapshot 的格式号也要加 1，不然旧代码会用上新代码算出来的那份。
- 改 `data` 的含义时，版本要加 1。发布以后再改，要重新决定做不做转换。
