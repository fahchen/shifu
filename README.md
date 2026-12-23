# Shifu

Shifu is an event-sourced agent runtime design. Every fact about a Session is an entry on a durable Tape. After a crash the agent rebuilds the Session from it and goes on with an unfinished Run. Model and tool calls run outside the agent, and what they return becomes an entry.

- [Architecture and recovery](docs/architecture/event-sourcing.md)
- [Open decisions](docs/architecture/event-sourcing.md#待决问题)
- [Pi research on state, hooks, and lifecycle](docs/research/pi-state-hooks-lifecycle.md)
