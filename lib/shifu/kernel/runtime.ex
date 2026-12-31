defmodule Shifu.Kernel.Runtime do
  @moduledoc """
  What the branch holds of its line, and the steps every message has in common.

  Entries go to the Tape first and to the state and the calls after that. Only the
  `Shifu.Kernel.Agent` writes, and it sends them to the subscribers.

  A line hears of the entries of the other lines from the agent. They wait in
  `inbox` while something is being written or plugins are asked, and are recorded
  after that. They change nothing of the Session: they are there for what the lines are
  to each other, and for plugins that see the whole Tape.

  Reading and writing is a message and one back: a write and the last number of the line
  are asked of the agent, the entries of the `Shifu.Kernel.TapeWriter`. So what
  comes after it is a function, `then`, which is kept with the request and gets the
  runtime of that later time. One such request goes on at a time, `storing`, and
  the branch puts everything off meanwhile but a stop and a question for the status.
  A stop ends what it covers at once and is written next, before anything that was
  put off. A snapshot is saved without waiting.

  A group is computed from the last entry of the line. If the line has more by the
  time it gets to the agent, it isn't written: the state is computed again, and the
  message the group came from is handled again. Entries of other lines don't matter
  for that.

  Nothing is appended while the supervisor of the tasks isn't there. A
  Session that is closed ends it first, before any process of a plugin. So plugins
  that were asked while it was there had all their processes. Without it the group
  is dropped, and this computes the Session again once it is back, which it never is
  if the Session is closing. When the Tape can't be written, whether the group is there is
  unknown, or somebody else is writing. Either way everything here is forgotten
  and computed again from the Tape. The same goes for an agent that is gone, which
  also takes along what was handed over by it.

  ## Plugins may lag behind

  What the kernel knows of the Session is always as of the last entry. A stop, and
  whatever else nobody can prevent, is written without asking a plugin, so what
  plugins keep on the Session may be older. `behind` says from where they have to
  catch up. The next group starts with that. After a restart that is the whole
  Tape, and a stop doesn't have to wait for it.

  A plugin that breaks on that is tried again after a while, too, up to 5 times. The group
  waits for it, and nothing but a stop is written meanwhile. What is being stopped waits
  for no plugin: until that has ended, the group comes to nothing right away.

  ## Plugins may break

  Then nothing is written, and they are asked again: when something happens, and
  after a while even if nothing does, up to 5 times. Each callback counts by itself,
  and each kind of entry it is asked about, until it works. If it breaks then too, the
  application is told, and `:on_crash` of the plugin says what comes next: it is
  skipped from here on, or the Run fails. Without an open Run nothing is there to fail,
  so nobody is asked again until something happens.
  """

  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Group
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Requests
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session

  @main Lines.main()
  @max_delay 5_000
  # Until a plugin that broke is asked again, twice as long each time.
  @first_retry 200
  # After the first crash.
  @retries 5
  @idle %{held: [], wait: nil, after: nil}
  # Who has a say in what comes from outside.
  @from_outside [:prepare_entry, :revise_entry, :check_entry, :apply_entry]

  typed_structor do
    @typedoc """
      * `agent` - the one this has said hello to, `nil` if none
      * `line` - the name of the line
      * `inbox` - entries of other lines that are not recorded yet, newest first
      * `refused` - why what a fork is told can't be written
      * `initial` - the state for an empty Tape, without what plugins bring until
        they have said that
      * `starting?` - plugins aren't ready, so none is asked
      * `holding?` - processes of plugins that were changed aren't up yet, so none
        proposes and no call starts
      * `list` - the list of plugins and the one on the Tape that it replaces, see
        `Shifu.Kernel.Setup`
      * `change` - of the list of plugins, or a rewind, see `change/3`
      * `asking` - a rewind whose plugins have yet to be got ready, see
        `Shifu.Kernel.LinePlugins`
      * `rewinding` - the call whose rewind goes on, `nil` if none
      * `new_input?` - an input was written since that rewind began
      * `kernel` - the state now, `nil` as long as the Tape can't be read
      * `behind` - `nil`, or the state plugins have last seen and the entries since
      * `replays` - how often in a row plugins broke as they were to catch up with that
      * `crash` - how a plugin broke in the last group, `nil` if none did
      * `later` - a timer, until plugins are asked again after a crash, and when it is
        due in monotonic milliseconds
      * `tries` - what broke and hasn't worked since: how often, and when the next try
        is due. `:over` after the last one.
      * `group` - what plugins are being asked right now, `nil` if nothing is
      * `wake` - a timer, until plugins are asked again because one wanted that
      * `idle` - why nothing was written the last time plugins were asked
      * `steps` - proposals since the last message
      * `failures` - of the storage, since the last group that was written
      * `advancing?` - an `:advance` is on its way
      * `told` - notices that are sent only once
      * `last` - the Session before the Tape failed, `nil` if there was none
      * `stops` - what to write first, with who waits for each to be written
      * `requests` - to the `Shifu.Kernel.TapeWriter`
      * `storing` - the one that everything waits for, `nil` if none does
      * `stale?` - a group wasn't written because the Tape had more
      * `snapshot_at` - the number of the line at which the last snapshot was made
      * `replied` - the request that was answered last
    """

    field :agent, pid()
    field :line, Entry.line(), enforce: true
    field :inbox, [Entry.t()], default: []
    field :refused, term()

    field :initial, State.t(), enforce: true
    field :kernel, State.t()
    field :starting?, boolean(), default: true
    field :holding?, boolean(), default: false
    field :list, {PluginList.t(), PluginList.t() | nil}
    field :change, change()
    field :asking, {from(), PluginList.t() | nil}
    field :rewinding, Entry.call_id()
    field :new_input?, boolean(), default: false
    field :calls, Calls.t(), enforce: true
    field :snapshot_every, pos_integer(), enforce: true
    field :max_proposals, pos_integer() | :infinity, enforce: true
    field :behind, {State.t(), [Entry.t()]}
    field :replays, non_neg_integer(), default: 0
    field :crash, PluginCrash.t()
    field :later, {reference(), integer()}
    field :group, Groups.t()
    field :wake, reference()
    field :tries, %{optional(EntryPipeline.key()) => tries()}, default: %{}
    field :snapshot_at, non_neg_integer(), default: 0
    field :idle, Group.idle(), default: @idle
    field :steps, non_neg_integer(), default: 0
    field :failures, non_neg_integer(), default: 0
    field :advancing?, boolean(), default: false
    field :told, MapSet.t(), default: MapSet.new()
    field :last, Session.t()
    field :stops, [{Entry.t(), [from()]}], default: []
    field :requests, Requests.t()
    field :storing, storing()
    field :stale?, boolean(), default: false
    field :replied, from()
  end

  @typedoc """
  Who waits for an answer of the agent: its reference for that, or the call that
  asked for a rewind. With a rewind it also says what that is about, and gets it back
  once the plugins are ready.
  """
  @type from :: reference() | {reference() | {:call, Entry.call_id()}, rewind()}

  @typedoc """
  A rewind: the entry that writes it, the one on the Tape that shows it is written,
  and what is open at the position it goes back to.
  """
  @type rewind :: %{
          entry: Entry.t(),
          proof: Entry.t(),
          from: Entry.from(),
          run?: boolean(),
          calls: [Entry.call_id()],
          list: PluginList.t() | nil
        }

  @typedoc """
  `entries` are those that are being written, `then` gets the answer and the
  runtime.
  """
  @type storing :: %{ref: reference(), entries: [Entry.t()], then: (term(), t() -> t())}

  @type tries :: {count :: pos_integer(), due :: integer()} | :over

  @typedoc "`refused` says why it can't be written."
  @type change :: %{from: from(), setup: Setup.t(), refused: term()}

  @typedoc "What comes of writing."
  @type written :: ({:ok | {:error, term()}, t()} -> t())

  @doc "Nothing to report from the plugins."
  @spec idle() :: Group.idle()
  def idle, do: @idle

  @doc "The ID of the Session."
  @spec session_id(t()) :: String.t()
  def session_id(%__MODULE__{} = runtime), do: runtime.initial.session.id

  @doc "What the processes of the line are registered under."
  @spec line(t()) :: Names.line()
  def line(%__MODULE__{line: line} = runtime), do: Names.line(session_id(runtime), line)

  @doc "The time to write entries with."
  @spec now() :: DateTime.t()
  def now, do: DateTime.utc_now()

  @doc "Sends an `:advance` to this process, unless one is on its way."
  @spec advance(t()) :: t()
  def advance(%__MODULE__{advancing?: true} = runtime), do: runtime

  def advance(%__MODULE__{} = runtime) do
    send(self(), :advance)
    %{runtime | advancing?: true}
  end

  @doc "Answers what the agent has handed over."
  @spec reply(t(), from(), term()) :: :ok

  # What the kernel does of its own accord has nobody to answer.
  def reply(%__MODULE__{}, nil, _reply), do: :ok

  # The one who waits is a call, which goes on by itself once the rewind is written.
  def reply(%__MODULE__{}, {:call, _id}, :ok), do: :ok

  # Whatever kept it from being written has the state computed again, and the call
  # still has its result to try once more with.
  def reply(%__MODULE__{}, {:call, _id}, {:error, reason})
      when reason in [:not_written, :interrupted, :rebuilding],
      do: :ok

  def reply(%__MODULE__{}, {:call, id}, {:error, reason}) do
    send(self(), {:rewind_failed, id, reason})
    :ok
  end

  def reply(%__MODULE__{} = runtime, {from, _rewind}, reply), do: reply(runtime, from, reply)

  def reply(%__MODULE__{agent: agent}, from, reply),
    do: GenServer.cast(agent, {:reply, from, reply})

  @doc "Has the agent show no more output of a call."
  @spec close_output(t(), Entry.call_id()) :: t()
  def close_output(%__MODULE__{agent: agent} = runtime, call_id) do
    :ok = GenServer.cast(agent, {:close_output, call_id})
    runtime
  end

  @doc "Whether plugins can be asked right now."
  @spec free?(t()) :: boolean()
  def free?(%__MODULE__{kernel: kernel, storing: nil, group: nil, starting?: false}),
    do: kernel != nil

  def free?(%__MODULE__{}), do: false

  @doc """
  Takes over what plugins brought.

  A state that is there already keeps what it got from the Tape. A plugin that is
  skipped stays so, unless it is configured in another way now, or it was `init` or the
  process of the plugin that broke. What broke before counts from the start again.
  """
  @spec set_up(t(), Setup.t()) :: t()
  def set_up(%__MODULE__{} = runtime, %Setup{state: state, data: data, base: base}) do
    %{config: %{plugins: before}, skipped: skipped} = runtime.initial

    kept =
      for plugin <- state.config.plugins,
          plugin in before,
          %{callback: callback} = crash when callback not in [nil, :init] <-
            [skipped[PluginConfig.id(plugin)]],
          into: state.skipped,
          do: {crash.plugin, crash}

    state = %{put_in(state.session.line, runtime.line) | skipped: kept}

    kernel =
      with %State{session: session} = kernel <- runtime.kernel do
        session = %{session | tools: state.session.tools}
        %{kernel | config: state.config, skipped: kept, session: session}
      end

    calls = %{runtime.calls | config: state.config}
    list = data && {data, base}
    %{runtime | initial: state, kernel: kernel, calls: calls, list: list, tries: %{}, replays: 0}
  end

  @doc """
  Takes a rewind: answers it at once if it is written already or can't be, and
  otherwise finds out what the line has at the position it goes back to. That and
  the list of plugins there are left in `asking`.
  """
  @spec look_back(t(), Entry.t(), from(), ({Shifu.reply(), t()} -> t())) :: t()
  def look_back(%__MODULE__{kernel: kernel} = runtime, entry, from, then) do
    %{from: position} = entry.data

    cond do
      Session.find_duplicate(kernel.session, entry) ->
        then.({:ok, runtime})

      open?(kernel.session) ->
        then.({{:error, :busy}, runtime})

      not goes_back_to?(kernel, position) ->
        then.({{:error, {:no_such_position, position}}, runtime})

      true ->
        target(runtime, position, fn
          {:ok, target}, runtime ->
            rewind = Map.merge(target, %{entry: entry, proof: entry})
            %{runtime | asking: {{from, rewind}, target.list}}

          {:error, reason}, runtime ->
            then.({{:error, reason}, runtime})
        end)
    end
  end

  # Where the line has been, and where a finished fork ended: to go there takes over
  # what that one has.
  defp goes_back_to?(%{lines: lines, session: session}, {of, _number} = position) do
    Lines.been_at?(lines, session.line, position) or
      (lines.forks[of] == :finished and Lines.tip(lines, of) == position)
  end

  @doc "Finds out what a rewind needs to know of the line where it goes back to."
  @spec target(t(), Entry.from(), (term(), t() -> t())) :: t()
  def target(%__MODULE__{} = runtime, to, then),
    do: store(runtime, {:target, runtime.initial, to}, [], then)

  @doc "Finds out about the inputs of the line, see `Shifu.Kernel.Storage.inputs/2`."
  @spec inputs(t(), Entry.call_id(), (term(), t() -> t())) :: t()
  def inputs(%__MODULE__{} = runtime, call_id, then),
    do: store(runtime, {:inputs, call_id}, [], then)

  defp open?(%Session{run: run, calls: calls}),
    do: run != nil or Enum.any?(calls, fn {_id, call} -> call.outcome == nil end)

  @doc """
  Writes the list of plugins of a setup, between two groups, unless it can't be for
  now. For a rewind, which `from` says, it writes that instead, with the list.

  `change` stays until the branch has seen what the Tape has: a write that failed may
  be there all the same.
  """
  @spec change(t(), from(), Setup.t() | :kept) :: t()
  def change(%__MODULE__{} = runtime, {{:call, _id}, _rewind} = from, setup),
    do: ModelRewind.write(runtime, from, setup)

  def change(%__MODULE__{} = runtime, from, %Setup{} = setup) do
    runtime = %{runtime | change: %{from: from, setup: setup, refused: nil}}
    job = fn draft -> {may_change(draft.state, from, setup), draft} end

    Groups.run(runtime, [], job, fn
      {:stuck, reason, runtime} ->
        refuse(runtime, reason)

      {{:error, reason}, _draft, runtime} ->
        refuse(runtime, reason)

      {:ok, _draft, runtime} ->
        # Not if the plugins had to start over meanwhile: whoever asked has been told.
        if runtime.change != nil and runtime.kernel.session.configured == setup.base,
          do: put_change(runtime, from, setup),
          else: runtime
    end)
  end

  # Something may have started while the plugins were asked.
  defp may_change(%State{session: session}, {_from, _rewind}, _setup),
    do: if(open?(session), do: {:error, :busy}, else: :ok)

  # What a fork shares of the processes, `Shifu.Kernel.LinePlugins` has looked at.
  defp may_change(state, _from, setup), do: secrets_in_use(state, setup)

  defp put_change(runtime, {_from, rewind}, setup) do
    # Another with the same ID may have been first.
    if Session.find_duplicate(runtime.kernel.session, rewind.entry),
      do: runtime,
      else: go_back(runtime, group(rewind, setup.data, :rewound))
  end

  defp put_change(runtime, _from, setup),
    do: force(runtime, [Entry.plugins_changed(setup.data)], &elem(&1, 1))

  # What is open where the line goes on from is laid down, so nothing is done twice.
  # The list is written if the path doesn't have it: it has none, or the application
  # has given another one since.
  defp group(rewind, list, why) do
    stop =
      if rewind.run? or rewind.calls != [],
        do: [Entry.stop_all()],
        else: []

    cancelled = for id <- rewind.calls, do: Entry.call_finished(id, :cancelled, why)
    finished = if rewind.run?, do: [Entry.run_finished(:stopped)], else: []
    changed = if rewind.list == list, do: [], else: [Entry.plugins_changed(list)]

    Enum.concat([[rewind.entry], stop, cancelled, finished, changed])
  end

  @doc """
  Writes a group that has a line go on from elsewhere.

  Nothing of the state at hand is of the new path, so none of the group is recorded
  on it: the state is computed again, written or not.
  """
  @spec go_back(t(), [Entry.t(), ...]) :: t()
  def go_back(%__MODULE__{} = runtime, group) do
    request = {:write, number(runtime), place(runtime, group)}

    again = fn runtime ->
      send(self(), :rebuild)
      lose_state(runtime)
    end

    append(runtime, request, [], again, fn {_reply, runtime} -> runtime end)
  end

  @doc """
  Writes the group that opens a fork: it goes on from the position `from`, `nil` for
  where the line is that opened it, and what is open there is laid down as by a rewind.
  """
  @spec open_line(t(), Entry.from() | nil) :: t()
  def open_line(%__MODULE__{} = runtime, from) do
    from = from || Lines.tip(runtime.kernel.lines, Lines.parent(runtime.line))

    target(runtime, from, fn
      {:ok, target}, runtime ->
        list = with {data, _base} <- runtime.list, do: data
        opening = Map.put(target, :entry, Entry.fork_started(from))
        go_back(runtime, group(opening, list || target.list, :forked))

      {:error, reason}, runtime ->
        storage_failed(runtime, "read the Tape", reason)
    end)
  end

  @doc "Notes why a change of the plugins or a rewind can't be written."
  @spec refuse(t(), term()) :: t()
  def refuse(%__MODULE__{} = runtime, reason),
    do: %{runtime | change: runtime.change && %{runtime.change | refused: reason}}

  # Without `Shifu.Secrets` nothing takes out what the Run has read, so that waits
  # until the Run is over.
  defp secrets_in_use(%State{config: config, session: session}, %Setup{} = setup) do
    in_use? =
      Enum.any?(config.plugins, fn plugin ->
        id = PluginConfig.id(plugin)

        plugin.module == Shifu.Secrets and
          match?(%{reads: reads} when map_size(reads) > 0, session.private[id]) and
          not redacts?(setup.state.config.plugins, id)
      end)

    if in_use?, do: {:error, :busy}, else: :ok
  end

  defp redacts?(plugins, id),
    do: Enum.any?(plugins, &(PluginConfig.id(&1) == id and Keyword.get(&1.opts, :redact, true)))

  @doc "Has this process look again shortly for what to do."
  @spec try_again(t()) :: t()
  def try_again(%__MODULE__{} = runtime) do
    Process.send_after(self(), :try_again, 10)
    runtime
  end

  @doc """
  Reads the Tape, and writes the stops that came while that wasn't possible.
  Plugins catch up in the next group.

  The agent says up to where the line goes. What was read has to end there, or the agent
  is told, and it is read again after a while.
  """
  @spec rebuild(t(), ({:ok | :error, t()} -> t())) :: t()
  def rebuild(%__MODULE__{} = runtime, then) do
    store(runtime, :number, [], fn
      {:number, number}, runtime ->
        load(runtime, number, then)

      {:error, reason}, runtime ->
        then.({:error, storage_failed(runtime, "read the Tape", reason)})
    end)
  end

  defp load(runtime, number, then) do
    store(runtime, {:load, runtime.initial}, [], fn
      {:ok, state, steps, ^number}, runtime ->
        loaded(runtime, state, steps, then)

      # Nobody but this line writes to it.
      {:ok, _state, _steps, other}, runtime ->
        :ok = GenServer.cast(runtime.agent, {:not_the_end, runtime.line, other})
        then.({:error, storage_failed(runtime, "read the Tape", {:ends_at, other})})

      {:error, reason}, runtime ->
        then.({:error, storage_failed(runtime, "read the Tape", reason)})
    end)
  end

  # There may be another list since the Tape was asked for. What
  # was read has nothing of what its new plugins start with.
  defp loaded(%{initial: %{config: %{plugins: now}}} = runtime, state, _steps, then)
       when state.config.plugins != now,
       do: rebuild(runtime, then)

  defp loaded(runtime, state, steps, then) do
    state = current(state, runtime.initial)
    runtime = %{runtime | kernel: state, last: nil, behind: nil, idle: @idle, steps: 0}
    runtime = runtime |> lag(steps) |> Map.put(:snapshot_at, state.session.number)

    write_list(runtime, fn runtime ->
      write_stops(runtime, fn
        %{kernel: nil} = runtime -> then.({:error, runtime})
        runtime -> then.({:ok, advance(runtime)})
      end)
    end)
  end

  # Before anything else, also before a stop: on a new Tape it comes first.
  defp write_list(%{list: {data, base}} = runtime, then) when data != base do
    if runtime.kernel.session.configured == base,
      do: put_on_tape(runtime, [Entry.plugins_changed(data)], fn {_reply, rt} -> then.(rt) end),
      else: then.(runtime)
  end

  defp write_list(runtime, then), do: then.(runtime)

  # What plugins brought may be newer than what a request was sent with.
  defp current(state, %State{config: config, session: %{tools: tools}}),
    do: %{state | config: config, session: %{state.session | tools: tools}}

  @doc """
  Takes an entry from outside, see `Shifu.Kernel.Group.take/3`.

  Plugins are asked about it, so what became of it is known later. That goes to
  `then`.
  """
  @spec take(t(), Entry.t(), [Entry.t()], ({Shifu.reply() | {:refused, term()}, t()} -> t())) ::
          t()
  def take(%__MODULE__{} = runtime, entry, added \\ [], then) do
    job = &Group.take(&1, entry, added)
    Groups.run(runtime, @from_outside, job, &taken(&1, then))
  end

  defp taken({:ok, draft, runtime}, then), do: write(runtime, draft, then)

  defp taken({{:error, {:duplicate, _position}}, _draft, runtime}, then),
    do: then.({:ok, runtime})

  defp taken({{:error, violation}, _draft, runtime}, then),
    do: then.({{:refused, violation}, runtime})

  defp taken({{:rejected, reason}, _draft, runtime}, then),
    do: then.({{:rejected, reason}, runtime})

  defp taken({{:held, reason}, _draft, runtime}, then),
    do: then.({{:error, {:held, reason}}, runtime})

  defp taken({{:crash, crash}, _draft, runtime}, then), do: then.({{:error, crash}, runtime})
  defp taken({:stuck, reason, runtime}, then), do: then.({{:error, reason}, runtime})

  @doc """
  Requests a stop. Nobody can prevent it, and asking twice does no harm.

  What it covers is told to end at once. Whoever asked, `from`, gets the answer once it is
  written, or as soon as it is clear that it can't be for now. Then it is written once the
  Tape works again. `then` runs after that, unless the runtime is storing something: that
  goes on as it would, and writes the stop next.
  """
  @spec stop(t(), Entry.t(), from(), (t() -> t())) :: t()
  def stop(%__MODULE__{kernel: nil, storing: nil} = runtime, entry, from, then) do
    runtime = end_covered(runtime, runtime.last, entry)
    reply(runtime, from, {:error, :rebuilding})
    then.(queue_stop(runtime, entry, []))
  end

  # The Tape is being read, so the answer can wait for that.
  def stop(%__MODULE__{kernel: nil} = runtime, entry, from, _then),
    do: runtime |> end_covered(runtime.last, entry) |> queue_stop(entry, [from])

  def stop(%__MODULE__{} = runtime, entry, from, then) do
    runtime = runtime |> cancel_covered(entry) |> queue_stop(entry, [from])
    if runtime.storing, do: runtime, else: write_stops(runtime, then)
  end

  # Without the state, `session` is the one before the Tape failed.
  defp end_covered(runtime, session, entry) do
    Enum.reduce(covered(session, entry.data), runtime, fn id, runtime ->
      close_output(%{runtime | calls: Calls.stop(runtime.calls, id)}, id)
    end)
  end

  # As it will be once what is being written is.
  defp cancel_covered(%{kernel: %{session: session}} = runtime, entry) do
    writing = if runtime.storing, do: runtime.storing.entries, else: []
    session = record(session, writing)

    case Rules.check(session, entry) do
      :ok ->
        end_covered(runtime, session, entry)

      _nothing_new ->
        runtime
    end
  end

  # One that is there already is written once, and everybody who asked is answered.
  defp queue_stop(%{stops: stops} = runtime, entry, froms) do
    case Enum.split_while(stops, fn {queued, _froms} -> queued != entry end) do
      {_all, []} ->
        %{runtime | stops: Enum.concat(stops, [{entry, froms}])}

      {before, [{^entry, earlier} | later]} ->
        merged = {entry, Enum.concat(earlier, froms)}
        %{runtime | stops: Enum.concat(before, [merged | later])}
    end
  end

  # Before the Tape was read for the first time, nobody knows which calls belong to
  # the Run. Those end when the stop is written.
  defp covered(nil, %{target: :run}), do: []

  # The stop that ends a fork covers what is in the background, too.
  defp covered(last, %{target: :run, all: true}),
    do: for({id, %{outcome: nil}} <- last.calls, do: id)

  defp covered(last, %{target: :run}),
    do: for({id, %{mode: :foreground, outcome: nil}} <- last.calls, do: id)

  defp covered(_last, %{target: call_id}), do: [call_id]

  # One stays first until it is written, so they keep their order.
  defp write_stops(%{kernel: kernel, stops: stops} = runtime, then)
       when kernel == nil or stops == [],
       do: then.(runtime)

  # Nothing comes after what a fork has concluded with.
  defp write_stops(%{kernel: %{reported: reported}} = runtime, then) when reported != nil,
    do: runtime |> stopped({:rejected, :fork_finished}) |> write_stops(then)

  defp write_stops(%{stops: [{entry, _froms} | _later]} = runtime, then) do
    case Rules.check(runtime.kernel.session, entry) do
      :ok ->
        put_on_tape(runtime, [entry], fn
          {:ok, runtime} -> runtime |> stopped(:ok) |> write_stops(then)
          {_error, runtime} -> then.(runtime)
        end)

      {:error, :not_open} ->
        runtime |> stopped({:rejected, :not_open}) |> write_stops(then)

      {:error, _there_already} ->
        runtime |> stopped(:ok) |> write_stops(then)
    end
  end

  defp stopped(%{stops: [{_entry, froms} | later]} = runtime, reply) do
    Enum.each(froms, &reply(runtime, &1, reply))
    %{runtime | stops: later}
  end

  @doc """
  Writes entries nobody can prevent: a stop, and what the kernel itself writes.

  The caller has checked them against the rules.
  """
  @spec force(t(), [Entry.t(), ...], written()) :: t()
  def force(%__MODULE__{} = runtime, entries, then),
    do: put_on_tape(runtime, entries, &stops_next(&1, then))

  defp put_on_tape(runtime, entries, then) do
    entries = place(runtime, entries)
    keep = fn runtime -> runtime |> lag(entries) |> written(entries, %{}) |> advance() end
    append(runtime, {:write, number(runtime), entries}, entries, keep, then)
  end

  # The positions the group gets at the end of the line.
  defp place(runtime, entries) do
    now = now()

    for {entry, number} <- Enum.with_index(entries, number(runtime) + 1),
        do: Entry.put_position(entry, {runtime.line, number}, now)
  end

  # Stops that came while something was written go before whatever comes after it.
  defp stops_next({reply, runtime}, then), do: write_stops(runtime, &then.({reply, &1}))

  # The kernel goes ahead, plugins see these entries in the next group.
  defp lag(runtime, []), do: runtime

  defp lag(%{kernel: kernel} = runtime, entries) do
    {seen, earlier} = runtime.behind || {kernel, []}
    kernel = Enum.reduce(entries, kernel, &State.record(&2, &1))
    %{runtime | kernel: kernel, behind: {seen, earlier ++ entries}}
  end

  defp record(session, entries) do
    Enum.reduce(entries, session, fn entry, session ->
      session |> Session.record(entry) |> Session.prune(entry)
    end)
  end

  @doc "Writes the group of a draft and takes over its state."
  @spec write(t(), Draft.t(), written()) :: t()
  def write(%__MODULE__{} = runtime, %Draft{} = draft, then) do
    entries = Draft.entries(draft)

    keep = fn runtime ->
      draft = %{draft | state: current(draft.state, runtime.initial)}
      runtime |> keep(draft) |> written(entries, draft.requests) |> snapshot() |> advance()
    end

    append(runtime, {:write, number(runtime), entries}, entries, keep, &stops_next(&1, then))
  end

  # `entries` are what stops are checked against while they are being written.
  defp append(runtime, request, entries, keep, then) do
    if Names.whereis({:workers, line(runtime)}) do
      store(runtime, request, entries, fn
        :ok, runtime ->
          then.({:ok, keep.(%{runtime | failures: 0})})

        :stale, runtime ->
          %{lose_state(runtime) | stale?: true}

        {:error, reason}, runtime ->
          then.({{:error, reason}, not_written(runtime, entries, reason)})
      end)
    else
      Process.send_after(self(), :rebuild, 10)
      then.({{:error, :rebuilding}, forget(runtime, :rebuilding)})
    end
  end

  @doc "Takes note of entries that other lines have written."
  @spec heard(t(), [Entry.t()]) :: t()
  def heard(%__MODULE__{} = runtime, entries),
    do: %{runtime | inbox: Enum.reverse(entries, runtime.inbox)}

  @doc "Records what other lines have written, if nothing goes on that was computed without it."
  @spec absorb(t()) :: t()
  def absorb(
        %__MODULE__{inbox: [_newest | _older], kernel: %{}, storing: nil, group: nil} = runtime
      ) do
    # Some may have been there already when this line read the Tape.
    known = runtime.kernel.lines
    entries = runtime.inbox |> Enum.reverse() |> Enum.reject(&(&1.number <= last(known, &1)))

    if follow?(known, entries) do
      %{lag(runtime, Enum.map(entries, &{:off, &1})) | inbox: []}
    else
      # Something went wrong since then. The Tape has all of them.
      send(self(), :rebuild)
      forget(%{runtime | inbox: []}, :rebuilding)
    end
  end

  def absorb(%__MODULE__{} = runtime), do: runtime

  # Whether no entry is missing. Those of each line come in order.
  defp follow?(%{last: last}, entries) do
    counts = Enum.frequencies_by(entries, & &1.line)
    ends = Map.new(entries, &{&1.line, &1.number})
    Enum.all?(ends, fn {line, number} -> number == Map.get(last, line, 0) + counts[line] end)
  end

  defp last(lines, entry), do: Lines.last(lines, entry.line)

  defp store(%{storing: nil} = runtime, request, entries, then) do
    ref = make_ref()

    runtime =
      case request do
        :number -> cast_agent(runtime, {:number, runtime.line, ref})
        {:write, last, group} -> cast_agent(runtime, {:write, runtime.line, ref, last, group})
        _of_the_writer -> ask_writer(runtime, request, {:storing, ref})
      end

    %{runtime | storing: %{ref: ref, entries: entries, then: then}}
  end

  defp cast_agent(runtime, message) do
    :ok = GenServer.cast(runtime.agent, message)
    runtime
  end

  defp ask_writer(runtime, request, label),
    do: %{runtime | requests: Requests.ask(runtime.requests, request, label)}

  @doc """
  Goes on with what the agent or the writer has answered. An answer for
  something that was given up meanwhile changes nothing.
  """
  @spec answered(t(), {:storing, reference()} | :snapshot, answer :: term()) :: t()
  def answered(
        %__MODULE__{storing: %{ref: ref, then: then}} = runtime,
        {:storing, ref},
        answer
      ),
      do: then.(answer, %{runtime | storing: nil})

  def answered(%__MODULE__{} = runtime, {:storing, _given_up}, _answer), do: runtime
  def answered(%__MODULE__{} = runtime, :snapshot, :ok), do: runtime

  # Nothing is lost with it. If the storage is broken, the next group finds that out.
  def answered(%__MODULE__{} = runtime, :snapshot, {:error, reason}) do
    warn(runtime, "can't save a snapshot", reason)
    runtime
  end

  @doc """
  Forgets the state as after a failure of the storage, when nothing was waiting
  for one. A group that goes on comes to nothing.
  """
  @spec give_up_state(t(), String.t(), term()) :: t()
  def give_up_state(%__MODULE__{} = runtime, what, reason) do
    runtime = runtime |> storage_failed(what, reason) |> Groups.park()
    # One that waits for plugins to be ready goes on then.
    if runtime.starting?, do: runtime, else: Groups.resume(runtime)
  end

  @doc """
  Takes note that the agent is gone. What it handed over has failed for whoever
  sent it, so the stops and the group go with it, and the state is computed again.
  """
  @spec agent_gone(t()) :: t()
  def agent_gone(%__MODULE__{} = runtime) do
    runtime = Groups.park(%{cancel_later(runtime) | agent: nil, stops: []})
    # A change that was not yet at the Tape goes with the group.
    runtime = if runtime.change, do: refuse(runtime, :interrupted), else: runtime
    # As after a restart, nothing is known of the Session before.
    runtime = %{runtime | inbox: []}
    %{lose_state(runtime) | group: nil, storing: nil, last: nil, crash: nil}
  end

  # They may be on the Tape in spite of the error. So a call that was to move to the
  # background doesn't count as one of the Run any more.
  defp not_written(runtime, entries, reason) do
    last = record(runtime.kernel.session, entries)
    %{storage_failed(runtime, "write to the Tape", reason) | last: last}
  end

  defp written(runtime, entries, requests) do
    new? = runtime.new_input? or Enum.any?(entries, &ModelRewind.from_outside?/1)
    %{runtime | new_input?: new?, calls: Calls.written(runtime.calls, entries, requests)}
  end

  @doc """
  Takes over the state of a draft. Its entries are written, or there are none.

  Plugins have seen everything then.
  """
  @spec keep(t(), Draft.t()) :: t()
  def keep(%__MODULE__{} = runtime, %Draft{} = draft) do
    runtime = noted(%{runtime | kernel: draft.state, behind: nil, replays: 0}, draft)

    # A call that runs again has waited for that.
    case Calls.sessions(runtime.calls, draft.requests) do
      {:ok, calls} -> advance(%{runtime | calls: calls})
      :none -> runtime
    end
  end

  @doc """
  Takes note that a plugin broke on what is on the Tape. Says after how many milliseconds
  they are to try again to catch up, and that they stay behind once a plugin is given up that
  can't be left out.

  After that there is one try for whatever happens, and nobody waits for more. That goes
  as well while something is being stopped, and such a try isn't counted.
  """
  @spec replay_broke(t(), PluginCrash.t()) ::
          {:again, delay :: non_neg_integer(), t()} | {:over, t()}
  def replay_broke(%__MODULE__{replays: broke} = runtime, %PluginCrash{} = crash) do
    runtime = notify(%{runtime | crash: crash}, {:plugin_crashed, crash})

    cond do
      broke > @retries or stops?(runtime.kernel.session) -> {:over, runtime}
      broke < @retries -> {:again, pause(broke + 1), %{runtime | replays: broke + 1}}
      true -> given_up(over(%{runtime | replays: broke + 1}, crash), crash)
    end
  end

  # Whether the Run or a call is about to end because of a stop.
  defp stops?(%Session{calls: calls} = session) do
    Plugin.stopping?(session) or
      Enum.any?(calls, fn {_id, call} -> call.stopping and call.outcome == nil end)
  end

  # The others have all of their tries.
  defp given_up(%{initial: %{skipped: skipped}} = runtime, %{plugin: id})
       when is_map_key(skipped, id),
       do: {:again, 0, runtime}

  defp given_up(runtime, _crash), do: {:over, runtime}

  defp noted(runtime, %Draft{notices: notices}) do
    runtime = notices |> Enum.reverse() |> Enum.reduce(runtime, &notify(&2, &1))
    crashes = for {:plugin_crashed, crash} <- notices, do: crash

    crashes
    |> Enum.uniq_by(&key_of/1)
    |> Enum.reduce(%{runtime | crash: List.first(crashes)}, &count/2)
  end

  defp key_of(%PluginCrash{} = crash), do: {crash.plugin, crash.callback, crash.about}

  # Something may happen before the next try is due, and break it again. That doesn't
  # count, or a few messages in a row would use up all tries.
  defp count(crash, runtime) do
    case runtime.tries[key_of(crash)] do
      nil ->
        try_later(runtime, crash, 1)

      :over ->
        if fails?(runtime), do: try_later(runtime, crash, 1), else: runtime

      {count, due} ->
        if monotonic() < due, do: later(runtime, due), else: count(crash, runtime, count)
    end
  end

  defp count(crash, runtime, count) when count < @retries,
    do: try_later(runtime, crash, count + 1)

  defp count(crash, runtime, _all),
    do: over(put_in(runtime.tries[key_of(crash)], :over), crash)

  defp try_later(runtime, crash, count) do
    due = monotonic() + pause(count)
    later(put_in(runtime.tries[key_of(crash)], {count, due}), due)
  end

  defp pause(count), do: @first_retry * Integer.pow(2, count - 1)

  defp later(%{later: {_timer, earlier}} = runtime, due) when earlier <= due, do: runtime

  defp later(runtime, due) do
    timer = Process.send_after(self(), :ask_later, max(due - monotonic(), 0))
    %{cancel_later(runtime) | later: {timer, due}}
  end

  defp cancel_later(%{later: nil} = runtime), do: runtime

  defp cancel_later(%{later: {timer, _due}} = runtime) do
    _left = Process.cancel_timer(timer)
    %{runtime | later: nil}
  end

  defp monotonic, do: System.monotonic_time(:millisecond)

  # Whether there is a Run that can fail.
  defp fails?(%{kernel: %{session: %{run: %{stopped_at: nil}}}}), do: true
  defp fails?(_runtime), do: false

  defp over(%{initial: %{config: config}} = runtime, %{plugin: id} = crash) do
    runtime = notify(runtime, {:plugin_failed, id})

    case Enum.find(config.plugins, &(PluginConfig.id(&1) == id)) do
      %{on_crash: :skip} -> without(runtime, crash)
      # Only the branch can stop its Run, and not while a group goes on.
      %{on_crash: :fail_run} -> fail(runtime, id, run_of(runtime))
    end
  end

  defp fail(runtime, id, run) do
    send(self(), {:plugin_failed, id, run})

    # A fork that hasn't been told yet tries that whenever nothing else goes on, so it
    # has to know before that message arrives.
    if runtime.line != @main and run == nil,
      do: %{runtime | refused: {:error, {:plugin_crashed, id}}},
      else: runtime
  end

  @doc """
  What tells the open Run from another one, `nil` if there is none that isn't being
  stopped.
  """
  @spec run_of(t()) :: Entry.position() | nil
  def run_of(%__MODULE__{} = runtime),
    do: if(fails?(runtime), do: runtime.kernel.session.run.started_at)

  # Also when the state is computed again, as long as the plugin is configured this way.
  defp without(%{initial: initial, kernel: kernel} = runtime, %{plugin: id} = crash) do
    behind = with {seen, entries} <- runtime.behind, do: {State.skip(seen, crash), entries}
    left = Map.reject(runtime.tries, &match?({{^id, _callback, _about}, _tries}, &1))

    ask_again(%{
      runtime
      | initial: State.skip(initial, crash),
        kernel: State.skip(kernel, crash),
        behind: behind,
        tries: left,
        replays: 0,
        crash: nil
    })
  end

  @doc "Takes note that callbacks which broke before have worked."
  @spec worked(t(), [EntryPipeline.key()]) :: t()
  def worked(%__MODULE__{} = runtime, keys),
    do: %{runtime | tries: Map.drop(runtime.tries, keys)}

  @doc "Has the plugins asked again now."
  @spec ask_again(t()) :: t()
  def ask_again(%__MODULE__{} = runtime), do: runtime |> cancel_later() |> advance()

  @doc "Tells the subscribers something that is not on the Tape."
  @spec notify(t(), term()) :: t()
  def notify(%__MODULE__{agent: agent} = runtime, notice) do
    log(runtime, notice)
    if agent, do: GenServer.cast(agent, {:notice, runtime.line, notice})
    runtime
  end

  @doc "The same, unless they have been told already. Once for a plugin is enough."
  @spec notify_once(t(), term()) :: t()
  def notify_once(%__MODULE__{told: told} = runtime, notice) do
    key = key(notice)

    if key in told,
      do: runtime,
      else: notify(%{runtime | told: MapSet.put(told, key)}, notice)
  end

  # Whichever fields it changed first.
  defp key({:ignored_change, plugin, _fields}), do: {:ignored_change, plugin}
  defp key(notice), do: notice

  @doc """
  Forgets the state and has it computed again.

  Right away after the first failure, then less and less often. Only a group
  that was written shows that things work again.
  """
  @spec storage_failed(t(), String.t(), term()) :: t()
  def storage_failed(%__MODULE__{} = runtime, what, reason) do
    warn(runtime, "can't #{what}", reason)
    # It gives the Session up if that goes on for too long.
    if runtime.agent, do: GenServer.cast(runtime.agent, {:storage_failed, reason})
    Process.send_after(self(), :rebuild, delay(runtime.failures))
    %{forget(runtime, reason) | failures: runtime.failures + 1}
  end

  # The state is computed again from the Tape. Nobody knows when the stops are written,
  # so whoever waits for one hears that now.
  defp forget(runtime, reason) do
    # The same answer as for a stop that comes while the Tape can't be read.
    reason = if runtime.kernel, do: reason, else: :rebuilding

    for {_entry, froms} <- runtime.stops,
        from <- froms,
        do: reply(runtime, from, {:error, reason})

    stops = Enum.map(runtime.stops, fn {entry, _froms} -> {entry, []} end)
    lose_state(%{runtime | stops: stops})
  end

  defp lose_state(runtime) do
    %{
      runtime
      | kernel: nil,
        last: if(runtime.kernel, do: runtime.kernel.session, else: runtime.last),
        behind: nil,
        replays: 0,
        rewinding: nil
    }
  end

  defp delay(0), do: 0
  defp delay(failures), do: min(50 * Integer.pow(2, min(failures, 10)), @max_delay)

  # Only of the main line. A call that is to run again after a restart sees the Session of
  # its request, and that comes from the Tape, so there is no snapshot after it for now.
  defp snapshot(%{line: @main} = runtime) do
    if number(runtime) - runtime.snapshot_at >= runtime.snapshot_every and
         not resends?(runtime) do
      requests = Requests.ask(runtime.requests, {:save_snapshot, runtime.kernel}, :snapshot)
      %{runtime | requests: requests, snapshot_at: number(runtime)}
    else
      runtime
    end
  end

  defp snapshot(runtime), do: runtime

  defp resends?(%{kernel: %{config: config, session: %{calls: calls}}}) do
    Enum.any?(calls, fn {_id, call} ->
      call.outcome == nil and Config.resend?(config, call.tool)
    end)
  end

  defp log(runtime, {:plugin_crashed, %PluginCrash{} = crash}) do
    what = if crash.callback, do: ".#{crash.callback}", else: "'s process"

    Logger.error(fn ->
      "#{inspect(crash.plugin)}#{what} broke in the Session #{session_id(runtime)}: " <>
        inspect(crash.reason) <> "\n" <> Exception.format_stacktrace(crash.stacktrace)
    end)
  end

  # The entry may hold anything.
  defp log(runtime, {:invalid_proposal, plugin, reason, _entry}),
    do: log(runtime, {:invalid_proposal, plugin, reason})

  # Nobody could check whether it may be seen.
  defp log(runtime, {:unchecked_result, call_id, _result}),
    do: log(runtime, {:unchecked_result, call_id})

  defp log(runtime, notice),
    do: Logger.warning("shifu Session #{session_id(runtime)}: #{inspect(notice)}")

  defp warn(runtime, what, reason),
    do: Logger.warning("shifu #{what} of #{session_id(runtime)}: #{inspect(reason)}")

  defp number(runtime), do: runtime.kernel.session.number
end
