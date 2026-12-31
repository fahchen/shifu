# Changelog

All notable changes to Shifu are written down here. The format is that of
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0, a minor version
may break what worked before.

## Unreleased

The first version. Nothing is released yet.

### Added

- **Lines on one Tape.** Each line numbers its own entries, so an entry is found by its
  line and its number, such as `{"main", 12}`. The main line is `"main"`, and a fork has
  the number of the call that asked for it: `"5"`, or `"5/2"` for one in that fork. What a
  line goes on from is in its first entry, `:fork_started`, or in a `:thread_rewound`.
- **`Shifu.rewind/3`.** A Session goes back to an earlier position of its Tape: the
  conversation, the plugins' state, `assigns` and the list of plugins. It writes a
  `:thread_rewound` entry, and what was open there as `:cancelled` with `:rewound`.
- **Forks.** `Shifu.fork/3` opens a line that works beside the one it forks from,
  with its own Run, calls, stops and approvals. It is a call: its value is what the
  loop concluded with, for `Shifu.DefaultLoop` the last answer of the model. The fork
  writes that on its own line first, as `:fork_reported`. It has the list of plugins of
  the line it is from, and keeps it.
  `send_input`, `stop`, `background`, `append`, `assign`, `call`, `rewind` and
  `status` take `line:`, `status/1` has `:forks` while some run, and notices of a
  fork come as `{:fork, name, notice}`. A rewind to the end of a finished fork
  takes over what it has.
- **Plugins of a fork.** `Shifu.fork/3` takes `config:`, a name from `:forks`,
  or `plugins:`. `add_plugin`, `update_plugin` and `remove_plugin` take `line:`, and
  a change on one line leaves the others as they were. A fork shares the processes
  of the plugins it has as its parent does, and starts its own for the others. What a
  model's service sends for itself, such as signed reasoning, goes back to that
  service only. `Shifu.thread/2` names a Session as a fork sees it.
- **`Shifu.Forking`.** The tool `fork` lets the model have forks work on tasks,
  several at once, and gets what they conclude as results. A tool with `run: :fork`
  opens a fork that way. The tools `mark` and `rewind` let the model leave a part of
  its work behind with a summary of it, also in a fork. A tool may return
  `{:rewind, to, text}` for that. The default loop doesn't count a request that was
  cancelled with `:forked` or `:rewound` as failed, and a fork tells the model which of
  its calls stayed on the line it was forked from.
- **Plugins that look at the whole Tape.** `init` may return `whole_tape: true`, and a
  rewind doesn't take that plugin's state back. `Shifu.Examples.Budget` and
  `Shifu.Examples.AutoLint` do.
- **The list of plugins is on the Tape.** An entry `:plugins_changed` holds the
  plugins with their options and order, `:tools` and `:forks`. A Session can
  be opened again without `:plugins`. `Shifu.add_plugin/3`, `Shifu.update_plugin/3` and
  `Shifu.remove_plugin/2` change the list while it runs.
- **References in the options of the model.** The `:api_key` and header values of a
  provider under `Shifu.Model`, and `:model_params`, may hold `Shifu.secret/1` and
  `Shifu.variable/1`. They are read for each request. `Shifu.Examples.Vault` is a
  source with a cache.
- **Named secrets and variables.** `Shifu.Secrets` gives them names, `Shifu.secret/1`
  and `Shifu.variable/1` refer to them in the options of other plugins, and
  `Shifu.Secrets.fetch/2` reads them when they are used. A source is an environment
  variable, a module with the `Shifu.Secrets.Source` behaviour or a named function.
  Each read is a call on the Tape; the value of a secret is not in it.
- **Secrets are taken out of the Tape.** Before an entry is written, `Shifu.Secrets`
  replaces the secrets that the open Run has read with `[secret:name]`, unless
  `redact: false`. `Shifu.Secrets.redact/2` does the same for output that doesn't go
  through plugins, and `Shifu.Secrets.hidden_env/1` keeps the variables of secrets
  from a command.
- **Sessions.** `Shifu.start_session/1` starts a Session or goes on with the one on the
  Tape. Inputs, stops, calls and appended entries carry an ID, so that sending one again
  is safe. A stop always works, also when a plugin hangs or the storage is down. A
  Session under a supervisor of your own is started again when it keeps crashing.
