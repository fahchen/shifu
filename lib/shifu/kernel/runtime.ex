defmodule Shifu.Kernel.Runtime do
  @moduledoc """
  What the agent of a Session holds, and the steps every message has in common.

  Entries go to the Tape first and to the state, the calls and the subscribers
  after that. When the Tape can't be written, whether the group is there is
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

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.Kernel.Subscribers
  alias Shifu.PluginCrash
  alias Shifu.Session
  alias Shifu.Tape

  @max_delay 5_000
  # Between two tries to have a plugin work again.
  @first_retry 200
  @last_retry 60_000
  @idle %{held: [], wait: nil, after: nil}

  @enforce_keys [:initial, :tape, :subscribers, :calls, :snapshot_every]
  defstruct [
    :initial,
    :kernel,
    :tape,
    :subscribers,
    :calls,
    :snapshot_every,
    :behind,
    :crash,
    :later,
    crashes: 0,
    snapshot_position: 0,
    idle: @idle,
    steps: 0,
    failures: 0,
    advancing?: false
  ]

  @typedoc """
    * `initial` - the state for an empty Tape
    * `kernel` - the state now, `nil` as long as the Tape can't be read
    * `behind` - `nil`, or the state plugins have last seen and the entries since
    * `crash` - how a plugin broke in the last round, `nil` if none did
    * `later` - a timer, until plugins are asked again after a crash
    * `crashes` - how often that was, since the last group that was written
    * `idle` - why nothing was written the last time plugins were asked
    * `steps` - proposals since the last message
    * `failures` - of the storage, since the last group that was written
    * `advancing?` - an `:advance` is on its way
  """
  @type t :: %__MODULE__{
          initial: State.t(),
          kernel: State.t() | nil,
          behind: {State.t(), [Entry.t()]} | nil,
          crash: PluginCrash.t() | nil,
          later: reference() | nil,
          crashes: non_neg_integer(),
          tape: Tape.t(),
          subscribers: Subscribers.t(),
          calls: Calls.t(),
          snapshot_every: pos_integer(),
          snapshot_position: non_neg_integer(),
          idle: Round.idle(),
          steps: non_neg_integer(),
          failures: non_neg_integer(),
          advancing?: boolean()
        }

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

  @doc "Reads the Tape. Plugins catch up with it in the next round."
  @spec rebuild(t()) :: {:ok | :error, t()}
  def rebuild(%__MODULE__{} = runtime) do
    case Storage.load(runtime.tape, runtime.initial) do
      {:ok, state, entries} ->
        runtime = %{runtime | kernel: state, behind: nil, idle: @idle, steps: 0}
        runtime = runtime |> lag(entries) |> Map.put(:snapshot_position, state.session.position)
        runtime = catch_up(runtime)
        if runtime.kernel, do: {:ok, advance(runtime)}, else: {:error, runtime}

      {:error, reason} ->
        {:error, storage_failed(runtime, "read the Tape", reason)}
    end
  end

  @doc "Takes an entry from outside, see `Shifu.Kernel.Round.take/3`."
  @spec take(t(), Entry.t()) :: {Shifu.reply() | {:refused, term()}, t()}
  def take(%__MODULE__{} = runtime, entry) do
    case Rounds.run(runtime, &Round.take(&1, entry, &2)) do
      {:ok, draft, runtime} -> write(runtime, draft)
      {{:error, {:duplicate, _position}}, _draft, runtime} -> {:ok, runtime}
      {{:error, violation}, _draft, runtime} -> {{:refused, violation}, runtime}
      {{:rejected, reason}, _draft, runtime} -> {{:rejected, reason}, runtime}
      {{:crash, crash}, _draft, runtime} -> {{:error, crash}, runtime}
      {:stuck, reason, runtime} -> {{:error, reason}, runtime}
    end
  end

  @doc "Requests a stop. Nobody can prevent it, and asking twice does no harm."
  @spec stop(t(), Entry.t()) :: {Shifu.reply(), t()}
  def stop(%__MODULE__{} = runtime, entry) do
    case Rules.check(runtime.kernel.session, entry) do
      :ok -> force(runtime, [entry])
      {:error, {:duplicate, _position}} -> {:ok, runtime}
      {:error, :stopping} -> {:ok, runtime}
      {:error, :not_open} -> {{:rejected, :not_open}, runtime}
    end
  end

  @doc """
  Writes entries nobody can prevent: a stop, and what the kernel itself writes.

  The caller has checked them against the rules. A stop ends the calls that give
  up their results to it, see `Shifu.Kernel.State.with_consequences/2`.
  """
  @spec force(t(), [Entry.t(), ...]) :: {:ok | {:error, term()}, t()}
  def force(%__MODULE__{} = runtime, entries) do
    now = now()

    entries =
      entries
      |> Enum.flat_map(&State.with_consequences(runtime.kernel, &1))
      |> Enum.with_index(position(runtime) + 1)
      |> Enum.map(fn {entry, position} -> Entry.put_position(entry, position, now) end)

    append(runtime, entries, fn runtime ->
      runtime |> lag(entries) |> written(entries, %{}) |> advance()
    end)
  end

  # The kernel goes ahead, plugins see these entries in the next round.
  defp lag(runtime, []), do: runtime

  defp lag(%{kernel: kernel} = runtime, entries) do
    {seen, earlier} = runtime.behind || {kernel, []}

    session =
      Enum.reduce(entries, kernel.session, fn entry, session ->
        session |> Session.record(entry) |> Session.prune(entry)
      end)

    %{runtime | kernel: %{kernel | session: session}, behind: {seen, earlier ++ entries}}
  end

  @doc "Writes the group of a draft and takes over its state."
  @spec write(t(), Draft.t()) :: {:ok | {:error, term()}, t()}
  def write(%__MODULE__{} = runtime, %Draft{} = draft) do
    entries = Draft.entries(draft)

    append(runtime, entries, fn runtime ->
      runtime |> keep(draft) |> written(entries, draft.requests) |> snapshot() |> advance()
    end)
  end

  defp append(runtime, entries, continue) do
    case Storage.append(runtime.tape, position(runtime), entries) do
      :ok -> {:ok, continue.(%{runtime | failures: 0, crashes: 0})}
      {:error, reason} -> {{:error, reason}, storage_failed(runtime, "write to the Tape", reason)}
    end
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

    crash =
      Enum.find_value(notices, fn {:plugin_crashed, crash} ->
        if not is_map_key(skipped, crash.plugin), do: crash
      end)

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

  @doc "Adds a subscriber and sends it what is there already."
  @spec subscribe(t(), pid(), Entry.position()) :: t()
  def subscribe(%__MODULE__{} = runtime, pid, from),
    do: catch_up(%{runtime | subscribers: Subscribers.add(runtime.subscribers, pid, from)})

  @doc """
  Forgets the state and has it computed again.

  Right away after the first failure, then less and less often. Only a group
  that was written shows that things work again.
  """
  @spec storage_failed(t(), String.t(), term()) :: t()
  def storage_failed(%__MODULE__{} = runtime, what, reason) do
    warn(runtime, "can't #{what}", reason)
    Process.send_after(self(), :rebuild, delay(runtime.failures))

    %{
      runtime
      | kernel: nil,
        behind: nil,
        calls: Calls.forget(runtime.calls),
        failures: runtime.failures + 1
    }
  end

  defp delay(0), do: 0
  defp delay(failures), do: min(50 * Integer.pow(2, min(failures, 10)), @max_delay)

  defp snapshot(runtime) do
    if position(runtime) - runtime.snapshot_position >= runtime.snapshot_every do
      with {:error, reason} <- Storage.save_snapshot(runtime.tape, runtime.kernel),
           do: warn(runtime, "can't save a snapshot", reason)

      %{runtime | snapshot_position: position(runtime)}
    else
      runtime
    end
  end

  # Reads what somebody doesn't have yet. If that fails they get it after the
  # Session has been computed again.
  defp catch_up(%{kernel: nil} = runtime), do: runtime

  defp catch_up(runtime) do
    case Subscribers.behind(runtime.subscribers, position(runtime)) do
      nil ->
        runtime

      from ->
        case Storage.read(runtime.tape, from) do
          {:ok, entries} ->
            %{runtime | subscribers: Subscribers.send_entries(runtime.subscribers, entries)}

          {:error, reason} ->
            storage_failed(runtime, "read the Tape", reason)
        end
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

  defp log(runtime, notice),
    do: Logger.warning("shifu Session #{session_id(runtime)}: #{inspect(notice)}")

  defp warn(runtime, what, reason),
    do: Logger.warning("shifu #{what} of #{session_id(runtime)}: #{inspect(reason)}")

  defp position(runtime), do: runtime.kernel.session.position
end
