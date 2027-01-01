# Shifu

Shifu is an event-sourced agent runtime for Elixir. Every fact about a Session is an entry on a durable Tape. After a crash the Session is rebuilt from it and goes on with an unfinished Run. Model and tool calls run in processes of their own, and what they return becomes an entry.

- **The kernel** writes the Tape, runs calls from beginning to end, and stops them.
- **Plugins** decide what to do next, change or refuse what gets written, and bring tools. The default loop, which asks the model, is one of them.
- **Your application** adds pausing, approval and the like. The [examples](#examples) show how.

## Installation

Shifu needs Elixir 1.20. It is tested with Erlang/OTP 29.

It isn't on Hex yet. Until then, take it from GitHub:

```elixir
def deps do
  [
    {:shifu, github: "fahchen/shifu"}
  ]
end
```

## Getting started

This needs a model that can call tools. With [Ollama](https://ollama.com) one runs
on your computer, without a key:

```sh
ollama pull qwen2.5:1.5b
```

A plugin brings the tools. This one has one tool, and that is a plain function:

```elixir
defmodule MyApp.Dice do
  use Shifu.Plugin

  @impl true
  def init(_thread, _opts) do
    roll = %Shifu.Tool{
      name: "roll_dice",
      description: "Rolls dice and returns what each of them shows.",
      input_schema: %{
        type: "object",
        properties: %{count: %{type: "integer", minimum: 1, maximum: 10}},
        required: ["count"]
      },
      run: fn %{"count" => count}, _context ->
        {:ok, for(_die <- 1..count, do: Enum.random(1..6))}
      end
    }

    %{tools: [roll]}
  end
end
```

Put it into your project, and the rest into `iex -S mix`. A Session has an ID, a Tape
and plugins:

```elixir
File.mkdir_p!("tapes")

{:ok, session} =
  Shifu.start_session(
    id: "s_1",
    tape: {Shifu.Tape.Jsonl, dir: "tapes"},
    plugins: [
      MyApp.Dice,
      {Shifu.Plugins.Model, provider: {Shifu.Plugins.Model.OpenAI, base_url: "http://localhost:11434/v1"}},
      {Shifu.Plugins.DefaultLoop, model_params: %{model: "qwen2.5:1.5b"}}
    ]
  )
```

Send it an input, and wait until nothing is left to do:

```elixir
:ok = Shifu.subscribe(session)
{:ok, ref} = Shifu.push(session, {:user, "Roll two dice, and tell me what they show."})
:ok = Shifu.await_reply(ref)

receive do
  {:shifu, "s_1", {:notice, {:idle, "main"}}} -> :ok
after
  120_000 -> Shifu.status(session).wait
end

Shifu.status(session).assigns[:conclusion]
```

The last line is the last answer of the model. It took two Runs: each asks the model once
and runs the tools it wants, here to roll the dice and then to say what they show. If the
answer is `nil`, Shifu gave up on the model after up to 4 tries, and `flush()` shows why: that
Run has a `:run_finished` with the status `:failed` and the reason. If `receive` returns
something else than `:ok`, that is what the Session waits for.

`start_session` waits for what `init` of each plugin answers, not for the processes a
plugin brings along. Until they have started, `Shifu.status/1` says `:starting`, and
what you send waits.

Everything that happened is in `tapes/s_1/main.jsonl`. So the Session can be closed, or its
node can go down, and the same `Shifu.start_session/1` goes on where it was.

The plugins, their options and their order are on the Tape as well, so
`Shifu.start_session(id: "s_1", tape: tape)` is enough then. While the Session runs,
`Shifu.add_plugin/3`, `Shifu.update_plugin/3` and `Shifu.remove_plugin/2` change them,
the last one only while it is idle.
Because of that, options may not hold anonymous functions or pids.

`Shifu.rewind(session, id, position)` takes the Session back to an earlier entry:
`Shifu.status(session).position` before an input is where to go to send it differently.
What has happened outside, such as a changed file, stays.

With the plugin `Shifu.Plugins.Forking` the model can do that itself: it marks a point, and
goes back to it, or to the last input, with a summary of what it found out. It can also
open [forks](#forks).

For a service with a key, give it a name with `Shifu.Plugins.Secrets`, and the provider the
reference. The value is read for each request, is taken out of what is written to the
Tape, and is never in the options. A key itself is refused, because options show up in
the log when a process crashes. These go in front of the other plugins:

```elixir
[
  {Shifu.Plugins.Secrets, secrets: %{"openai" => {:env, "OPENAI_API_KEY"}}},
  {Shifu.Plugins.Model,
   provider:
     {Shifu.Plugins.Model.OpenAI,
      base_url: "https://api.openai.com/v1", api_key: Shifu.Plugins.Secrets.secret("openai")}}
]
```

`Shifu.Plugins.Model.OpenAI` is for every service with the chat completions API. There are
`Shifu.Plugins.Model.OpenAI.Responses` and `Shifu.Plugins.Model.Anthropic` as well.

`Shifu.Plugin` and `Shifu.Tool` say how to write plugins and tools, and `Shifu` what an
application can do with a Session.

## Design

These are in Chinese:

- [Design](https://github.com/fahchen/shifu/blob/main/docs/architecture/README.md), one file per topic
- [Decisions and their reasons](https://github.com/fahchen/shifu/blob/main/docs/tdr/README.md) (TDRs)
- [Pi research on state, hooks, and lifecycle](https://github.com/fahchen/shifu/blob/main/docs/research/pi-state-hooks-lifecycle.md)

## Forks

`Shifu.fork/3` sends a task off on a line of its own, which goes on from the
conversation so far while yours stays free:

```elixir
{:ok, _ref} = Shifu.fork(session, "Find out why the tests are slow", id: "f_1")
```

It is a call like any other: plugins are asked, a stop ends it, and what the fork
concludes with comes back as its result. A fork can have plugins of its own, such as a
cheaper model: `plugins: [...]`, or `config:` with a name from the `:forks` of the
Session. See [`examples/fork.exs`](../../examples/scripts/fork.exs).

With `Shifu.Plugins.Forking` the model has a tool `fork` for that. Several calls in one
answer work at once, and what each fork concludes is the result of its call, see
[`examples/research.exs`](../../examples/scripts/research.exs). Without the plugin the model can't.

A fork that has answered is still there, and knows all it did. The model has it go on with
`continue_fork` and ends it with `close_fork`. Your application does the same with the line of
the fork:

```elixir
[line] = Map.keys(Shifu.status(session).forks)
{:ok, _ref} = Shifu.push(session, {:user, "And which one is the slowest?"}, line: line)
```

Until it is closed it can go on, also after a restart:

```elixir
:ok = Shifu.close_fork(session, line)
```

## Examples

Runnable examples live in [`examples/`](https://github.com/fahchen/shifu/tree/main/examples),
with plugin modules to copy from in
[`examples/plugins/`](https://github.com/fahchen/shifu/tree/main/examples/plugins). They
aren't part of the package. In a clone of the repository, run the demos with a
deterministic model:

```sh
mix deps.get
mix run examples/approval.exs
mix run examples/pause_and_resume.exs
mix run examples/compaction.exs
mix run examples/fork.exs
mix run examples/research.exs
```

Run the example scenarios and recovery tests with `mix test test/shifu/examples`.

## Test against a real model

`mix test` asks no model service. To run the default loop against one, set where it
is and which model to ask, then run the tests tagged `real_model`:

| Variable | |
| --- | --- |
| `SHIFU_MODEL_PROTOCOL` | `chat_completions`, `responses` or `anthropic`. `chat_completions` if it isn't set |
| `SHIFU_MODEL_BASE_URL` | Required. What comes before `/chat/completions`, `/responses` or `/messages`, see below |
| `SHIFU_MODEL` | Required. A model of that service which can call tools |
| `SHIFU_MODEL_API_KEY` | The key, if the service wants one |

Base URLs of some services:

| Service | `chat_completions` and `responses` | `anthropic` |
| --- | --- | --- |
| OpenAI | `https://api.openai.com/v1` | |
| Anthropic | | `https://api.anthropic.com/v1` |
| [DeepSeek](https://api-docs.deepseek.com/) | `https://api.deepseek.com` | `https://api.deepseek.com/anthropic/v1` |

With Ollama, which needs no key:

```sh
ollama pull qwen2.5:1.5b
SHIFU_MODEL_BASE_URL=http://localhost:11434/v1 SHIFU_MODEL=qwen2.5:1.5b \
  mix test --only real_model
```

With a service that wants a key, type it without echo, so that it stays out of
the shell history:

```sh
read -rs SHIFU_MODEL_API_KEY && export SHIFU_MODEL_API_KEY
SHIFU_MODEL_BASE_URL=https://api.openai.com/v1 SHIFU_MODEL=<model> \
  mix test --only real_model
```

It checks a plain reply, streaming, a tool with and without arguments, a second
input after a tool call, and an error response. A run sends eight short requests,
which a paid service charges for. A small model may now and then not do what it is
asked, such as to call the tool. Without the base URL and the model the tests are
skipped.

## License

Shifu is licensed under the Apache License 2.0, see [LICENSE](LICENSE).
