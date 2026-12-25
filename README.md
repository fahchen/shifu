# Shifu

Shifu is an event-sourced agent runtime design. The agent consumes entries from a durable Tape to rebuild session state and resume unfinished runs. Model and tool calls run asynchronously outside Tape transactions.

- [Architecture and recovery design](docs/architecture/event-sourcing.md)
- [Discussion handoff and open decisions](docs/architecture/event-sourcing.md#讨论交接)
- [Pi research on state, hooks, and lifecycle](docs/research/pi-state-hooks-lifecycle.md)

## Examples

Runnable examples live in [`examples/`](examples/), with reusable plugin modules
in [`examples/plugins/`](examples/plugins/). Run the demos with a deterministic model:

```sh
mix deps.get
mix run examples/approval.ex
mix run examples/pause_and_resume.exs
mix run examples/compaction.exs
```

Run the example scenarios and recovery tests with `mix test test/shifu/examples`.
