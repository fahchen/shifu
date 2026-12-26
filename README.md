# Shifu

Shifu is an event-sourced agent runtime design. Every fact about a Session is an entry on a durable Tape. After a crash the agent rebuilds the Session from it and goes on with an unfinished Run. Model and tool calls run outside the agent, and what they return becomes an entry.

- [Design](docs/architecture/README.md), one file per topic
- [Decisions and their reasons](docs/tdr/README.md) (TDRs)
- [Details not confirmed yet](docs/architecture/README.md#还没确认的写法)
- [Pi research on state, hooks, and lifecycle](docs/research/pi-state-hooks-lifecycle.md)

## Examples

Runnable examples live in [`examples/`](examples/), with reusable plugin modules
in [`examples/plugins/`](examples/plugins/). Run the demos with a deterministic model:

```sh
mix deps.get
mix run examples/approval.exs
mix run examples/pause_and_resume.exs
mix run examples/compaction.exs
```

Run the example scenarios and recovery tests with `mix test test/shifu/examples`.
