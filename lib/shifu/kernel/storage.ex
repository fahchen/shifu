defmodule Shifu.Kernel.Storage do
  @moduledoc """
  What the kernel does with a Tape.

  An adapter that crashes or runs into a timeout is the same as one that answers
  with an error: whether something was written is unknown.
  """

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Snapshot
  alias Shifu.Kernel.State
  alias Shifu.Tape

  @doc """
  Reads what the state is computed from: where to start, and the entries after
  that.

  A snapshot only saves time. If it is damaged, was made with another
  configuration or is ahead of the Tape, the Tape is read from the start.

  `further` is called before each call of the adapter but the first, see `read/3`.
  """
  @spec load(Tape.t(), State.t(), (-> term())) ::
          {:ok, State.t(), [Entry.t()]} | {:error, term()}
  def load(%Tape{} = tape, %State{} = initial, further \\ &nothing/0) do
    with :error <- after_snapshot(tape, initial, further),
         {:ok, entries} <- read(tape, 1, further),
         do: {:ok, initial, entries}
  end

  @doc """
  The list of plugins on the Tape, `nil` if there is none, and the last position.
  """
  @spec configured(Tape.t(), (-> term())) ::
          {:ok, PluginList.t() | nil, Entry.position() | 0} | {:error, term()}
  def configured(%Tape{} = tape, further) do
    with {:ok, position, list} when position > 0 <- snapshot_list(tape),
         _told = further.(),
         {:ok, [_last | entries]} <- read(tape, position, further) do
      {:ok, last_list(entries, list), position + length(entries)}
    else
      {:error, reason} -> {:error, reason}
      _no_snapshot_to_go_by -> from_the_start(tape, further)
    end
  end

  defp snapshot_list(tape) do
    case guard(fn -> Tape.load_snapshot(tape) end) do
      {:ok, snapshot} -> Snapshot.list(snapshot, tape.session_id)
      # `load/3` says so when it comes to it.
      {:error, _reason} -> :error
    end
  end

  defp from_the_start(tape, further) do
    with {:ok, entries} <- read(tape, 1, further),
         do: {:ok, last_list(entries, nil), length(entries)}
  end

  defp last_list(entries, list) do
    Enum.reduce(entries, list, fn
      %Entry{type: :configured, data: data}, _earlier -> Map.delete(data, :meta)
      _entry, list -> list
    end)
  end

  @doc "Writes the group of a draft."
  @spec append(Tape.t(), Entry.position() | 0, [Entry.t(), ...]) :: :ok | {:error, term()}
  def append(%Tape{} = tape, expected, entries),
    do: guard(fn -> Tape.append(tape, expected, entries) end)

  @doc "Reads the Tape, in parts if the adapter can. `further` is called before each but the first."
  @spec read(Tape.t(), Entry.position(), (-> term())) :: {:ok, [Entry.t()]} | {:error, term()}
  def read(%Tape{} = tape, from, further \\ &nothing/0), do: parts(tape, from, further, [])

  defp parts(tape, from, further, read) do
    case guard(fn -> Tape.read_part(tape, from) end) do
      {:ok, entries, :more} ->
        further.()
        parts(tape, from + length(entries), further, [entries | read])

      {:ok, entries, :done} ->
        {:ok, [entries | read] |> Enum.reverse() |> Enum.concat()}

      error ->
        error
    end
  end

  defp nothing, do: :ok

  @doc "Stores a snapshot, unless the state isn't fit for one."
  @spec save_snapshot(Tape.t(), State.t()) :: :ok | {:error, term()}
  def save_snapshot(%Tape{} = tape, %State{} = state) do
    case Snapshot.pack(state) do
      {:ok, snapshot} -> guard(fn -> Tape.save_snapshot(tape, snapshot) end)
      :error -> :ok
    end
  end

  # Reads from the last entry the snapshot covers, to see that it is there.
  defp after_snapshot(tape, initial, further) do
    with {:ok, snapshot} when snapshot != nil <- guard(fn -> Tape.load_snapshot(tape) end),
         {:ok, state} <- Snapshot.unpack(initial, snapshot),
         _told = further.(),
         {:ok, [_last | entries]} <- read(tape, state.session.position, further) do
      {:ok, state, entries}
    else
      {:error, reason} ->
        Logger.warning("shifu can't use the snapshot of #{tape.session_id}: #{inspect(reason)}")
        :error

      _unusable ->
        :error
    end
  end

  defp guard(fun) do
    fun.()
  catch
    # Not with the arguments of a call that got no answer: they are what is written.
    kind, reason -> {:error, {kind, Crash.without_args(reason)}}
  end
end
