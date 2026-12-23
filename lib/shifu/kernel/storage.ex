defmodule Shifu.Kernel.Storage do
  @moduledoc """
  What the kernel does with a Tape.

  An adapter that crashes or runs into a timeout is the same as one that answers
  with an error: whether something was written is unknown.
  """

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Snapshot
  alias Shifu.Kernel.State
  alias Shifu.Session
  alias Shifu.Tape

  @doc """
  Computes the state from the snapshot and the Tape.

  A snapshot only saves time. If it is damaged, was made with another
  configuration or is ahead of the Tape, the Tape is read from the start.
  """
  @spec rebuild(Tape.t(), State.t(), DateTime.t()) :: {:ok, Draft.t()} | {:error, term()}
  def rebuild(%Tape{} = tape, %State{} = initial, at) do
    with :error <- after_snapshot(tape, initial),
         {:ok, entries} <- read(tape, 1) do
      {:ok, replay(initial, entries, at)}
    else
      {:ok, state, entries} -> {:ok, replay(state, entries, at)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Computes the Session as it was at `position`, from the start of the Tape."
  @spec session_at(Tape.t(), State.t(), Entry.position(), DateTime.t()) ::
          {:ok, Session.t()} | {:error, term()}
  def session_at(%Tape{} = tape, %State{} = initial, position, at) do
    with {:ok, entries} <- read(tape, 1),
         do: {:ok, replay(initial, Enum.take(entries, position), at).state.session}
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

  defp replay(state, entries, at),
    do: Enum.reduce(entries, Draft.new(state, at), &Draft.replay(&2, &1))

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
    kind, reason -> {:error, {kind, reason}}
  end
end
