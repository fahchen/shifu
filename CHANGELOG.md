# Changelog

All notable changes to Shifu are written down here. The format is that of
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0, a minor version
may break what worked before.

## Unreleased

The first version. Nothing is released yet.

### Added

- **Lines on one Tape.** A new kind of entry, `:branched` (version 2), says from which
  position a line goes on. Entries have a `branch`, `nil` for the main line, and a
  `number` in their line, which the kernel fills in and which is not on the Tape.
- **`Shifu.rewind/3`.** A Session goes back to an earlier position of its Tape: the
  conversation, the plugins' state, `assigns` and the list of plugins. It writes a
  `:branched` entry, and what was open there as `:cancelled` with `:branched`.
- **Branches.** `Shifu.fork/3` opens a line that works beside the one it forks from,
  with its own Run, calls, stops and approvals. It is a call: its value is what the
  loop concluded with, for `Shifu.DefaultLoop` the last answer of the model. A branch
  has the list of plugins of the line it is from, and keeps it.
  `send_input`, `stop`, `background`, `append`, `assign`, `call`, `rewind` and
  `status` take `branch:`, `status/1` has `:branches` while some run, and notices of a
  branch come as `{:branch, name, notice}`. A rewind to the end of a finished branch
  takes over what it has.
- **Plugins of a branch.** `Shifu.fork/3` takes `config:`, a name from `:branches`,
  or `plugins:`. `add_plugin`, `update_plugin` and `remove_plugin` take `branch:`, and
  a change on one line leaves the others as they were. A branch shares the processes
  of the plugins it has as its parent does, and starts its own for the others. What a
  model's service sends for itself, such as signed reasoning, goes back to that
  service only. `Shifu.agent/2` names a Session as a branch sees it.
- **`Shifu.Branching`.** The tool `fork` lets the model have branches work on tasks,
  several at once, and gets what they conclude as results. A tool with `run: :fork`
  opens a branch that way. The tools `mark` and `rewind` let the model leave a part of
  its work behind with a summary of it, also in a branch. A tool may return
  `{:rewind, to, text}` for that. The default loop doesn't count a request that was
  cancelled with `:branched` as failed, and a branch tells the model which of its calls
  stayed on the line it was forked from.
- **Plugins that look at the whole Tape.** `init` may return `whole_tape: true`, and a
  rewind doesn't take that plugin's state back. `Shifu.Examples.Budget` and
  `Shifu.Examples.AutoLint` do.
- **The list of plugins is on the Tape.** A new kind of entry, `:configured`, holds the
  plugins with their options and order, `:tools` and the new `:branches`. A Session can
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
  plugins, and holds up no other Session. What a Session does is decided by a process
  apart from the one that applications talk to, so a crash of either leaves the other
  and the tools running.
- **Storage that hangs holds up nothing but writing.** The Tape is read and written by
  a process of its own, so a stop still ends tools and `Shifu.status/1` still answers.
  After `:storage_timeout`, 5 seconds by default, that process is replaced and the
  Session is computed again from the Tape. A Tape that takes long to read can do it
  in parts, with the optional callback `read_part/3`.
- **Tapes.** `Shifu.Tape.Jsonl` keeps a Tape in a file of JSON lines, and
  `Shifu.Tape.Memory` in memory. A group of entries is written as a whole or not at
  all. A Tape with an entry in a version that Shifu doesn't know is refused, and
  nothing converts it.
- **Calls.** Each call has one outcome on the Tape. Calls go on when the agent crashes,
  and can be in the background, where they outlive a Run: every call of a tool, or a
  single one. `Shifu.call/4` lets the application start a tool the way a model or a
  plugin does. Nothing is run a second time without being asked for.
- **Every retry has a limit.** A plugin that breaks is asked again 5 times, within about 6
  seconds. The application gets `{:plugin_crashed, crash}` each time and then
  `{:plugin_failed, plugin}`. A plugin says with `use Shifu.Plugin, on_crash: :fail_run`
  that its Run fails then, which ends with `:plugin_failed`. Without that it is skipped.
  `init` is tried 5 times after a restart. A Session whose storage doesn't work for a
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
  hasn't seen. A request that failed is sent again if that can help, after 2, 4 and 8
  seconds. A long conversation can be replaced with a summary.
