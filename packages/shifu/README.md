# Shifu

Shifu is an event-sourced agent runtime for Elixir. Every fact about a Session is an entry on a durable Tape. After a crash the Session is rebuilt from it and goes on with an unfinished Run. Model and tool calls run in processes of their own, and what they return becomes an entry.

- **The kernel**, this package, writes the Tape, runs calls from beginning to end, and stops them. It knows no model.
- **Plugins** decide what to do next, change or refuse what gets written, and bring tools. The package [`shifu_plugins`](https://github.com/fahchen/shifu/blob/main/packages/shifu_plugins/README.md) has a loop that asks a model, and tools for it. **To build an agent, begin there.**
- **Your application** adds pausing, approval and the like. The [examples](https://github.com/fahchen/shifu/tree/main/examples) show how.

## Installation

Shifu needs Elixir 1.20. It is tested with Erlang/OTP 29.

It isn't on Hex yet. Until then, take it from GitHub:

```elixir
def deps do
  [
    {:shifu, github: "fahchen/shifu", subdir: "packages/shifu"}
  ]
end
```

## Getting started

A plugin brings tools, and a tool is a plain function:

```elixir
defmodule MyApp.Notes do
  use Shifu.Plugin

  @impl true
  def init(_thread, _opts) do
    note = %Shifu.Tool{
      name: "note",
      description: "Writes something down.",
      input_schema: %{
        type: "object",
        properties: %{text: %{type: "string"}},
        required: ["text"]
      },
      run: fn %{"text" => text}, _context -> {:ok, "noted: " <> text} end
    }

    %{tools: [note]}
  end
end
```

A Session has an ID, a Tape and plugins. Your application can start a tool itself. It goes the
same way as one that a model asks for: plugins may refuse it, it is on the Tape, and it can be
stopped.

```elixir
File.mkdir_p!("tapes")
tape = {Shifu.Tape.Jsonl, dir: "tapes"}
{:ok, session} = Shifu.start_session(id: "notes", tape: tape, plugins: [MyApp.Notes])
:ok = Shifu.subscribe(session)

{:ok, ref} = Shifu.push(session, {:call, "note", %{text: "buy milk"}}, id: "n_1")
:ok = Shifu.await_reply(ref)

receive do
  {:shifu, "notes", {:entry, %{type: :call_finished, data: data}}} -> {data.outcome, data.value}
after
  5_000 -> Shifu.status(session).wait
end
```

`start_session` waits for what `init` of each plugin answers, not for the processes a
plugin brings along. Until they have started, `Shifu.status/1` says `:starting`, and
what you send waits.

Everything that happened is in `tapes/notes/main.jsonl`. So the Session can be closed, or its
node can go down, and the same `Shifu.start_session/1` goes on where it was.

The plugins, their options and their order are on the Tape as well, so
`Shifu.start_session(id: "notes", tape: tape)` is enough then. While the Session runs,
`Shifu.add_plugin/3`, `Shifu.update_plugin/3` and `Shifu.remove_plugin/2` change them,
the last one only while it is idle.
Because of that, options may not hold anonymous functions or pids.

`Shifu.rewind(session, id, position)` takes the Session back to an earlier entry:
`Shifu.status(session).position` before an input is where to go to send it differently.
What has happened outside, such as a changed file, stays.

`Shifu.Plugin` and `Shifu.Tool` say how to write plugins and tools, and `Shifu` what an
application can do with a Session.

## Forks

`Shifu.fork/3` sends a task off on a line of its own, which goes on from the
conversation so far while yours stays free:

```elixir
{:ok, _ref} = Shifu.fork(session, "Find out why the tests are slow", id: "f_1")
```

It is a call like any other: plugins are asked, a stop ends it, and what the fork
concludes with comes back as its result. A fork can have plugins of its own, such as a
cheaper model: `plugins: [...]`, or `config:` with a name from the `:forks` of the
Session. See [`fork.exs`](https://github.com/fahchen/shifu/blob/main/examples/scripts/fork.exs).

The model can have the same, with the plugin `Shifu.Plugins.Forking` of
[`shifu_plugins`](https://github.com/fahchen/shifu/blob/main/packages/shifu_plugins/README.md).

A fork that has answered is still there, and knows all it did. Your application has it go
on with the line of the fork:

```elixir
[line] = Map.keys(Shifu.status(session).forks)
{:ok, _ref} = Shifu.push(session, {:user, "And which one is the slowest?"}, line: line)
```

Until it is closed it can go on, also after a restart:

```elixir
:ok = Shifu.close_fork(session, line)
```

## Design

These are in Chinese:

- [Design](https://github.com/fahchen/shifu/blob/main/packages/shifu/docs/architecture/README.md), one file per topic
- [Decisions and their reasons](https://github.com/fahchen/shifu/blob/main/packages/shifu/docs/tdr/README.md) (TDRs)
- [Pi research on state, hooks, and lifecycle](https://github.com/fahchen/shifu/blob/main/packages/shifu/docs/research/pi-state-hooks-lifecycle.md)

## License

Shifu is licensed under the Apache License 2.0, see [LICENSE](LICENSE).
