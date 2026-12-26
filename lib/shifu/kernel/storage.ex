defmodule Shifu.Kernel.Storage do
  @moduledoc """
  What the kernel does with a Tape.

  An adapter that crashes or runs into a timeout is the same as one that answers
  with an error: whether something was written is unknown.
  """

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Snapshot
  alias Shifu.Kernel.State
  alias Shifu.Tape

  @doc """
  Reads what the state is computed from: where to start, and the entries after
  that.

  A snapshot only saves time. If it is damaged, was made with another
  configuration or is ahead of the Tape, the Tape is read from the start.
  """
  @spec load(Tape.t(), State.t()) :: {:ok, State.t(), [Entry.t()]} | {:error, term()}
  def load(%Tape{} = tape, %State{} = initial) do
    with :error <- after_snapshot(tape, initial),
         {:ok, entries} <- read(tape, 1),
         do: {:ok, initial, entries}
  end

  @doc "Writes the group of a draft."
  @spec append(Tape.t(), Entry.position() | 0, [Entry.t(), ...]) :: :ok | {:error, term()}
  def append(%Tape{} = tape, expected, entries),
    do: guard(fn -> Tape.append(tape, expected, entries) end)

  @doc "Reads the Tape."
  @spec read(Tape.t(), Entry.position()) :: {:ok, [Entry.t()]} | {:error, term()}
  def read(%Tape{} = tape, from), do: guard(fn -> Tape.read(tape, from) end)

  @doc "Stores a snapshot, unless the state isn't fit for one."
  @spec save_snapshot(Tape.t(), State.t()) :: :ok | {:error, term()}
  def save_snapshot(%Tape{} = tape, %State{} = state) do
    case Snapshot.pack(state) do
      {:ok, snapshot} -> guard(fn -> Tape.save_snapshot(tape, snapshot) end)
      :error -> :ok
    end
  end

  # Reads from the last entry the snapshot covers, to see that it is there.
  defp after_snapshot(tape, initial) do
    with {:ok, snapshot} when snapshot != nil <- guard(fn -> Tape.load_snapshot(tape) end),
         {:ok, state} <- Snapshot.unpack(initial, snapshot),
         {:ok, [_last | entries]} <- read(tape, state.session.position) do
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
