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
