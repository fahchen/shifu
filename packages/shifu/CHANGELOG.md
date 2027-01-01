# Changelog

All notable changes to Shifu are written down here. The format is that of
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0, a minor version
may break what worked before.

## Unreleased

The first version. Nothing is released yet.

### Added

- **Short Runs.** A Run is one request to the model with the calls it asks for, or calls that
  the application or a plugin has started. It has two entries, `:run_started`, with a `kind` of
  `:model` or `:call`, and `:run_finished`, with a `status` of `:completed`, `:cancelled`,
  `:failed` or `:crashed` and a `reason`. So to read a file and to answer takes two Runs. When
  nothing is left to do on a line, subscribers get the notice `{:idle, line}`.
  - Only the kernel writes these entries. A plugin has the next Run opened with `:run` as its
    answer in `propose/1`, and has one fail with `{:fail, reason}`. A Run in which every plugin
    passes is over once its calls are.
  - What comes in during a Run waits, and the next one takes all of it, also after a stop.
  - A request to the model that fails ends the Run. The next input has the model asked again, or
    `Shifu.Plugins.DefaultLoop.retry_model/0`.
  - The result of a call that the application has started, a fork included, is told to the model
    with its next request, and doesn't have it asked unless the call has `wake: true` in its
    metadata.
  - Wait for `{:idle, "main"}` rather than for a `:run_finished` to know that an input is
    dealt with. `Shifu.Examples.KeepUnclear` lets the Run end, and keeps the next one from
    opening until there is an input.
  - `Shifu.Plugins.DefaultLoop` keeps the last answer in `assigns.conclusion`, which a fork reports.
- **`Shifu.push/3` is the one way in.** It takes `{source, content}` for an input, such as
  `{:user, "hi"}`, and `{:call, tool, args}` for a tool. Whatever is pushed, a fork included,
  waits for the next Run, which takes all that is there, and `Shifu.status/1` has the number of
  it as `:queue`. An `:id` makes it safe to send again. An `:input_received` has its `source`. A
  tool, or a process of a plugin, that needs another tool calls it within the Run instead, with
  `Shifu.Tool.call/4` and `Shifu.Plugin.call_now/4`, and gets its outcome.
- **A Run that is cut off goes on.** If the process of the Run or of its line breaks, or the
  Session is started again, the open Run goes on at once, and a `:run_restarted` says so, with
  the `reason`. A call that was cut off runs again if its tool has a try left, or `:resend`,
  and is in `again` of that entry. Any other is `:unknown` with `:lost`, and no entry says that: it follows from
  `:run_restarted`, see `Shifu.Plugin.lost_calls/2` for plugins and `Shifu.call_state/2` for
  applications. A call in the background that is lost gets its outcome, `:restarted`, and has
  no Run opened. After `:max_run_restarts`, 5 by default, the Run ends as `:crashed`, and the
  line waits for something new. Closing a Session writes `:session_closed`, which doesn't count.
- **Lines on one Tape.** Each line numbers its own entries, so an entry is found by its line
  and its number, such as `{"main", 12}`. The main line is `"main"`, and a fork has the number
  of the call that asked for it: `"5"`, or `"5/2"` for one in that fork. What a line goes on
  from is in its first entry, `:fork_started`, or in a `:thread_rewound`. Whatever points at an
  entry or a call is the two of them: a `call_id`, `source`, `from:` of `Shifu.fork/3`, the
  position in `Shifu.status/1`. `Shifu.Entry.position/1` gives it. Two lines have no order, so
  a plugin that has to know which of two entries came later asks `Shifu.Plugin.later?/3`. A new
  Tape begins with `:plugins_changed`, so the first input is at `{"main", 2}`.
- **`Shifu.rewind/3`.** A Session goes back to an earlier position of its Tape: the
  conversation, the plugins' state, `assigns` and the list of plugins. It writes a
  `:thread_rewound` entry, and what was open there as `:cancelled` with `:rewound`.
