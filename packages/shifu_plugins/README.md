# Shifu plugins

The plugins that come with [Shifu](https://github.com/fahchen/shifu/blob/main/packages/shifu/README.md), an event-sourced agent runtime for Elixir. With them a Session asks a model and runs the tools it wants. Each is an ordinary plugin that uses nothing but the public interface of the kernel, so you can replace any of them with your own.

| Plugin | |
| --- | --- |
| `Shifu.Plugins.DefaultLoop` | Decides when to ask the model |
| `Shifu.Plugins.Model` | Asks it: OpenAI, Anthropic, and services with the same APIs |
| `Shifu.Plugins.Files` | Lets the model read, create and change files below a directory |
| `Shifu.Plugins.Bash` | Lets it run commands. **It has no sandbox** |
| `Shifu.Plugins.Forking` | Lets it work in forks, and go back to an earlier point |
| `Shifu.Plugins.Secrets` | Gives names to keys and settings, and keeps keys off the Tape |

## Installation

Shifu needs Elixir 1.20. It is tested with Erlang/OTP 29.

It isn't on Hex yet. Until then, take it from GitHub:

```elixir
def deps do
  [
    {:shifu, github: "fahchen/shifu", subdir: "packages/shifu", override: true},
    {:shifu_plugins, github: "fahchen/shifu", subdir: "packages/shifu_plugins"}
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
    plugins:
      Shifu.Plugins.default(
        provider: {Shifu.Plugins.Model.OpenAI, base_url: "http://localhost:11434/v1"},
        model_params: %{model: "qwen2.5:1.5b"},
        plugins: [MyApp.Dice]
      )
  )
```

`Shifu.Plugins.default/1` returns a plain list: your plugins, then `Shifu.Plugins.Model`, then
`Shifu.Plugins.DefaultLoop`.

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

What is on the Tape, and how to change plugins or go back while the Session runs, is in the
[README of `shifu`](https://github.com/fahchen/shifu/blob/main/packages/shifu/README.md).

With the plugin `Shifu.Plugins.Forking` the model can do that itself: it marks a point, and
goes back to it, or to the last input, with a summary of what it found out. It can also
open [forks](https://github.com/fahchen/shifu/blob/main/packages/shifu/README.md#forks): several calls of `fork` in one answer work at once, and what
each concludes is the result of its call, see
[`research.exs`](https://github.com/fahchen/shifu/blob/main/examples/scripts/research.exs).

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

## Files and commands

These go into `:plugins` like your own:

```elixir
[
  {Shifu.Plugins.Files, root: "/srv/app"},
  {Shifu.Plugins.Bash, dir: "/srv/app", command_timeout: 120_000}
]
```

`Shifu.Plugins.Files` stays below its root, also when there are symbolic links. `read_file`
can take `start_line` and `end_line` to return only those lines.
`Shifu.Plugins.Bash` doesn't: a command can do whatever the system user can that runs your
node. That is why `Shifu.Plugins.default/1` leaves it out. Run the node in a container, or have
each command approved, as [`Approval`](https://github.com/fahchen/shifu/blob/main/examples/plugins/approval.ex) does.

## Design

These are in Chinese:

- [Design](https://github.com/fahchen/shifu/blob/main/packages/shifu_plugins/docs/architecture/README.md), one file per plugin
- [Decisions and their reasons](https://github.com/fahchen/shifu/blob/main/packages/shifu_plugins/docs/tdr/README.md) (TDRs)

## Test against a real model

`mix test` asks no model service. In a clone of the
repository, to run the default loop against one, set where it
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
