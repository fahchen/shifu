defmodule Shifu.Kernel.Runtime do
  @moduledoc """
  What the agent of a Session holds, and the steps every message has in common.

  Entries go to the Tape first and to the state, the calls and the subscribers
  after that.

  Reading and writing is a message to the `Shifu.Kernel.TapeWriter` and one back. So
  what comes after it is a function, `then`, which is kept with the request and gets
  the runtime of that later time. One such request goes on at a time, `storing`,
  and the agent puts everything off meanwhile but a stop, a question for the status and
  the output of a tool. A stop ends what it covers at once and is written next,
  before anything that was put off. A snapshot is saved without waiting.

  Nothing is appended while the supervisor of the tool runners isn't there. A
  Session that is closed ends it first, before any process of a plugin. So plugins
  that were asked while it was there had all their processes. Without it the group
  is dropped, and this computes the Session again once it is back, which it never is
  if the Session is closing. When the Tape can't be written, whether the group is there is
  unknown, or somebody else is writing. Either way everything here is forgotten
  and computed again from the Tape.

  ## Plugins may lag behind

  What the kernel knows of the Session is always as of the last entry. A stop, and
  whatever else nobody can prevent, is written without asking a plugin, so what
  plugins keep on the Session may be older. `behind` says from where they have to
  catch up. The next round starts with that. After a restart that is the whole
  Tape, and a stop doesn't have to wait for it.

  ## Plugins may break

  Then nothing is written, and they are asked again: when something happens, and
  after a while even if nothing does.
  """

  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Requests
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Subscribers
  alias Shifu.PluginCrash
  alias Shifu.Session

  @max_delay 5_000
  # Between two tries to have a plugin work again.
  @first_retry 200
  @last_retry 60_000
  @idle %{held: [], wait: nil, after: nil}
  # Who has a say in what comes from outside.
  @from_outside [:prepare_entry, :revise_entry, :check_entry, :apply_entry]

  typed_structor do
    @typedoc """
      * `initial` - the state for an empty Tape, without what plugins bring until
        they have said that
      * `starting?` - plugins aren't ready, so none is asked
      * `kernel` - the state now, `nil` as long as the Tape can't be read
      * `behind` - `nil`, or the state plugins have last seen and the entries since
      * `crash` - how a plugin broke in the last round, `nil` if none did
      * `later` - a timer, until plugins are asked again after a crash
      * `crashes` - how often that was, since the last group that was written
      * `round` - what plugins are being asked right now, `nil` if nothing is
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
    """

    field :initial, State.t(), enforce: true
    field :kernel, State.t()
    field :starting?, boolean(), default: true
    field :subscribers, Subscribers.t(), enforce: true
    field :calls, Calls.t(), enforce: true
    field :snapshot_every, pos_integer(), enforce: true
    field :max_proposals, pos_integer() | :infinity, enforce: true
    field :behind, {State.t(), [Entry.t()]}
    field :crash, PluginCrash.t()
    field :later, reference()
    field :round, Rounds.t()
    field :wake, reference()
    field :crashes, non_neg_integer(), default: 0
    field :snapshot_position, non_neg_integer(), default: 0
    field :idle, Round.idle(), default: @idle
    field :steps, non_neg_integer(), default: 0
    field :failures, non_neg_integer(), default: 0
    field :advancing?, boolean(), default: false
    field :told, MapSet.t(), default: MapSet.new()
    field :last, Session.t()
    field :stops, [{Entry.t(), [GenServer.from()]}], default: []
    field :requests, Requests.t()
    field :storing, storing()
  end

  @typedoc """
  `entries` are those that are being written, `then` gets the answer and the
  runtime.
  """
  @type storing :: %{entries: [Entry.t()], then: (term(), t() -> t())}

  @typedoc "What comes of writing."
  @type written :: ({:ok | {:error, term()}, t()} -> t())

  @doc "Nothing to report from the plugins."
  @spec idle() :: Round.idle()
  def idle, do: @idle

  @doc "The ID of the Session."
  @spec session_id(t()) :: String.t()
  def session_id(%__MODULE__{} = runtime), do: runtime.initial.session.id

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

  @doc """
  Takes over what plugins brought.

  A state that is there already keeps what it got from the Tape.
  """
  @spec set_up(t(), Setup.t()) :: t()
  def set_up(%__MODULE__{} = runtime, %Setup{state: state}) do
    kernel =
      with %State{session: session} = kernel <- runtime.kernel do
        %{kernel | config: state.config, session: %{session | tools: state.session.tools}}
      end

    calls = %{runtime.calls | tools: state.config.tools}
    %{runtime | initial: state, kernel: kernel, calls: calls}
  end

  @doc "Has this process look again shortly for what to do."
  @spec try_again(t()) :: t()
  def try_again(%__MODULE__{} = runtime) do
    Process.send_after(self(), :try_again, 10)
    runtime
  end

  @doc """
  Reads the Tape, and writes the stops that came while that wasn't possible.
  Plugins catch up in the next round.
  """
  @spec rebuild(t(), ({:ok | :error, t()} -> t())) :: t()
  def rebuild(%__MODULE__{} = runtime, then) do
    store(runtime, {:load, runtime.initial}, [], fn
      {:ok, state, entries}, runtime ->
        loaded(runtime, state, entries, then)

      {:error, reason}, runtime ->
        then.({:error, storage_failed(runtime, "read the Tape", reason)})
    end)
  end

  defp loaded(runtime, state, entries, then) do
    state = current(state, runtime.initial)
    runtime = %{runtime | kernel: state, last: nil, behind: nil, idle: @idle, steps: 0}
    runtime = runtime |> lag(entries) |> Map.put(:snapshot_position, state.session.position)

    done = fn
      %{kernel: nil} = runtime -> then.({:error, runtime})
      runtime -> then.({:ok, advance(runtime)})
    end

    catch_up(runtime, &write_stops(&1, done))
  end

  # What plugins brought may be newer than what a request was sent with.
  defp current(state, %State{config: config, session: %{tools: tools}}),
    do: %{state | config: config, session: %{state.session | tools: tools}}

  @doc """
  Takes an entry from outside, see `Shifu.Kernel.Round.take/4`.

  Plugins are asked about it, so what became of it is known later. That goes to
  `then`.
  """
  @spec take(t(), Entry.t(), [Entry.t()], ({Shifu.reply() | {:refused, term()}, t()} -> t())) ::
          t()
  def take(%__MODULE__{} = runtime, entry, added \\ [], then) do
    job = &Round.take(&1, entry, added, &2)
    Rounds.run(runtime, @from_outside, job, &taken(&1, then))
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

  The processes it covers end at once. Whoever asked, `from`, gets the answer once it
  is written, or as soon as it is clear that it can't be for now. Then it is written
  once the Tape works again. `then` runs after that, unless the runtime is storing
  something: that goes on as it would, and writes the stop next.
  """
  @spec stop(t(), Entry.t(), GenServer.from(), (t() -> t())) :: t()
  def stop(%__MODULE__{kernel: nil, storing: nil} = runtime, entry, from, then) do
    runtime = kill_covered(runtime, entry)
    GenServer.reply(from, {:error, :rebuilding})
    then.(queue_stop(runtime, entry, []))
  end

  # The Tape is being read, so the answer can wait for that.
  def stop(%__MODULE__{kernel: nil} = runtime, entry, from, _then),
    do: runtime |> kill_covered(entry) |> queue_stop(entry, [from])

  def stop(%__MODULE__{} = runtime, entry, from, then) do
    runtime = runtime |> cancel_covered(entry) |> queue_stop(entry, [from])
    if runtime.storing, do: runtime, else: write_stops(runtime, then)
  end

  # Without the state, going by the Session before the Tape failed.
  defp kill_covered(runtime, entry) do
    ids = covered(runtime.last, entry.data.target)
    %{runtime | calls: Enum.reduce(ids, runtime.calls, &Calls.kill(&2, &1))}
  end

  # As it will be once what is being written is.
  defp cancel_covered(%{kernel: %{session: session}} = runtime, entry) do
    writing = if runtime.storing, do: runtime.storing.entries, else: []
    session = record(session, writing)

    case Rules.check(session, entry) do
      :ok ->
        ids = covered(session, entry.data.target)
        %{runtime | calls: Enum.reduce(ids, runtime.calls, &Calls.cancel(&2, &1))}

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
  defp covered(nil, :run), do: []

  defp covered(last, :run) do
    for {id, %{mode: :foreground, outcome: nil}} <- last.calls, do: id
  end

  defp covered(_last, call_id), do: [call_id]

  # One stays first until it is written, so they keep their order.
  defp write_stops(%{kernel: kernel, stops: stops} = runtime, then)
       when kernel == nil or stops == [],
       do: then.(runtime)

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
    Enum.each(froms, &GenServer.reply(&1, reply))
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
    now = now()

    entries =
      entries
      |> Enum.with_index(position(runtime) + 1)
      |> Enum.map(fn {entry, position} -> Entry.put_position(entry, position, now) end)

    keep = fn runtime -> runtime |> lag(entries) |> written(entries, %{}) |> advance() end
    append(runtime, entries, keep, then)
  end

  # Stops that came while something was written go before whatever comes after it.
  defp stops_next({reply, runtime}, then), do: write_stops(runtime, &then.({reply, &1}))

  # The kernel goes ahead, plugins see these entries in the next round.
  defp lag(runtime, []), do: runtime

  defp lag(%{kernel: kernel} = runtime, entries) do
    {seen, earlier} = runtime.behind || {kernel, []}
    kernel = %{kernel | session: record(kernel.session, entries)}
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

    append(runtime, entries, keep, &stops_next(&1, then))
  end

  defp append(runtime, entries, keep, then) do
    if Names.whereis({:tool_runners, session_id(runtime)}) do
      store(runtime, {:append, position(runtime), entries}, entries, fn
        :ok, runtime ->
          then.({:ok, keep.(%{runtime | failures: 0, crashes: 0})})

        {:error, reason}, runtime ->
          then.({{:error, reason}, not_written(runtime, entries, reason)})
      end)
    else
      Process.send_after(self(), :rebuild, 10)
      then.({{:error, :rebuilding}, forget(runtime, :rebuilding)})
    end
  end

  defp store(%{storing: nil} = runtime, request, entries, then) do
    requests = Requests.ask(runtime.requests, request, :storing)
    %{runtime | requests: requests, storing: %{entries: entries, then: then}}
  end

  @doc "Goes on with what the writer has answered."
  @spec answered(t(), :storing | :snapshot, answer :: term()) :: t()
  def answered(%__MODULE__{storing: %{then: then}} = runtime, :storing, answer),
    do: then.(answer, %{runtime | storing: nil})

  def answered(%__MODULE__{} = runtime, :snapshot, :ok), do: runtime

  # Storage that hangs, with nothing that would find out.
  def answered(%__MODULE__{storing: nil, kernel: %{}} = runtime, :snapshot, {:error, :timeout}) do
    runtime
    |> storage_failed("save a snapshot", :timeout)
    |> Rounds.park()
    |> Rounds.resume()
  end

  def answered(%__MODULE__{} = runtime, :snapshot, {:error, reason}) do
    warn(runtime, "can't save a snapshot", reason)
    runtime
  end

  # They may be on the Tape in spite of the error. So a call that was to move to the
  # background doesn't count as one of the Run any more.
  defp not_written(runtime, entries, reason) do
    last = record(runtime.kernel.session, entries)
    %{storage_failed(runtime, "write to the Tape", reason) | last: last}
  end

  defp written(runtime, entries, requests) do
    %{
      runtime
      | calls: Calls.written(runtime.calls, entries, requests),
        subscribers: Subscribers.send_entries(runtime.subscribers, entries)
    }
  end

  @doc """
  Takes over the state of a draft. Its entries are written, or there are none.

  Plugins have seen everything then.
  """
  @spec keep(t(), Draft.t()) :: t()
  def keep(%__MODULE__{} = runtime, %Draft{} = draft),
    do: noted(%{runtime | kernel: draft.state, behind: nil}, draft)

  @doc "Takes note of a draft in which a plugin broke on what is on the Tape."
  @spec stay_behind(t(), Draft.t()) :: t()
  def stay_behind(%__MODULE__{behind: {_seen, entries}} = runtime, %Draft{state: seen} = draft) do
    kernel = %{runtime.kernel | skipped: seen.skipped}
    noted(%{runtime | kernel: kernel, behind: {seen, entries}}, draft)
  end

  defp noted(runtime, %Draft{notices: notices, state: %State{skipped: skipped}}) do
    runtime = notices |> Enum.reverse() |> Enum.reduce(runtime, &notify(&2, &1))

    crashes =
      for {:plugin_crashed, crash} <- notices, not is_map_key(skipped, crash.plugin), do: crash

    crash = List.first(crashes)
    if crash, do: ask_later(%{runtime | crash: crash}), else: %{runtime | crash: nil}
  end

  # Less and less often, until something is written again.
  defp ask_later(%{later: nil} = runtime) do
    delay = min(@first_retry * Integer.pow(2, min(runtime.crashes, 10)), @last_retry)
    later = Process.send_after(self(), :ask_later, delay)
    %{runtime | later: later, crashes: runtime.crashes + 1}
  end

  defp ask_later(runtime), do: runtime

  @doc "Has the plugins asked again now."
  @spec ask_again(t()) :: t()
  def ask_again(%__MODULE__{later: later} = runtime) do
    if later, do: Process.cancel_timer(later)
    advance(%{runtime | later: nil})
  end

  @doc "Tells the subscribers something that is not on the Tape."
  @spec notify(t(), term()) :: t()
  def notify(%__MODULE__{} = runtime, notice) do
    log(runtime, notice)
    :ok = Subscribers.send_notice(runtime.subscribers, notice)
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

  @doc "Adds a subscriber and sends it what is there already, and `then` answers."
  @spec subscribe(t(), pid(), Entry.position(), (t() -> t())) :: t()
  def subscribe(%__MODULE__{} = runtime, pid, from, then) do
    runtime = %{runtime | subscribers: Subscribers.add(runtime.subscribers, pid, from)}
    catch_up(runtime, &write_stops(&1, then))
  end

  @doc """
  Forgets the state and has it computed again.

  Right away after the first failure, then less and less often. Only a group
  that was written shows that things work again.
  """
  @spec storage_failed(t(), String.t(), term()) :: t()
  def storage_failed(%__MODULE__{} = runtime, what, reason) do
    warn(runtime, "can't #{what}", reason)
    wait = max(delay(runtime.failures), Requests.pause(runtime.requests))
    Process.send_after(self(), :rebuild, wait)
    %{forget(runtime, reason) | failures: runtime.failures + 1}
  end

  # The state is computed again from the Tape. Nobody knows when the stops are written,
  # so whoever waits for one hears that now.
  defp forget(runtime, reason) do
    # The same answer as for a stop that comes while the Tape can't be read.
    reason = if runtime.kernel, do: reason, else: :rebuilding

    for {_entry, froms} <- runtime.stops,
        from <- froms,
        do: GenServer.reply(from, {:error, reason})

    %{
      runtime
      | kernel: nil,
        stops: Enum.map(runtime.stops, fn {entry, _froms} -> {entry, []} end),
        last: if(runtime.kernel, do: runtime.kernel.session, else: runtime.last),
        behind: nil,
        calls: Calls.forget(runtime.calls)
    }
  end

  defp delay(0), do: 0
  defp delay(failures), do: min(50 * Integer.pow(2, min(failures, 10)), @max_delay)

  defp snapshot(runtime) do
    if position(runtime) - runtime.snapshot_position >= runtime.snapshot_every do
      requests = Requests.ask(runtime.requests, {:save_snapshot, runtime.kernel}, :snapshot)
      %{runtime | requests: requests, snapshot_position: position(runtime)}
    else
      runtime
    end
  end

  # Reads what somebody doesn't have yet. If that fails they get it after the
  # Session has been computed again.
  defp catch_up(%{kernel: nil} = runtime, then), do: then.(runtime)

  defp catch_up(runtime, then) do
    case Subscribers.behind(runtime.subscribers, position(runtime)) do
      nil ->
        then.(runtime)

      from ->
        store(runtime, {:read, from}, [], fn
          {:ok, entries}, runtime ->
            subscribers = Subscribers.send_entries(runtime.subscribers, entries)
            then.(%{runtime | subscribers: subscribers})

          {:error, reason}, runtime ->
            then.(storage_failed(runtime, "read the Tape", reason))
        end)
    end
  end

  # Output is for whoever listens, and too much for a log.
  defp log(_runtime, {:output, _call_id, _chunk}), do: :ok

  defp log(runtime, {:plugin_crashed, %PluginCrash{} = crash}) do
    Logger.error(fn ->
      "#{inspect(crash.plugin)}.#{crash.callback} broke in the Session #{session_id(runtime)}: " <>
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

  defp position(runtime), do: runtime.kernel.session.position
end