- **Forks.** `Shifu.fork/3` opens a line that works beside the one it forks from, with its own
  Run, calls, stops and approvals. It is a call: its value is what the loop concluded with, for
  `Shifu.Plugins.DefaultLoop` the last answer of the model. The fork writes that on its own line first,
  as `:fork_reported`. It has the list of plugins of the line it is from, and keeps it.
  `push`, `stop`, `background`, `append`, `assign`, `rewind` and `status` take `line:`,
  `status/1` has `:forks` while some aren't closed, and notices of a fork come as `{:fork, name,
  notice}`. A rewind to the end of an idle fork takes over what it has. A fork that can't be
  started is an `:error` of its call.
- **Forks go on.** A fork that has answered is idle and keeps what it knows. `Shifu.push/3` with
  its `:line` has it go on, and so does the tool `continue_fork`, which is a call of its own.
  Each time it is idle again it writes a `:fork_reported`. If no call waits for that, the line it
  was opened from gets a copy, which the model is told with its next request. After a restart an
  idle fork is started once somebody needs it. A stop or the time limit of a call ends what the
  fork is at, and not the fork.
  - `Shifu.close_fork/2` and the tool `close_fork` close a fork with all below it. So does a
    rewind to before it was opened, or one that takes over what it has, and it is closed if it
    keeps breaking. Its last entry is a `:fork_closed` with the reason, and whatever is sent to
    it then is `{:rejected, :fork_closed}`.
  - The `:run` of a tool of your own may be `:continue` or `:close` as well.
  - Idle forks hold up neither a rewind nor a change of plugins. They take the processes that
    are there when they go on.
- **Each line answers for itself.** What an application sends for a line goes to the process of
  that line. While a fork has none, because it is about to start or has just broken, the answer
  is `{:error, :restarting}`: send it again. `Shifu.thread/2` is the name of that process, for
  `GenServer.whereis/1` for instance. A plugin gets it in `init` and a tool as
  `context.thread`, and in the functions of `Shifu` it stands for that line of its Session: a
  tool of a fork that pushes an input with it sends that to the fork.
- **Subscribers get everything of all lines from the main one.** `Shifu.subscribe/2` takes the
  last number of each line that is known, `%{"main" => 12}`. Each entry comes once, and those
  of a line in their order, also if a fork breaks in between. If the process of the main line
  breaks, its subscribers are forgotten: monitor it, and subscribe again.
- **Plugins of a fork.** `Shifu.fork/3` takes `config:`, a name from `:forks`, or `plugins:`.
  `add_plugin`, `update_plugin` and `remove_plugin` take `line:`, and a change on one line
  leaves the others as they were. A fork shares the processes of the plugins it has as its
  parent does, and starts its own for the others. What a model's service sends for itself, such
  as signed reasoning, goes back to that service only. A fork that has to go on without a
  plugin that the main line has skipped lets the calls of its tools that run there come to
  their end.
- **`Shifu.Plugins.Forking`.** The tool `fork` lets the model have forks work on tasks, several at
  once, and gets what they conclude as results. A tool with `run: :fork` opens a fork that way.
  `continue_fork` and `close_fork` have one go on or end it.
  The tools `mark` and `rewind` let the model leave a part of its work behind with a summary of
  it, also in a fork. A tool may return `{:rewind, to, text}` for that. The default loop
  doesn't count a request that was cancelled with `:forked` or `:rewound` as failed, and a fork
  tells the model which of its calls stayed on the line it was forked from.
- **Plugins that look at the whole Tape.** `init` may return `whole_tape: true`, and a rewind
  doesn't take that plugin's state back. `Shifu.Examples.Budget` and `Shifu.Examples.AutoLint`
  do.
- **The list of plugins is on the Tape.** An entry `:plugins_changed` holds the plugins with
  their options and order, `:tools` and `:forks`. A Session can be opened again without
  `:plugins`. `Shifu.add_plugin/3`, `Shifu.update_plugin/3` and `Shifu.remove_plugin/2` change
  the list while it runs. To take one out the line has to be idle with no open call, or it is
  `{:error, :busy}`. So options have to be storable: anonymous functions, pids, references
  and ports fail the start with `{:error, {:unstorable_option, plugin, option}}`, and a named
  function such as `&MyApp.key/0` doesn't.
- **References in the options of the model.** The `:api_key` and header values of a provider
  under `Shifu.Plugins.Model`, and `:model_params`, may hold `Shifu.Plugins.Secrets.secret/1` and `Shifu.Plugins.Secrets.variable/1`.
  They are read for each request. `Shifu.Examples.Vault` is a source with a cache. The
  providers of Shifu refuse a key that is written into `:headers`, as `authorization`,
  `x-api-key`, `api-key`, `x-goog-api-key`, `proxy-authorization` or `cookie`.
- **Named secrets and variables.** `Shifu.Plugins.Secrets` gives them names, `Shifu.Plugins.Secrets.secret/1` and
  `Shifu.Plugins.Secrets.variable/1` refer to them in the options of other plugins, and `Shifu.Plugins.Secrets.fetch/2`
  reads them when they are used. A source is an environment variable, a module with the
  `Shifu.Plugins.Secrets.Source` behaviour or a named function. Each read is a call on the Tape; the
  value of a secret is not in it. A source has 5 seconds to answer, or `:source_timeout`.
- **Secrets are taken out of the Tape.** Before an entry is written, `Shifu.Plugins.Secrets` replaces
  the secrets that were read since the line was idle with `[secret:name]`, unless
  `redact: false`. The model may repeat in one Run what a tool has read in another. If
  `:redact` is turned off, those that were read before are still taken out until then.
  `Shifu.Plugins.Secrets.redact/2` does the same for output that doesn't go through plugins, and
  `Shifu.Plugins.Secrets.hidden_env/1` keeps the variables of secrets from a command.
- **Sessions.** `Shifu.start_session/1` starts a Session or goes on with the one on the Tape,
  which it has to be able to read, and returns the ID, which all functions take. Inputs, stops,
  calls and appended entries carry an ID, so that sending one again is safe.
  `Shifu.push/3` returns `{:ok, ref}` as soon as the input is sent, and the answer comes later, exactly one for each `ref`, see `Shifu.check_reply/2` and `Shifu.await_reply/2`: keep
  the input until that is `:ok`. A stop always works, also when a plugin hangs or the storage
  is down. A Session under a supervisor of your own is started again when it keeps crashing. A
  stop is answered once it is written. By then the processes of the calls have been told to
  end.
  - `:plugin_restart_delay` is how long each restart of a plugin waits, 1 second by default,
    and `:leftover_timeout` how long what a killed process has left may take to end, 5 seconds
    by default.
- **One tree of processes per Session.** `start_session` waits for the `init` of the plugins,
  not for their processes. Until those have started the Session is `:starting`, and what is
  sent to it waits. `Shifu.status/1` says how the processes of each plugin are doing. Closing a
  Session ends its calls first, then the processes of plugins, and holds up no other Session.
  The main line and each fork have a tree of the same kind. If the process that coordinates a
  line crashes, which is also the one that applications talk to, the tools, forks and plugins
  of the line end, and it goes on from the Tape. For the main line that is all of the Session.
  A tool that ran is `:unknown`, a request to the model is sent again, and forks are opened
  again. After more than 10 crashes in 5 seconds the line is given up, and if that is the main
  one, the Session ends.
- **Storage that hangs holds up only the line that writes.** Each line writes its own part of
  the Tape and waits for that, so while the storage hangs, its status and a stop are answered
  once the adapter gives up. A long Tape is read beside that. Each adapter ends what takes too
  long itself, after its own `:timeout`, 5 seconds by default, and answers `{:error,
  :timeout}`. In a JSONL Tape each step has that long, so one that takes long to read is read
  all the same. An adapter of your own has to allow reads during appends.
- **Storage that fails loses nothing.** While it is down the state in `Shifu.status/1` is
  `:storage_down`, with what is known so far, tools go on, and what is sent is refused with
  `{:error, :storage_down}`. Then the line looks at the Tape: a group whose answer got lost
  counts as written, so a call that is there runs, and any other one is computed again.
- **Tapes.** `Shifu.Tape.Jsonl` keeps a Tape in a directory with a file of JSON lines for each
  line of the Session, and `Shifu.Tape.Memory` in memory. A group of entries is written as a
  whole or not at all. A Tape with an entry in a version that Shifu doesn't know is refused,
  and nothing converts it.
- **Calls.** Each call has one outcome on the Tape. Calls can be in the background, where they
  outlive a Run: every call of a tool, or a single one. The application starts a tool the way a
  model or a plugin does. Nothing is run a second time unless its tool
  says so.
- **Tools that are tried again.** A `Shifu.Tool` that is safe to run twice can have
  `:max_retries`, with `:retry_delay` and `:max_retry_delay`. All tries are one call with one
  outcome, `:timeout` is for each of them, and a stop ends the wait at once. Subscribers get
  `{:retrying, call_id, reason}`. The reason of an error may say that it is no use, or how long
  to wait, see `t:Shifu.Tool.failure/0`. With `:resend` a call that was cut off by a crash or a
  restart runs again, which is for requests that change nothing.
- **`Shifu.set_timeout/3`** changes the time limit of a call that runs, to a shorter or a
  longer one.
- **Every retry has a limit.** A plugin that breaks is asked again 5 times, within about 6
  seconds. The application gets `{:plugin_crashed, crash}` each time and then `{:plugin_failed,
  plugin}`. A plugin says with `use Shifu.Plugin, on_crash: :fail_run` that its Run fails then,
  which ends as `:failed` with `{:plugin_crashed, plugin}`. Without that it is skipped, so **a plugin that guards
  something has to say `on_crash: :fail_run`**. Whatever is sent meanwhile waits for that, but
  a stop and the status don't. `Shifu.append/4` and `Shifu.assign/4` wait for 5 seconds, and `{:error, {:no_reply, reason}}` says that nobody knows: send it again with the
  same ID. `Shifu.ask_again/1` cuts the pause short. `init` is asked again up to 5 times after
  a restart. A line that crashes more than 10 times in 5 seconds is given up, or more than twice
  `:max_run_restarts` if that is more. A Session whose
  storage doesn't work for a minute ends, and says `{:session_failed, reason}` before that.
  `Shifu.monitor_session/1` monitors a whole Session, whatever it ends of.
- **Plugins.** `Shifu.Plugin` has six callbacks, all of them optional, to propose what comes
  next, to change or refuse what gets written, and to keep state. They run outside the process
  of the line, each in one of its own, with a time limit. A plugin can be configured more than
  once, with an alias.
- **Each plugin has a process of Shifu's own**, which runs its callbacks and tools and starts
  the processes that it brings along. If that one breaks, only this plugin starts again, after
  a pause, and `init` isn't asked again. The application gets `{:plugin_crashed, crash}` with
  `nil` as the callback, and the calls of its tools end as `{:error, {:plugin_crashed,
  plugin}}`, those in the background too. The sixth time in a row the plugin is skipped, or the
  Session ends, as `:on_crash` says. A child spec that is wrong stops only that plugin, with
  `{:plugin_processes_failed, plugin, reason}`.
- **Tools.** A `Shifu.Tool` is a function with a JSON Schema for its arguments and results,
  which the kernel checks. It can show output while it runs, and set values in `assigns`. One
  that crashes takes along what it was linked to. Its `idempotency_key` has the line and the
  number of the call: `"s_1:main:7"`.
- **The default loop.** `Shifu.Plugins.DefaultLoop` asks the model whenever there is something it
  hasn't seen. If a request has failed, it waits for the application. A long conversation can
  be replaced with a summary.
- **Models.** `Shifu.Plugins.Model` asks services with the chat completions API of OpenAI, the
  Responses API of OpenAI and the Messages API of Anthropic. Answers are streamed. A request
  that failed is sent again if that can help, after 2, 4 and 8 seconds, see `:max_retries`,
  `:retry_delay` and `:max_retry_delay`. That is one call with one outcome, and one that is cut
  off by a crash or a restart is sent again under its call ID. A `"model"` tool of your own
  needs `:max_retries` and `:resend` for the same. A `Shifu.Plugins.Model.Provider` gets the
  conversation as `:messages`.
- **Examples.** Plugins for approval, pausing, budgets, redaction, compaction, background tests
  and more, in the repository.

### Known limits

- The three APIs were tried against DeepSeek, which has all of them, before the last
  changes to how requests are sent and what they say of earlier reasoning. They weren't
  tried against the services of OpenAI and Anthropic themselves.
- Not tested on macOS, with a real power loss, or with several nodes.