- **One tree of processes per Session.** `start_session` waits for the `init` of the
  plugins, not for their processes. Until those have started the Session is
  `:starting`, and what is sent to it waits. `Shifu.status/1` says how the processes of
  each plugin are doing. Closing a Session ends its calls first, then the processes of
  plugins, and holds up no other Session. The main line and each fork have a tree of the
  same kind. If the process that coordinates a line crashes, or the one that applications
  talk to, the tools, forks and plugins of the line end, and it goes on from the Tape: a
  tool that ran is `:unknown`, a request to the model is sent again, and forks are opened
  again. After more than 10 crashes in 5 seconds the line is given up, and if that is the
  main one, the Session ends.
- **Storage that hangs holds up only the line that writes.** Each line writes its own part of
  the Tape and waits for that, so while the storage hangs, its status and a stop are
  answered once the adapter gives up. A long Tape is read beside that. Each adapter ends what
  takes too long itself, after its own `:timeout`, 5 seconds by default, and answers
  `{:error, :timeout}`. In a JSONL Tape each step has that long, so one that takes long to
  read is read all the same. An adapter of your own has to allow reads during appends.
- **Storage that fails loses nothing.** While it is down the state in `Shifu.status/1` is
  `:storage_down`, with what is known so far, tools go on, and what is sent is refused with
  `{:error, :storage_down}`. Then the line looks at the Tape: a group whose answer got lost
  counts as written, so a call that is there runs, and any other one is computed again.
- **Tapes.** `Shifu.Tape.Jsonl` keeps a Tape in a directory with a file of JSON lines for
  each line of the Session, and `Shifu.Tape.Memory` in memory. A group of entries is
  written as a whole or not at all. A Tape with an entry in a version that Shifu doesn't know is refused, and
  nothing converts it.
- **Calls.** Each call has one outcome on the Tape. Calls can be in the background, where they outlive a Run: every call of a tool, or a
  single one. `Shifu.call/4` lets the application start a tool the way a model or a
  plugin does. Nothing is run a second time unless its tool says so.
- **Tools that are tried again.** A `Shifu.Tool` that is safe to run twice can have
  `:max_retries`, with `:retry_delay` and `:max_retry_delay`. All tries are one call with one
  outcome, `:timeout` is for each of them, and a stop ends the wait at once. Subscribers get
  `{:retrying, call_id, reason}`. The reason of an error may say that it is no use, or how
  long to wait, see `t:Shifu.Tool.failure/0`. With `:resend` a call that was cut off by a
  crash or a restart runs again, which is for requests that change nothing.
- **`Shifu.set_timeout/3`** changes the time limit of a call that runs, to a shorter or a
  longer one.
- **Every retry has a limit.** A plugin that breaks is asked again 5 times, within about 6
  seconds. The application gets `{:plugin_crashed, crash}` each time and then
  `{:plugin_failed, plugin}`. A plugin says with `use Shifu.Plugin, on_crash: :fail_run`
  that its Run fails then, which ends with `:plugin_failed`. Without that it is skipped.
  Whatever is sent meanwhile waits for that. `Shifu.ask_again/1` cuts the pause short.
  `init` is asked again up to 5 times after a restart. A line that crashes more than 10
  times in 5 seconds is given up. A Session whose storage doesn't work for a
  minute ends, and says `{:session_failed, reason}` before that. `Shifu.monitor_session/1`
  monitors a whole Session, whatever it ends of.
- **Plugins.** `Shifu.Plugin` has six callbacks, all of them optional, to propose what
  comes next, to change or refuse what gets written, and to keep state. They run
  outside the agent with a time limit. A plugin can be configured more than once,
  with an alias.
- **Tools.** A `Shifu.Tool` is a function with a JSON Schema for its arguments and
  results, which the kernel checks. It can show output while it runs, and set values
  in `assigns`.
- **The default loop.** `Shifu.DefaultLoop` asks the model whenever there is something it
  hasn't seen. If a request has failed, it waits for the application. A long conversation
  can be replaced with a summary.
- **Models.** `Shifu.Model` asks services with the chat completions API of OpenAI, the
  Responses API of OpenAI and the Messages API of Anthropic. Answers are streamed. A
  request that failed is sent again if that can help, after 2, 4 and 8 seconds.
- **Examples.** Plugins for approval, pausing, budgets, redaction, compaction, background
  tests and more, in the repository.

### Changed

