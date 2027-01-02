defmodule Shifu do
  @moduledoc """
  Event-sourced agent runtime.

  Every fact about a Session is an entry on its Tape, and the Session is what
  you get by applying those entries in order. Three layers build on that:

    * the kernel writes entries, and runs calls from beginning to end
    * a loop plugin decides when to ask the model
    * the application adds pausing, approval and the like

  This module is what an application uses. Plugins and the tools they bring are
  written against `Shifu.Plugin` and `Shifu.Tool`, storage against `Shifu.Tape`.

      {:ok, session} =
        Shifu.start_session(
          id: "s_1",
          tape: {Shifu.Tape.Memory, server: MyApp.Tapes},
          plugins: [MyApp.Approval, {MyApp.Files, root: "/srv/app"}, MyApp.Loop]
        )

      :ok = Shifu.subscribe(session)
      {:ok, ref} = Shifu.push(session, {:user, "Where is this function defined?"})
      :ok = Shifu.await_reply(ref)

  ## Answers

  Whatever writes to the Tape answers with a `t:reply/0`. `:ok` means that it is
  written. After an `{:error, reason}` it may or may not be: send the same thing
  under the same ID again, it is never written twice. `{:rejected, reason}` is
  final.

  Each line has a process of its own that answers. If the one of a fork isn't there, because
  it is about to start or has just broken, that is `{:error, :restarting}`.

  All of them wait for that answer, except `push/3` and `fork/3`. They return `{:ok, ref}`
  as soon as the input is sent, and the answer comes later, exactly one for each
  `ref`, see `check_reply/2` and `await_reply/2`. So an input isn't received before
  its answer is `:ok`: keep it until then.
  """

  import Shifu.Entry, only: [is_from: 1, is_position: 1]

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Options
  alias Shifu.Kernel.SessionSupervisor

  @main Lines.main()

  @line [line: [type: {:or, [nil, :string]}, default: nil]]
  @meta [meta: [type: {:custom, Options, :map, []}, default: %{}]]
  @pushed [id: [type: :any, default: nil]] ++ @meta ++ @line

  @line_schema Options.schema!(@line)
  @add_schema Options.schema!(
                [
                  before: [
                    type: {:or, [:atom, {:tuple, [:atom, :atom]}]},
                    default: nil
                  ]
                ] ++ @line
              )
  @input_schema Options.schema!(@pushed)
  @call_schema Options.schema!(
                 [background: [type: {:in, [nil, true, false]}, default: nil]] ++ @pushed
               )
  @fork_schema Options.schema!(
                 [
                   id: [type: {:custom, Options, :not_nil, []}, required: true],
                   from: [
                     type: {:or, [nil, {:in, [{"main", 0}]}, {:tuple, [:string, :pos_integer]}]},
                     default: nil
                   ],
                   background: [type: :boolean, default: true],
                   timeout: [type: {:or, [nil, :pos_integer]}, default: nil],
                   config: [type: {:or, [nil, :string]}, default: nil],
                   plugins: [type: {:or, [nil, {:list, :any}]}, default: nil]
                 ] ++ @meta ++ @line
               )

  @typedoc """
  Which Session: its ID, which `start_session/1` returns. It stays good while the
  processes of the Session restart.

  What a plugin or a tool has, a `t:thread/0`, stands for its line of the Session. So
  without `:line` it is that line the functions of this module are about, which is the main
  one for an ID.
  """
  @type session :: String.t() | thread()

  @typedoc """
  The name under which a line of a Session is reached, for `Shifu.Plugin.name/2`. The
  `init` of a plugin gets it, and a tool finds it in its context.
  """
  @type thread :: GenServer.name()

  @type reply :: :ok | {:rejected, reason :: term()} | {:error, reason :: term()}

  @typedoc "Stands for what was pushed and waits for its answer, see `push/3`."
  @opaque ref :: :gen_server.request_id()

  @type option ::
          {:id, String.t()}
          | {:tape, Shifu.Tape.spec()}
          | {:plugins, [Shifu.Plugin.spec()]}
          | {:tools, %{optional(String.t()) => Shifu.Plugin.id()}}
          | {:forks, %{optional(String.t()) => [plugins: [Shifu.Plugin.spec()]]}}
          | {:snapshot_every, pos_integer()}
          | {:max_proposals, pos_integer() | :infinity}
          | {:max_run_restarts, non_neg_integer()}
          | {:plugin_restart_delay, non_neg_integer()}
          | {:leftover_timeout, non_neg_integer()}

  @doc """
  Starts a Session, or continues the one that is on the Tape.

  ## Options

    * `:id` - names the Session. Required.
    * `:tape` - where the entries are stored, see `Shifu.Tape`. Required.
    * `:plugins` - in the order they are asked, see `Shifu.Plugin` for the options
      each of them has. If none of them has a `propose/1`, a warning is logged. The
      list is written to the Tape, and later starts may leave it out, see below.
    * `:tools` - which plugin a tool is from if several bring one of that name, as
      `%{"search" => MyApp.Search}`, or `{MyApp.Search, :docs}` for a plugin with an
      alias. Without it such a Session doesn't start.
    * `:forks` - named lists of plugins for forks, as
      `%{"research" => [plugins: [MyApp.Search, MyApp.Loop]]}`. They are checked and
      written to the Tape. `fork/3` takes one by its name, with `:config`.
    * `:snapshot_every` - number of entries between two snapshots, 100 by default
    * `:max_proposals` - how many proposals in a row are written while nothing else
      happens, 100 by default. After that the plugins aren't asked any more until the
      next message, and subscribers get a notice: usually a plugin forgot when to stop.
      With `:infinity` such a plugin fills the Tape, until somebody notices.
    * `:max_run_restarts` - how often in a row a Run is cut off by a crash and goes on, 5 by
      default. The next time it ends as `:crashed`, and the line waits for an input. A Run
      that ends in any other way than `:failed` has the count begin anew.
    * `:plugin_restart_delay` - milliseconds before each restart of a plugin whose process
      broke, 1000 by default. After five in a row it is given up.
    * `:leftover_timeout` - milliseconds that each process which a killed Session, or a
      killed process of a plugin, has left behind may take to end, 5000 by default. Then it
      is killed, too. What replaces it starts only after that.

  ## The list of plugins

  `:plugins`, `:tools` and `:forks` are on the Tape, in a `:plugins_changed` entry, which
  is the first one of a new Tape. `add_plugin/3`, `update_plugin/3` and
  `remove_plugin/2` change the list while the Session runs, the last one while it is idle.

    * Without `:plugins` the Session has the list on its Tape. A Tape without one that
      has entries can't be started that way, which is `{:error, :no_plugin_list}`.
      `:tools` and `:forks` go with `:plugins`, on their own they are
      `{:error, {:needs_plugins, option}}`.
    * With the same `:plugins`, `:tools` and `:forks` as the last time, the list on
      the Tape counts, with the changes made at runtime.
    * With others, the application has changed its configuration: they replace the
      list on the Tape.

  Options have to be storable: no anonymous functions, pids, references or ports,
  anywhere inside them. A named function such as `&MyApp.key/0` is fine. Otherwise it
  is `{:error, {:unstorable_option, plugin, option}}`. A secret that is written into an
  option is on the Tape, so give its name, see `Shifu.Plugins.Secrets`.

  An option with a wrong value is `{:error, {:invalid_option, option}}`, without the value, or
  `{:error, {:invalid_option, plugin, option}}` for those that each plugin has. One that is
  missing or unknown raises an `ArgumentError`.

  This returns once `init` of each plugin has answered, or with what one of them did
  wrong. The processes that plugins bring start after that. Until they have, `status/1`
  says `:starting`: no plugin is asked, no tool starts, and what is sent waits. A stop
  and `status/1` don't.

  The Tape is read for this. If it can't be, this is `{:error, reason}`, and there is no
  Session. How long the storage may take is up to its adapter, see `Shifu.Tape`.

  If a Session of the same ID is just being closed, this waits until it is gone.

  The Session runs under a supervisor of Shifu and isn't linked to the caller.
  If it keeps crashing it is given up, and has to be started again. To have it
  started again by itself, add `{Shifu, options}` to a supervisor of your own instead.
  """
  @spec start_session([option()]) :: {:ok, String.t()} | {:error, term()}
  def start_session(opts) do
    with {:ok, prepared} <- SessionSupervisor.prepare(opts),
         {:ok, _pid} <- SessionSupervisor.start(prepared),
         do: {:ok, opts[:id]}
  end

  @doc """
  The child specification of a Session, for a supervisor of your own.

  That one starts it again when it is given up, as `:permanent` says. Whatever
  makes it crash over and over then counts as restarts of your supervisor. For
  another restart, use `Supervisor.child_spec({Shifu, options}, restart: :temporary)`.
  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    # Shifu's own supervisor gives a Session up. This is for one that doesn't.
    changes = [id: {__MODULE__, opts[:id]}, restart: :permanent]
    Supervisor.child_spec({SessionSupervisor, opts}, changes)
  end

  @doc """
  Ends the processes of a Session that `start_session/1` started.

  Its Tape stays. This is not a stop: a Run that is open goes on when the
  Session is started again.

  The calling process closes it, and waits until its processes have ended: the calls
  first, then the processes of plugins, then the rest. There is no time limit, and it
  holds up no other Session. A call that is cut off this way is `:unknown` with
  `:lost`, unless its tool has another try left, or `:resend`, as the one of `Shifu.Plugins.Model`
  has: then it runs again once the Session is started again. One in the background is
  `:unknown` with `:restarted` in any case.
  """
  @spec close_session(String.t()) :: :ok | {:error, :not_found}
  def close_session(id), do: SessionSupervisor.close(id)

  @doc """
  Monitors a whole Session, as `Process.monitor/1` does a process.

      {:ok, ref} = Shifu.monitor_session("s_1")

  Once the Session has ended, for whatever reason, the caller gets
  `{:DOWN, ref, :process, pid, reason}`: also if its processes crashed too often, when
  nothing is left that could send a notice. The Tape stays, so the application can start
  it again. If the storage is what broke, it had better wait a while first.
  """
  @spec monitor_session(String.t()) :: {:ok, reference()} | {:error, :not_found}
  def monitor_session(id) do
    case Names.whereis({:session, id}) do
      nil -> {:error, :not_found}
      pid -> {:ok, Process.monitor(pid)}
    end
  end

  @doc """
  The name of the process of a line of a Session, whether it is running or not. Without
  `line` that is the main one.

  `Shifu.Plugin.name/2` finds the processes of that line with it. A callback of a plugin
  has both in its session: `thread(session.id, session.line)`.
  """
  @spec thread(String.t(), Entry.line()) :: thread()
  def thread(id, line \\ "main"), do: LineName.thread(id, line)

  @doc """
  Adds a plugin to a Session that runs, at the end of the list or before another one.

      :ok = Shifu.add_plugin(session, {WebSearch, site: "hexdocs.pm"}, before: MyApp.Loop)

  With `:line`, which `update_plugin/4` and `remove_plugin/3` take too, it is the
  list of that fork. A change on one line leaves the others as they were. One that
  would end or restart processes that a fork still shares is `{:error, :busy}`.

  Its `init` is asked, and what would keep a Session from starting with the new list
  is the error: `{:duplicate_plugin, plugin}`, `{:duplicate_tool, name, plugins}`,
  `{:missing_tool, name, plugin}`, `{:unstorable_option, plugin, option}`, a
  `t:Shifu.PluginCrash.t/0` and so on. Nothing changes then. `{:no_such_plugin, plugin}`
  says that there is none to put it before.

  `:ok` says that the new list is on the Tape. It counts from the next entry on: the
  Session is computed again with it from the start of the Tape, as after a restart, so
  a long Tape takes a while. Calls that run go on. Processes that the plugin brings
  start then, and until they are up nothing is proposed and no call starts, see
  `status/1`. Other things go on, so its callbacks may be asked before.

  Changes are made one after the other. `{:error, :storage_down}`, `{:error, :restarted}`
  and `{:error, {:no_reply, reason}}` say that nobody knows: the list may be on the
  Tape or not, and `status/1` doesn't say either. Making the change again is safe, it
  is an error then if it was there, such as `{:duplicate_plugin, plugin}`.

  A model has no tool for this. Only the application can do it.
  """
  @spec add_plugin(session(), Shifu.Plugin.spec(), [
          {:before, Shifu.Plugin.id()} | {:line, Entry.line()}
        ]) :: reply()
  def add_plugin(session, plugin, opts \\ []) do
    opts = Options.validate!(opts, @add_schema)
    configure(session, {:add, plugin, opts[:before]}, line: opts[:line])
  end

  @doc """
  Replaces the options of a plugin, all of them. Its alias stays. See `add_plugin/3`.

      :ok = Shifu.update_plugin(session, WebSearch, site: "elixir-lang.org")

  Its `init` is asked again. Processes of it whose child specification is as before go
  on, the others are ended and started again, also if a tool of it runs.

  If `:redact` of `Shifu.Plugins.Secrets` is turned off, what was read before that is still taken
  out, until the line is idle.
  """
  @spec update_plugin(session(), Shifu.Plugin.id(), keyword(), line: Entry.line()) :: reply()
  def update_plugin(session, plugin, plugin_opts, opts \\ []) when is_list(plugin_opts),
    do: configure(session, {:update, plugin, plugin_opts}, opts)

  @doc """
  Takes a plugin out of the list. See `add_plugin/3`.

  The line has to be idle, and no call of it may be open, also none in the background:
  otherwise it is `{:error, :busy}`, as with `rewind/4`. Try again after `{:idle, line}`,
  or stop what goes on first. So no plugin is taken away from what still counts on it.

  Its private state is gone, what it has written to `assigns` stays. Its processes stop.
  It is an error while another plugin needs one of its tools.
  """
  @spec remove_plugin(session(), Shifu.Plugin.id(), line: Entry.line()) :: reply()
  def remove_plugin(session, plugin, opts \\ []), do: configure(session, {:remove, plugin}, opts)

  # `init` of a plugin may take its time, which has limits of its own.
  defp configure(session, change, opts),
    do: ask(session, line(opts), {:configure, change}, :infinity)

  @doc """
  Goes back to an earlier position of the Tape: the line goes on from there, with
  the conversation, every plugin's state, the `assigns` and the list of plugins as
  they were then. Nothing is taken off the Tape, a `:thread_rewound` entry says where
  the line goes on.

      :ok = Shifu.rewind(session, "r_1", {"main", 12})

  `{"main", 0}` is a blank start. What has happened outside, such as a changed
  file or a sent message, stays.

  `:ok` once it is written. Sent again with the same `id`, which may be any term but
  `nil`, it is `:ok` and nothing more is written.

    * `{:error, :busy}` - a Run or a call is open. Stop it first.
    * `{:error, {:no_such_position, position}}` - the line never was there. A position
      is one on the path of the line or on one that it had before, or the last one of
      an idle fork.
    * `{:error, reason}` - a plugin that comes back with the list couldn't start, or
      the Session can't write for now

  Going to the end of an idle fork takes over what that has, and the fork is closed then. So is
  one that was opened after the position, with what it is at. Any other goes on as before. A
  fork goes back no further than to what it was told first.

  Calls that were open at that position are written as `:cancelled` with `:rewound`
  as their value, and the Run of then is finished. Nothing is run again, and the IDs
  of what the application has sent stay taken.

  Entries of plugins with `whole_tape: true` don't go back, see `Shifu.Plugin`.
  """
  @spec rewind(session(), term(), Entry.from(), line: Entry.line()) :: :ok | {:error, term()}
  def rewind(session, id, position, opts \\ []) when id != nil and is_from(position),
    do: ask(session, line(opts), {:rewind, Entry.thread_rewound(position, id)}, :infinity)

  @doc """
  Pushes something to the Session: what the user says, a tool to run, or whatever else comes
  from outside.

      {:ok, ref} = Shifu.push(session, {:user, "Fix the login test"})
      {:ok, ref} = Shifu.push(session, {:user, "Deploy it"}, id: "m_42", meta: %{channel: "C1"})
      {:ok, ref} = Shifu.push(session, {:sensor, %{t: 62}})
      {:ok, ref} = Shifu.push(session, {:call, "sync_calendar", %{days: 7}}, id: "c_1")

  | what | on the Tape |
  | --- | --- |
  | `{source, content}` | `:input_received`. `source` is an atom that says where it comes from, and a string there. |
  | `{:call, tool, args}` | `:call_requested`, with `{:app, id}` as its source |

  It waits until no Run is open. The next Run takes all that waits by then, writes one after
  the other in the order in which they came, and asks the model if there is an input among
  them. A stop ends the Run that is open, and what waits begins right after that. It can't
  be taken back: keep what somebody may think better of until you want it to be done.

  `{:ok, ref}` only says that it waits. The calling process gets exactly one answer for each
  `ref` once it is written, see `check_reply/2` and `await_reply/2`. Until then it is in
  memory only, so keep it as well: if the answer is an error, send it again.

  ## Options

    * `:id` - makes it safe to send it again: one that is on the Tape isn't written twice and
      nothing runs twice, and the answer is `:ok`, whatever it says this time. Without one it
      gets one of its own, and whoever sends it again has it done again.
    * `:meta` - a map that is written with it, for what isn't part of the content, such as who
      sent it. If the default loop is to ask the model because a call has ended, there has to
      be `%{wake: true}` in there. Without it the model sees the result with its next request.
    * `:line` - of a fork, the main line without it
    * `:background` - only of a call: `true` to have it in the background from the start, so
      that no Run waits for it and only a stop of the call itself ends it. `false` to have the
      Run wait, even for a tool that says otherwise. Without it, that is up to the tool.

  ## Answers for a call

  `:ok` doesn't wait for the tool. What comes of it is a `:call_finished` entry, for whoever
  has subscribed. Besides the answers of every `t:reply/0` there are

    * `{:error, {:held, reason}}` - a plugin has it wait. Nothing is written, and nobody
      keeps it: push it again with the same ID when `reason` is dealt with.
    * `{:rejected, reason}` - a plugin denied it, or it is a mistake: `:not_registered` if
      no tool has that name, `{:invalid_args, errors}` if the arguments don't match its
      schema. Nothing is written, unlike a denied call of the model, which has to
      learn of that.

  ## Approval

  Plugins see `{:app, id}` as the source of a call. If the tool has a schema, the
  arguments have strings as keys by then, and other plugins may have changed them. So
  to approve a call for `Shifu.Examples.Approval`:

      decision = %{source: {:app, "d_1"}, args: %{"env" => "prod"}}
      :ok = Shifu.append(session, "a_1", Shifu.Entry.custom_recorded("approved", decision))
      {:ok, ref} = Shifu.push(session, {:call, "deploy", %{env: "prod"}}, id: "d_1")
  """
  @spec push(
          session(),
          {source :: atom(), content :: term()} | {:call, tool :: String.t(), args :: term()},
          [
            {:id, term()}
            | {:meta, map()}
            | {:line, Entry.line()}
            | {:background, boolean() | nil}
          ]
        ) :: {:ok, ref()}
  def push(session, what, opts \\ [])

  def push(session, {:call, tool, args}, opts) when is_binary(tool) do
    opts = Options.validate!(opts, @call_schema)
    source = {:app, opts[:id] || generate_id()}
    entry = Entry.call_requested(tool, args, source: source, background: opts[:background])
    {:ok, send_push(session, opts[:line], put_in(entry.data.meta, opts[:meta]))}
  end

  def push(session, {source, content}, opts)
      when is_atom(source) and source not in [nil, :call] do
    opts = Options.validate!(opts, @input_schema)
    said = [source: Atom.to_string(source), meta: opts[:meta]]
    entry = Entry.input_received(opts[:id] || generate_id(), content, said)
    {:ok, send_push(session, opts[:line], entry)}
  end

  defp send_push(session, line, entry) do
    refuse_inside_a_callback()
    send_request(session, line, {:push, entry})
  end

  defp generate_id, do: Base.url_encode64(:crypto.strong_rand_bytes(12))

  @doc """
  Tells whether a message to the calling process is the answer for `ref`.

  It is for the process that pushed something, in its `handle_info` for instance. Any
  other message is `:no_reply`, and stays yours to handle.

      def handle_info(message, state) do
        case Shifu.check_reply(message, state.ref) do
          {:reply, :ok} -> # it is on the Tape
          {:reply, {:rejected, reason}} -> # a plugin refused it, don't send it again
          {:reply, {:error, reason}} -> # nobody knows, send it again with the same ID
          :no_reply -> # another message
        end
      end
  """
  @spec check_reply(message :: term(), ref()) :: {:reply, reply()} | :no_reply
  def check_reply(message, ref) do
    case :gen_server.check_response(message, ref) do
      :no_reply -> :no_reply
      response -> {:reply, answer(response)}
    end
  end

  @doc """
  Waits for the answer for `ref`, in the process that pushed something.

  That may take as long as the Run that is open. When `timeout` milliseconds are over first,
  it is `{:error, :timeout}`. The answer still comes, so it can be waited for again.

      {:ok, ref} = Shifu.push(session, {:user, "Hello"}, id: "m_1")
      :ok = Shifu.await_reply(ref)
  """
  @spec await_reply(ref(), timeout()) :: reply()
  def await_reply(ref, timeout \\ :infinity) do
    case :gen_server.wait_response(ref, timeout) do
      :timeout -> {:error, :timeout}
      response -> answer(response)
    end
  end

  defp answer({:reply, reply}), do: reply

  # The process of the line isn't there, or has ended.
  defp answer({:error, {reason, _process}}),
    do: {:error, {:no_reply, Crash.without_args(reason)}}

  @doc """
  Writes a custom entry, for the plugins to act on, or values for `assigns`.

      Shifu.append(session, "a_1", Shifu.Entry.custom_recorded("approved", decision))

  As with `push/3`, a second entry with the same ID is `:ok` and isn't written,
  whatever is in it.

  A custom entry may have any `:version`. Values for `assigns` have the one that
  `Shifu.Entry.assigns_changed/2` gives them, and another one raises.
  """
  @spec append(session(), entry_id :: term(), Entry.t(), line: Entry.line()) :: reply()
  def append(session, entry_id, %Entry{type: type} = entry, opts \\ [])
      when type in [:custom_recorded, :assigns_changed] do
    if not Entry.known_version?(entry) do
      raise ArgumentError, "an entry of the type #{inspect(type)} can't have another version"
    end

    ask(session, line(opts), {:take, put_in(entry.data.entry_id, entry_id)})
  end

  @doc """
  Sets a value in `assigns`, which all plugins and tools can read.

      Shifu.assign(session, :mode, :plan)

  It is written to the Tape, and a plugin may change or deny it. Plugins are asked
  again what to do next, but it opens no Run.

  Sent twice, it is written twice. To avoid that, or to set several values at once,
  use `append/3`:

      Shifu.append(session, "a_2", Shifu.Entry.assigns_changed(%{mode: :plan, title: "Fix it"}))
  """
  @spec assign(session(), term(), term(), line: Entry.line()) :: reply()
  def assign(session, key, value, opts \\ []),
    do: ask(session, line(opts), {:take, Entry.assigns_changed(%{key => value})})

  @doc """
  Opens a fork: a line of its own that goes on from a position of this one, is told
  `text`, and works while this one does.

      {:ok, ref} = Shifu.fork(session, "Find out why the tests are slow", id: "f_1")

  It is a call, with `"fork"` as its tool. So plugins are asked, a stop ends it, and
  it ends in a `:call_finished` entry: the value is what the loop concluded with, for
  `Shifu.Plugins.DefaultLoop` the last answer of the model. Nothing else of the fork comes
  back. `Shifu.rewind/4` to the last position of a fork that is idle takes over
  what it has.

  The entries of a fork have its name as their `line`, which other functions
  here take as an option. `status/2` names all that aren't closed.

  ## A fork goes on

  A fork that has answered is idle, and remembers all it did. `push/3` with its `:line` gives
  it more to do, and it is started for that if it has no process, as after a restart. The line
  it was opened from gets a `:fork_reported` with what it concludes then, also if that is that
  it was stopped, and `Shifu.Plugins.DefaultLoop` tells the model so with its next request. The model
  has the tools `continue_fork` and `close_fork` with `Shifu.Plugins.Forking`. `close_fork/2` is for one
  that nobody needs any more.

  ## Options

    * `:id` - as that of `push/3`, and it is required.
    * `:from` - the position that the fork goes on from. It has to be on the path of the
      line that is forked. `{"main", 0}` is a blank start, and without it the fork goes
      on from the end.
    * `:line` - the line to fork, the main line without it
    * `:background` - `false` to have the Run wait for the fork. `true` by default.
    * `:timeout` - milliseconds after which the fork is stopped, and the call ends as
      `{:error, :timeout}`. None by default. It counts anew each time the fork goes on.
    * `:meta` - as that of `push/3`
    * `:config` - the name of one of the lists in `:forks`, for the fork to use
    * `:plugins` - a list of its own, as for `start_session/1`. Not with `:config`.

  Without either the fork has the list the forked line has when it opens. The Tape
  always holds the list, never the name, and the fork keeps it over restarts. What
  a fork names is checked before anything is written:
  `{:error, {:no_such_config, name}}`, or what `start_session/1` would say of the
  list. What only `init` of a plugin finds out ends the call as `{:error, reason}`.

  A plugin that the fork has as the forked line does, with the same options, shares
  its processes. Any other gets processes of its own, see `Shifu.Plugin.name/2`.

  It waits as anything that is pushed, and is answered like a call, see `push/3`. The answer
  is `{:error, {:no_such_position, from}}` for a `:from` that isn't on the path of the line.
  """
  @spec fork(session(), text :: term(), [
          {:id, term()}
          | {:from, Entry.from() | nil}
          | {:line, Entry.line()}
          | {:background, boolean()}
          | {:timeout, pos_integer() | nil}
          | {:meta, map()}
          | {:config, String.t() | nil}
          | {:plugins, [Shifu.Plugin.spec()] | nil}
        ]) :: {:ok, ref()}
  def fork(session, text, opts) do
    opts = opts |> Options.validate!(@fork_schema) |> Map.new()

    if opts.config != nil and opts.plugins != nil,
      do: raise(ArgumentError, "a fork takes :config or :plugins, not both")

    args = %{text: text, from: opts.from}
    extra = Map.take(opts, [:timeout, :config, :plugins])
    args = Map.merge(args, Map.reject(extra, &match?({_key, nil}, &1)))
    call_opts = [source: {:app, opts.id}, background: opts.background]
    entry = Entry.fork_requested(args, call_opts)

    {:ok, send_push(session, opts.line, put_in(entry.data.meta, opts.meta))}
  end

  @doc """
  Closes a fork that nobody needs any more, and all forks that it has opened.

      :ok = Shifu.close_fork(session, "21")

  What it is at is stopped first, and whoever waits for it hears that it was `:cancelled`. Then
  each of them writes a `:fork_closed`, the lowest first. `:ok` says that all of that is on the
  Tape, also if the fork was closed before. From then on the fork takes nothing more: anything
  sent to it is `{:rejected, :fork_closed}`. If the node goes down halfway, only those that have
  written it are closed, so close the fork again then.

  A fork that isn't closed stays, and goes on with whatever it is sent, see `push/3`. It is
  closed by itself if the line that it was opened from goes back to before that, see `rewind/4`,
  or if it kept breaking.

  It waits for as long as the fork takes to stop. While the storage is known to be down, the
  answer is `{:error, :storage_down}`, and nothing is closed.

  `{:error, {:no_such_line, line}}` if there is no such fork.
  """
  @spec close_fork(session(), Entry.line()) :: :ok | {:error, term()}
  def close_fork(session, line) when is_binary(line) do
    {id, _own} = target(session, nil)
    ask(id, Lines.parent(line), {:close_fork, line}, :infinity)
  end

  @doc """
  Stops the open Run, or one call.

  Answers once the stop is on the Tape. From then on no new call starts, and the
  processes of the ones it covers have been told to end, which they do at once. One that
  waits to be tried again is over. One that has its result by then keeps it. No plugin can
  prevent a stop. Stopping the Run leaves calls in the background alone. An input after the
  stop starts the next Run.

  With an error the stop isn't on the Tape yet, or nobody can tell. The processes are
  killed all the same, and it is written once the storage works again, or once a Session
  that is `:starting` has read its Tape. If its process crashes before the stop is written, it is
  forgotten, so send it again until the answer is `:ok`. With the same ID it is
  written once.

  `meta` is written with the stop, for instance who pressed the button.
  """
  @spec stop(session(), stop_id :: term(), Entry.target(), meta :: map(), line: Entry.line()) ::
          reply()
  def stop(session, stop_id, target, meta \\ %{}, opts \\ []),
    do: ask(session, line(opts), {:stop, Entry.stop_requested(target, stop_id, meta)})

  @doc """
  Moves a foreground call to the background. The call itself just goes on, and the
  Run no longer waits for it.

  The metadata is merged with that of the call. One that belongs there from the start
  has `background: true`, see `push/3` and `Shifu.Tool`.
  """
  @spec background(session(), Entry.call_id(), map(), line: Entry.line()) :: reply()
  def background(session, call_id, meta \\ %{}, opts \\ []) when is_map(meta),
    do: ask(session, line(opts), {:background, call_id, meta})

  @doc """
  Moves a background call to the foreground. It joins the open Run, or opens a
  Run of kind `:call` that waits for the call without requesting the model.

  The task keeps running, but now shares the fate of its Run: a stop or crash of
  that Run ends it. Plugins may deny the move. A call that is already in the
  foreground stays there; one that has ended or is being stopped is rejected. While the
  open Run is being stopped the answer is `{:error, :run_stopping}`, so try again after that.
  """
  @spec foreground(session(), Entry.call_id(), line: Entry.line()) :: reply()
  def foreground(session, call_id, opts \\ []),
    do: ask(session, line(opts), {:foreground, call_id})

  @doc """
  Changes the time limit of a call that runs, in milliseconds or `:infinity`.

  It counts from when the call began, or the try that is going on: a tool that has run for
  two minutes and gets one is over at once, and ends as after any time limit. With a later
  one it just goes on. Tries that come after that have the same limit, see `Shifu.Tool`.
  Nothing of this is on the Tape.

      :ok = Shifu.set_timeout(session, call_id, to_timeout(minute: 10))

  Answers

    * `:ok` if the call was still running
    * `{:rejected, :not_open}` if it has ended, or there is none of that ID
    * `{:rejected, :fork}` for the call of a fork, which has the `:timeout` of `fork/3`
    * `{:rejected, :fork_closed}` for a call on a fork that is closed
    * `{:error, :not_running}` if it is on the Tape and hasn't started, or if the Session has
      yet to read the Tape. Try again.
  """
  @spec set_timeout(session(), Entry.call_id(), timeout()) :: reply()
  def set_timeout(session, {line, _number} = call_id, timeout)
      when timeout == :infinity or (is_integer(timeout) and timeout > 0),
      do: ask(session, line, {:set_timeout, call_id, timeout})

  @doc """
  How a call is, on any line. `:running` is also one that has yet to start.

      {:ok, {:ok, %{status: 0}}} = Shifu.call_state(session, {"main", 6})
      {:ok, {:unknown, :lost}} = Shifu.call_state(session, {"main", 9})

  A call that was cut off by a crash may have no outcome on the Tape, see `Shifu.Entry`, so
  ask here instead of looking for one. This reads the whole Tape. `{:rejected, :not_found}`
  means that there is no such call. It is `{:error, reason}` if the storage answers with an
  error, and `{:error, {:no_reply, reason}}` if the process that reads breaks.
  """
  @spec call_state(session(), Entry.call_id()) ::
          {:ok, :running | {Entry.outcome(), term()}}
          | {:rejected, :not_found}
          | {:error, term()}
  def call_state(session, call_id) when is_position(call_id) do
    with {:ok, :none} <- ask(session, @main, {:call_state, call_id}, :infinity),
         do: {:rejected, :not_found}
  end

  @doc """
  Has the plugins asked again what to do next.

  If one broke, it is tried again at once, and not after the pause. The answer doesn't wait
  for what comes of that, see `status/1`.
  """
  @spec ask_again(session()) :: :ok | {:error, term()}
  def ask_again(session), do: ask(session, nil, :ask_again)

  @doc """
  What the Session is doing.

    * `state` - `:starting` until plugins are ready, then `:ready`, or `:storage_down`
      as long as the Tape can't be read or written. Besides `plugins`, the other keys aren't
      there while it is `:starting`, or if the Tape was never read.
    * `plugins` - how the processes of each are doing: `:no_processes`, `:starting`,
      `:running` or `:stopped`
    * `position` - of the last entry of the line
    * `behind` - how many entries the plugins have not seen yet, for instance after
      a restart. Their `assigns` are older by that.
    * `run` - the open Run, or `nil`
    * `calls` - what is not finished, in the background too, also a call that waits to be
      tried again
    * `queue` - how many wait that were pushed
    * `held` - calls that plugins propose and another plugin holds, with the reason. One
      that was pushed isn't in there, whoever sent it has the reason.
    * `wait` - what the plugins wait for
    * `broken` - the plugin that broke last, until something has worked again, and the
      ones that are skipped, as `t:Shifu.PluginCrash.t/0`
    * `assigns` - what the application, the plugins and the tools share
    * `forks` - the status of each fork that isn't closed, by name. Only there if there are
      some. One that is idle and wasn't needed since the Session was started is
      `%{state: :idle}`, and one that doesn't answer in a second `%{state: :starting}`.

  With `line: name` it is that of one fork, or `{:rejected, :fork_closed}`.
  """
  @spec status(session(), line: Entry.line()) :: map() | {:error, term()} | {:rejected, term()}
  def status(session, opts \\ []) do
    case target(session, line(opts)) do
      {_id, @main} = main -> with_forks(main, request(main, :status))
      fork -> request(fork, :status)
    end
  end

  # In milliseconds, for all forks together: one that doesn't answer holds up the
  # status of the others no longer than that.
  @fork_status_timeout 1_000

  defp with_forks(main, %{} = status) do
    case request(main, :forks) do
      [_first | _rest] = names -> Map.put(status, :forks, fork_statuses(main, names))
      _none -> status
    end
  end

  defp with_forks(_main, error), do: error

  # One that was closed meanwhile is left out.
  defp fork_statuses({id, @main}, names) do
    requests = for name <- names, do: {name, send_request(id, name, :status)}

    until = System.monotonic_time(:millisecond) + @fork_status_timeout

    for {name, request} <- requests,
        answer = :gen_server.receive_response(request, {:abs, until}),
        answer != {:reply, {:rejected, :fork_closed}},
        into: %{},
        do: {name, fork_status(answer)}
  end

  defp fork_status({:reply, %{} = status}), do: status
  defp fork_status(_no_answer), do: %{state: :starting}

  @doc """
  Sends what happens in the Session to the calling process.

    * `{:shifu, id, {:entry, entry}}` for each entry, once. Those of one line come in
      order, and there is no order between two lines.
    * `{:shifu, id, {:notice, notice}}` for what is not on the Tape. A notice that
      is missed is gone, `status/1` shows what still matters.

  `seen` says up to which number of each line the caller has the entries, such as
  `%{"main" => 12, "21" => 3}`, so that it goes on from there. It gets all of any other
  line.

  All of this comes from the process of the main line, also for a fork. If that one breaks, the
  tools, forks and plugins of the whole Session end with it, and the next one goes on from
  the Tape and knows no subscribers. Monitor it, and subscribe again with the numbers of the
  last entries you got:

      session |> Shifu.thread() |> GenServer.whereis() |> Process.monitor()

  ## Notices

  What a fork has to say comes as `{:shifu, id, {:fork, name, notice}}`.

  A `plugin` in here is its module, or `{module, alias}`, see `t:Shifu.Plugin.id/0`.

    * `{:plugin_crashed, crash}` - once for each try, see `Shifu.PluginCrash`
    * `{:plugin_failed, plugin}` - it broke with every try. It is skipped now, or the Run
      fails, see `:on_crash` in `Shifu.Plugin`.
    * `{:session_failed, reason}` - the Session ends right after this, because its
      storage didn't work for a minute, `{:storage, reason}`, or a plugin that may not be
      skipped broke with every try, `{:plugin_crashed, plugin}`: its `init` after a restart,
      or its process. It is `:background_run_crashed` if the process that runs the calls in
      the background kept crashing. If it ends because its processes crash too often, there is
      no notice, see `monitor_session/1`.
    * `{:invalid_proposal, plugin, reason, entry}` - the plugin proposed something that
      isn't allowed, so all of its proposal was dropped and the next plugin was asked
    * `{:left_processes, plugin, callback}` - the callback returned and left processes that
      were linked to it, which are killed. Only told the first time.
    * `{:ignored_change, plugin, fields}` - its `c:Shifu.Plugin.apply_entry/2` changed
      something of the Session that only the kernel may change, such as `:run`. Only
      told the first time.
    * `{:unchecked_result, call_id, result}` - a plugin that may not be skipped crashed on it
      with every try, or a plugin did once the call was to stop. The Tape says that there
      was a result, but not which. What the tool wanted in `assigns` is dropped.
    * `{:output, call_id, chunk}` - what a tool streams while it runs. None comes
      after the entry with the outcome.
    * `{:retrying, call_id, reason}` - a try of this call has failed, and there is another
      one after a while, see `:max_retries` of `Shifu.Tool`. What it has streamed so far
      doesn't count any more. No plugin has checked the reason, so it may hold a secret.
    * `{:plugin_processes_started, plugin}` - all of them run
    * `{:plugin_processes_failed, plugin, reason}` - one of them didn't start, or not in
      time, or has a wrong child spec, so none runs
    * `{:plugin_processes_stopped, plugin}` - they crashed too often
    * `{:idle, line}` - no Run is open on that line and nothing is left to do, until
      something happens. Calls in the background may still run. It comes after the
      entries that led to it.
    * `{:too_many_steps, number}` - plugins keep proposing entries without
      anything else happening. They are asked again after the next message.
  """
  @spec subscribe(session(), %{optional(Entry.line()) => non_neg_integer()}) ::
          :ok | {:error, term()}
  def subscribe(session, seen \\ %{}) when is_map(seen) do
    unless Enum.all?(seen, &last_number?/1) do
      raise ArgumentError,
            "expected the last number that is known of each line, such as " <>
              "%{\"main\" => 12}, got: #{inspect(seen)}"
    end

    {id, _line} = target(session, nil)
    ask(id, @main, {:subscribe, self(), seen, :start})
  end

  defp last_number?({line, number}),
    do: is_binary(line) and is_integer(number) and number >= 0

  defp line(opts), do: Options.validate!(opts, @line_schema)[:line]

  # Without a line it is the one that the name stands for.
  defp target(id, line) when is_binary(id), do: {id, line || @main}

  defp target(thread, line) do
    {id, own} = LineName.line(thread)
    {id, line || own}
  end

  @doc false
  # For what asks from inside: a tool, or a process of a plugin.
  @spec call_now(session(), Entry.line() | nil, Entry.t()) ::
          {:ok, {Entry.outcome(), term()}} | {:rejected, term()} | {:error, term()}
  def call_now(session, line, entry), do: ask(session, line, {:call_now, entry}, :infinity)

  defp ask(session, line, request, timeout \\ 5_000),
    do: session |> target(line) |> request(request, timeout)

  # Without an answer nobody knows what happened, which is not the caller's crash.
  defp request(target, request, timeout \\ 5_000) do
    refuse_inside_a_callback()
    {thread, request} = address(target, request)
    GenServer.call(thread, request, timeout)
  catch
    :exit, reason -> {:error, {:no_reply, reason}}
  end

  defp send_request(session, line, request) do
    {thread, request} = session |> target(line) |> address(request)
    :gen_server.send_request(thread, request)
  end

  # The main line answers for one that has no process, or has one start.
  defp address({id, @main}, request), do: {LineName.thread(id, @main), request}

  defp address({id, line}, request) do
    case GenServer.whereis(LineName.thread(id, line)) do
      nil -> {LineName.thread(id, @main), {:on, line, request}}
      pid -> {pid, request}
    end
  end

  defp refuse_inside_a_callback do
    if Callback.inside?(),
      do: raise("a plugin can't call a Session from a callback: the Session waits for it")
  end
end
