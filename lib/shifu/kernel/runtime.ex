defmodule Shifu.Kernel.Runtime do
  @moduledoc """
  What the agent of a Session holds, and the steps every message has in common.

  Entries go to the Tape first and to the state, the calls and the subscribers
  after that. When the Tape can't be written, whether the group is there is
  unknown, or somebody else is writing. Either way everything here is forgotten
  and computed again from the Tape.
  """

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.Kernel.Subscribers
  alias Shifu.PluginCrash
  alias Shifu.Tape

  @max_delay 5_000
  @idle %{held: [], wait: nil, after: nil}

  @enforce_keys [:initial, :tape, :subscribers, :calls, :snapshot_every]
  defstruct [
    :initial,
    :kernel,
    :tape,
    :subscribers,
    :calls,
    :snapshot_every,
    snapshot_position: 0,
    idle: @idle,
    steps: 0,
    failures: 0,
    advancing?: false
  ]

  @typedoc """
    * `initial` - the state for an empty Tape
    * `kernel` - the state now, `nil` as long as it can't be computed
    * `idle` - why nothing was written the last time plugins were asked
    * `steps` - proposals since the last message
    * `failures` - of the storage, since the last group that was written
    * `advancing?` - an `:advance` is on its way
  """
  @type t :: %__MODULE__{
          initial: State.t(),
          kernel: State.t() | nil,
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

  @doc """
  Computes the state from the Tape. Also returns the Session right after the
  request of each call that is open, as far as they came by.
  """
  @spec rebuild(t()) ::
          {:ok, t(), %{optional(Entry.call_id()) => Shifu.Session.t()}} | {:error, t()}
  def rebuild(%__MODULE__{} = runtime) do
    case Storage.rebuild(runtime.tape, runtime.initial, now()) do
      {:ok, draft} ->
        runtime = %{runtime | kernel: draft.state, idle: @idle, steps: 0}
        runtime = %{runtime | snapshot_position: position(runtime)}
        runtime = runtime |> notify_all(draft.notices) |> catch_up()

        if runtime.kernel, do: {:ok, advance(runtime), draft.requests}, else: {:error, runtime}

      {:error, reason} ->
        {:error, storage_failed(runtime, "read the Tape", reason)}
    end
  end

  @doc "Takes an entry from outside, see `Shifu.Kernel.Round.take/3`."
  @spec take(t(), Entry.t()) :: {Shifu.reply() | {:refused, term()}, t()}
  def take(%__MODULE__{} = runtime, entry) do
    case Round.take(runtime.kernel, entry, now()) do
      {:ok, draft} -> write(runtime, draft)
      {{:error, {:duplicate, _position}}, _draft} -> {:ok, runtime}
      {{:error, violation}, _draft} -> {{:refused, violation}, runtime}
      {{:rejected, reason}, draft} -> {{:rejected, reason}, keep(runtime, draft)}
      {{:crash, crash}, draft} -> {{:error, crash}, keep(runtime, draft)}
    end
  end

  @doc "Writes entries that no plugin can prevent."
  @spec force(t(), [Entry.t(), ...]) :: {:ok | {:error, term()}, t()}
  def force(%__MODULE__{} = runtime, entries),
    do: write(runtime, Round.force(runtime.kernel, entries, now()))

  @doc "Writes the group of a draft and takes over its state."
  @spec write(t(), Draft.t()) :: {:ok | {:error, term()}, t()}
  def write(%__MODULE__{} = runtime, %Draft{} = draft) do
    entries = Draft.entries(draft)

    case Storage.append(runtime.tape, position(runtime), entries) do
      :ok ->
        runtime = keep(%{runtime | failures: 0}, draft)

        runtime = %{
          runtime
          | calls: Calls.written(runtime.calls, entries, draft.requests),
            subscribers: Subscribers.send_entries(runtime.subscribers, entries)
        }

        {:ok, runtime |> snapshot() |> advance()}

      {:error, reason} ->
        {{:error, reason}, storage_failed(runtime, "write to the Tape", reason)}
    end
  end

  @doc "Takes over the state of a draft. Its entries are written, or there are none."
  @spec keep(t(), Draft.t()) :: t()
  def keep(%__MODULE__{} = runtime, %Draft{} = draft),
    do: notify_all(%{runtime | kernel: draft.state}, draft.notices)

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

  defp notify_all(runtime, notices),
    do: notices |> Enum.reverse() |> Enum.reduce(runtime, &notify(&2, &1))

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