- **Breaking: `start_session` returns the ID of the Session.** `{:ok, session}` has the
  string that was given as `:id`, and every function that took an agent takes that. What
  needs the name of a process, such as `GenServer.whereis/1`, gets it from
  `Shifu.thread/2`, which was `Shifu.agent/2`. `init` of a plugin is given that name, a
  tool finds it as `context.thread`, not `context.agent`, and the functions of `Shifu`
  take it as well. `Shifu.Plugin.name/2` and `Shifu.Secrets.fetch/2` take only that name,
  or for the latter the context of a tool.
- **Breaking: a line is called a line, and a fork a fork**, not a branch.
  - The option `:branch` is `:line`, and `:branches` is `:forks`, also in what `status/1`
    returns.
  - The field `branch` of `Shifu.Session` and `Shifu.Tool.Context` is `line`.
  - `Shifu.Branching` is `Shifu.Forking`.
  - A notice of a fork comes as `{:fork, name, notice}`.
  - `:branch_finished` is `:fork_finished`, `{:no_such_branch, name}` is
    `{:no_such_line, name}`, and `{:invalid_branch, name, reason}` is
    `{:invalid_fork, name, reason}`.
- **Breaking: every line numbers its own entries, and is written on its own.**
  - An entry has a `line` and a `number`. What points at an entry or a call is the two of
    them, `{"main", 12}`: `call_id`, `run.started_at`, `source`, `beside`, `from:` of
    `Shifu.fork/3`, where `Shifu.rewind/3` goes back to, the position in `Shifu.status/1`
    and the positions that `Shifu.DefaultLoop` keeps. The start is `{"main", 0}`.
    `Shifu.Entry.position/1` gives it. Two lines have no order, so a plugin that has to
    know which of two entries came later asks `Shifu.Plugin.later?/3`.
  - `Shifu.Tool.Context.idempotency_key` has the line, too: `"s_1:main:7"`.
  - `Shifu.subscribe/2` takes the last number of each line that is known,
    `%{"main" => 12}`, in place of a position.
  - Entries are called after what happened: `:custom` is `:custom_recorded`, `:assigned`
    is `:assigns_changed`, `:configured` is `:plugins_changed`, and `:branched` is
    `:fork_started` or `:thread_rewound`. A fork writes how it ended as `:fork_reported`.
  - A line that leaves a call behind has `:forked` or `:rewound` as the value of that
    outcome, not `:branched`.
  - `append/5` of a Tape adapter gets the line and its last number, and `read/3` returns the
    entries of each line. The snapshots belong to a line, and have a `:number`.
    `read_part/3` is gone, and `load_snapshot/4` always gets the number that a snapshot may
    cover at most.
  - Nothing converts a Tape that was written before, and one can't be opened. What is on
    it stays as it is.
- **Breaking: an adapter has the time limit, not the Session.** `:storage_timeout` is gone.
  An adapter has to answer in time, or it holds up what is written. Those of Shifu take
  `:timeout`, 5 seconds by default, and senders get their `{:error, :timeout}`.
- **Breaking: a conversation has messages, not turns.** `Shifu.Model.Conversation.turns/1`
  is `messages/1`, its type `turn` is `message`, and the request that a
  `Shifu.Model.Provider` gets has `:messages` in place of `:turns`.
- **Breaking: `:on_crash` of a plugin is `:skip` or `:fail_run`**, and `:skip` by default.
  Before, a plugin that broke was asked again without an end, `:stop`, or skipped at its
  first crash. **A plugin that guards something has to say `on_crash: :fail_run`**, or
  what it guards goes on without it once it has broken 6 times in a row.
- **Breaking: options have to be storable.** Anonymous functions, pids, references and
  ports in the options of a plugin fail the start with
  `{:error, {:unstorable_option, plugin, option}}`. Use a named function such as
  `&MyApp.key/0`.
- **Breaking: positions shift by one.** A new Tape begins with `:plugins_changed`, so the
  first input is at `{"main", 2}`. Plugins get to see that entry in `apply_entry/2`,
  which has to have a clause for any entry.
- **Breaking: without `:plugins` a Session has those on its Tape**, not none.
- **`start_session` needs the Tape.** If it can't be read, it returns the error.
- **Breaking: a key may not be written into `:headers`.** The providers of Shifu
  refuse a value in `authorization`, `x-api-key`, `api-key`, `x-goog-api-key`,
  `proxy-authorization` and `cookie`. Use a reference, or a function for all headers.