- **Models.** `Shifu.Model` asks services with the chat completions API of OpenAI, the
  Responses API of OpenAI and the Messages API of Anthropic. Answers are streamed.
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
  - The field `branch` of `Shifu.Entry`, `Shifu.Session` and `Shifu.Tool.Context` is
    `line`. A Tape adapter has to give that back.
  - `Shifu.Branching` is `Shifu.Forking`.
  - A notice of a fork comes as `{:fork, name, notice}`.
  - `:branch_finished` is `:fork_finished`, `{:no_such_branch, name}` is
    `{:no_such_line, name}`, and `{:invalid_branch, name, reason}` is
    `{:invalid_fork, name, reason}`.
  - A Tape has the new names, too, and nothing converts it: one that was written before
    with a list of plugins, or with forks, can't be opened.
- **Breaking: a conversation has messages, not turns.** `Shifu.Model.Conversation.turns/1`
  is `messages/1`, its type `turn` is `message`, and the request that a
  `Shifu.Model.Provider` gets has `:messages` in place of `:turns`.
- **Breaking: `:on_crash` of a plugin is `:skip` or `:fail_run`**, and `:skip` by default.
  Before, a plugin that broke was asked again without an end, `:stop`, or skipped at its
  first crash. **A plugin that guards something has to say `on_crash: :fail_run`**, or
  what it guards goes on without it once it has broken 6 times in a row. On a Tape from
  before, `:stop` counts as `:fail_run`.
- **Breaking: what points at an entry is its number.** `call_id`, `run.started_at`,
  `source` and the positions that `Shifu.DefaultLoop` keeps are numbers in the line.
  A plugin that keeps a note of an entry keeps `entry.number`, not `entry.position`.
  Without a `:branched` entry the two are the same.
- **Adapters.** What an adapter is given has a `branch`, which it has to give back, and
  a `number` that is `nil`. An entry read without a `branch` is on the main line.
  A snapshot is a map with a `:position`. An optional `load_snapshot/3` gives the
  latest one that covers no more than a position; `Shifu.Tape.Memory` now keeps the
  last ten. Older snapshots are not used.
- **Breaking: options have to be storable.** Anonymous functions, pids, references and
  ports in the options of a plugin fail the start with
  `{:error, {:unstorable_option, plugin, option}}`. Use a named function such as
  `&MyApp.key/0`.
- **Breaking: positions shift by one.** A new Tape begins with `:configured`, so the
  first input is at position 2. Plugins get to see that entry in `apply_entry/2`, which
  has to have a clause for any entry. An older Shifu refuses such a Tape.
- **Breaking: without `:plugins` a Session has those on its Tape**, not none. A Tape
  from before has to be opened with `:plugins` once, else it is
  `{:error, :no_plugin_list}`.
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

- **A storage that hangs has a time limit**, `:storage_timeout`, 5 seconds by default. Over
  it, senders get `{:error, :storage_timeout}`. That is final, unlike the
  `{:error, :timeout}` of `Shifu.await_reply/2`, whose answer still comes.
- **What breaks says so.** The log has the stacktrace of a storage adapter that raises,
  and the kind of error of a source of `Shifu.Secrets`, without its message. A source
  that calls a function that doesn't exist fails the start of the Session.
- **A tool that crashes takes along what it was linked to**, as a process of its own
  would. Those processes used to go on until the call was written.
- **Each plugin starts its own processes.** A child spec that is wrong stops only that
  plugin, with `{:plugin_processes_failed, plugin, reason}`. It used to fail the start of
  the Session. The processes of a plugin have its `:init_timeout` to start, and one that
  hangs no longer keeps `Shifu.close_session/1` waiting.
- **A branch that can't be started is an `:error` of its call** right away. It used to be
  tried again for ever.

### Known limits

- The three APIs were tried against DeepSeek, which has all of them, before the last
  changes to how requests are sent and what they say of earlier reasoning. They weren't
  tried against the services of OpenAI and Anthropic themselves.
- Not tested on macOS, with a real power loss, or with several nodes.
