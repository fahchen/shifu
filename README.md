# Shifu

Shifu is an event-sourced agent runtime design. The agent consumes entries from a durable Tape to rebuild session state and resume unfinished runs. Model and tool calls run asynchronously outside Tape transactions.

- [Architecture and recovery design](docs/architecture/event-sourcing.md)
- [Discussion handoff and open decisions](docs/architecture/event-sourcing.md#讨论交接)
- [Pi research on state, hooks, and lifecycle](docs/research/pi-state-hooks-lifecycle.md)