- **Breaking: `send_input` returns first.** It returns `{:ok, ref}` as soon as the input
  is sent, and the answer comes later, exactly one for each `ref`. Keep the input until
  the answer is `:ok`.

  Before:

  ```elixir
  :ok = Shifu.send_input(agent, "m_1", "Hello")
  ```

  After, in a script or a test:

  ```elixir
  {:ok, ref} = Shifu.send_input(agent, "m_1", "Hello")
  :ok = Shifu.await_reply(ref)
  ```

  After, in a `GenServer`:

  ```elixir
  def handle_info(message, state) do
    case Shifu.check_reply(message, state.ref) do
      {:reply, :ok} -> ...
      {:reply, {:rejected, reason}} -> ...
      {:reply, {:error, reason}} -> ...
      :no_reply -> ...
    end
  end
  ```

- **What breaks says so.** The log has the stacktrace of a storage adapter that raises,
  and the kind of error of a source of `Shifu.Secrets`, without its message. A source
  that calls a function that doesn't exist fails the start of the Session.
- **A tool that crashes takes along what it was linked to**, as a process of its own
  would. Those processes used to go on until the call was written.
- **Each plugin starts its own processes.** A child spec that is wrong stops only that
  plugin, with `{:plugin_processes_failed, plugin, reason}`. It used to fail the start of
  the Session. The processes of a plugin have its `:init_timeout` to start, and one that
  hangs no longer keeps `Shifu.close_session/1` waiting. On closing, the processes of all
  plugins are ended at the same time.
- **Each plugin has a process of Shifu's own**, which runs its callbacks and starts its
  processes. If that one breaks, only this plugin starts again, after a pause, and `init`
  isn't asked again. The application gets `{:plugin_crashed, crash}` with `nil` as the
  callback. The sixth time in a row the plugin is skipped, or the Session ends, as
  `:on_crash` says. That process also runs the tools of the plugin, so their calls end with
  it, those in the background too, as `{:error, {:plugin_crashed, plugin}}`.
  A fork that has to go on without a plugin that the main line has skipped lets the calls
  of its tools that run there come to their end.
- **What a plugin broke on waits for its next try.**
  - Whoever sent an input, a call or an entry used to get the crash at once, and had to send it
    again. If the plugin works within its 6 tries, or is skipped after that, the answer is
    `:ok`. The crash is the answer only if a plugin with `on_crash: :fail_run` is given up.
  - That takes about 6 seconds, and `Shifu.append/4`, `Shifu.assign/4` and `Shifu.call/4` wait
    for 5. `{:error, {:no_reply, reason}}` says that nobody knows: send it again with the same
    ID.
  - The other messages of the line wait as well. A stop, the status and calls that run don't.
  - The result of a call on which such a plugin is given up is `:result_denied` right then, also
    without a Run. It used to wait for a stop.
  - `held` of `Shifu.status/1` has only calls that a plugin holds, not those a plugin broke on.
  - `Shifu.ask_again/1` answers at once, and not after the plugins were asked.
  - Each callback runs in a process of its own.
- **Breaking: `Shifu.Model` tries a request again, not `Shifu.DefaultLoop`.**
  - `:max_retries`, `:retry_delay` and `:max_retry_delay` are options of `Shifu.Model`. The
    loop refuses them.
  - However often a request is sent, it is one `:call_requested` and one `:call_finished`
    on the Tape. Plugins don't hear of the failures before the last one, so
    `Shifu.Examples.Budget` counts all of that once.
  - A request that is cut off by a crash or a restart is sent again under its call ID. It
    used to be `:unknown` with `:lost`, and a new one followed. Its output is shown again
    from the start.
  - During the wait `Shifu.status/1` says `wait: :calls`, not `:retry_delay`, and
    `Shifu.DefaultLoop.retry_model/0` doesn't cut it short. It isn't continued after a
    restart: the request is sent at once.
  - An answer that a plugin denies, or that the loop can't read, isn't asked for again by
    itself. The loop waits for `retry_model/0`, as after any failure.
  - A `"model"` tool of your own needs `:max_retries` and `:resend` for the same.
  - `t:Shifu.DefaultLoop.failure/0` is `t:Shifu.Tool.failure/0`.
- **`Shifu.stop/5` answers once the stop is written.** The processes of the calls have been
  told to end by then, and it no longer waits until they are gone.
- **A fork that can't be started is an `:error` of its call** right away. It used to be
  tried again for ever.

### Known limits

- The three APIs were tried against DeepSeek, which has all of them, before the last
  changes to how requests are sent and what they say of earlier reasoning. They weren't
  tried against the services of OpenAI and Anthropic themselves.
- Not tested on macOS, with a real power loss, or with several nodes.
