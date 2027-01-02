# Changelog

All notable changes to the `shifu_plugins` package are written down here. The format is that of
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0, a minor version
may break what worked before.

This package is versioned on its own. Tags look like `shifu_plugins-v0.1.0`. It depends on
the kernel [`shifu`](../shifu/CHANGELOG.md) with `~> 0.1` while the kernel is below 1.0,
which takes every 0.x release of `shifu`. Once `shifu` reaches 1.0, that requirement
becomes `~> 1.0`.

## [Unreleased]

The first version. Nothing is released yet.

### Added

- **`Shifu.Plugins.default/1`** returns a list of plugins that is ready to use: your own, then
  the model, then the loop.
- **The default loop.** `Shifu.Plugins.DefaultLoop` asks the model whenever there is something it
  hasn't seen. If a request has failed, it waits for the application. A long conversation can
  be replaced with a summary. The last answer is in `assigns.conclusion`, which a fork reports.
  After a request that failed, the next input has the model asked again, or
  `Shifu.Plugins.DefaultLoop.retry_model/0`.
- **Models.** `Shifu.Plugins.Model` asks services with the chat completions API of OpenAI, the
  Responses API of OpenAI and the Messages API of Anthropic. Answers are streamed. A request
  that failed is sent again if that can help, after 2, 4 and 8 seconds, see `:max_retries`,
  `:retry_delay` and `:max_retry_delay`. That is one call with one outcome, and one that is cut
  off by a crash or a restart is sent again under its call ID. A `"model"` tool of your own
  needs `:max_retries` and `:resend` for the same. A `Shifu.Plugins.Model.Provider` gets the
  conversation as `:messages`. A Chat Completions answer that asks for two tools under
  the same ID is refused, as Responses and Anthropic already do. An error body of the
  service is kept only up to 8,000 bytes. A key that the service repeats is taken out as
  it is, and as it looks printed, encoded as JSON or put into a URL.
- **`Shifu.Plugins.Files`.** The model can read, create and change text files below a directory.
  No path and no symbolic link leads out of it, and `.env` files are off limits. `read_file`
  can return the lines from `start_line` through `end_line`, counted from 1. An edit writes
  to the file itself, so one that is cut off can leave part of it. A file that is read,
  created or edited may be at most `:max_bytes`.
- **`Shifu.Plugins.Bash`.** The model can run commands, and whoever follows the Session gets the
  output while they run, without secrets taken out of it. There is no sandbox, so
  `Shifu.Plugins.default/1` leaves it out. A stop, a time limit and a crash end the command and
  what it has started.
- **Options are checked against a schema.** Each plugin and each provider refuses an option that
  is wrong, missing, repeated or unknown when the Session starts, and names it without its
  value. `:root` of `Files` and `:dir` of `Bash` can't be an empty string. `:secrets` and
  `:variables` are maps.
- **`Shifu.Plugins.Forking`.** The tool `fork` lets the model have forks work on tasks, several at
  once, and gets what they conclude as results. `continue_fork` and `close_fork` have one go on
  or end it. The tools `mark` and `rewind` let the model leave a part of its work behind with a
  summary of it, also in a fork. The default loop doesn't count a request that was cancelled
  with `:forked` or `:rewound` as failed, and a fork tells the model which of its calls stayed
  on the line it was forked from.
- **Named secrets and variables.** `Shifu.Plugins.Secrets` gives them names,
  `Shifu.Plugins.Secrets.secret/1` and `Shifu.Plugins.Secrets.variable/1` refer to them in the
  options of other plugins, and `Shifu.Plugins.Secrets.fetch/2` reads them when they are used. A
  source is an environment variable, a module with the `Shifu.Plugins.Secrets.Source` behaviour
  or a named function. Each read is a call on the Tape; the value of a secret is not in it. A
  source has 5 seconds to answer, or `:source_timeout`.
- **Secrets are taken out of the Tape.** Before an entry is written, `Shifu.Plugins.Secrets`
  replaces the secrets that were read since the line was idle with `[secret:name]`, unless
  `redact: false`. The model may repeat in one Run what a tool has read in another. If
  `:redact` is turned off, those that were read before are still taken out until then.
  `Shifu.Plugins.Secrets.redact/2` does the same for output that doesn't go through plugins, and
  `Shifu.Plugins.Secrets.hidden_env/1` keeps the variables of secrets from a command.
- **References in the options of the model.** The `:api_key` and header values of a provider
  under `Shifu.Plugins.Model`, and `:model_params`, may hold `Shifu.Plugins.Secrets.secret/1` and
  `Shifu.Plugins.Secrets.variable/1`. They are read for each request. The providers of Shifu
  refuse a key that is written into `:headers`, as `authorization`, `x-api-key`, `api-key`,
  `x-goog-api-key`, `proxy-authorization` or `cookie`.

[Unreleased]: https://github.com/fahchen/shifu/compare/main...HEAD
