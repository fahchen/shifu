defmodule Shifu.Tape.Memory do
  @moduledoc """
  Keeps Tapes in the memory of one process.

  They survive a crash of the process that owns the Session, but not of this one
  or of the node. Meant for tests, and for Sessions that may be lost.

      {:ok, _pid} = Shifu.Tape.Memory.start_link(name: MyApp.Tapes)
      Shifu.Tape.new("s_1", {Shifu.Tape.Memory, server: MyApp.Tapes})
  """

  @behaviour Shifu.Tape

  use Agent

  @empty %{entries: [], position: 0, snapshots: []}

  # A rewind goes back to an earlier one. The older ones are dropped.
  @kept 10

  @doc "Starts a process that holds any number of Tapes. Takes the options of `GenServer`."
  @spec start_link(GenServer.options()) :: Agent.on_start()
  def start_link(opts \\ []), do: Agent.start_link(fn -> %{} end, opts)

  @impl Shifu.Tape
  def append(session_id, expected, entries, opts) do
    Agent.get_and_update(server(opts), fn tapes ->
      case Map.get(tapes, session_id, @empty) do
        %{position: ^expected} = tape ->
          tape = %{
            tape
            | entries: Enum.reverse(entries, tape.entries),
              position: expected + length(entries)
          }

          {:ok, Map.put(tapes, session_id, tape)}

        _moved_on ->
          {{:error, :conflict}, tapes}
      end
    end)
  end

  @impl Shifu.Tape
  def read(session_id, from, opts) do
    tape = fetch(session_id, opts)

    # Newest first, so this stops at the first entry that isn't wanted.
    wanted = Enum.take_while(tape.entries, &(&1.position >= from))
    {:ok, Enum.reverse(wanted)}
  end

  @impl Shifu.Tape
  def save_snapshot(session_id, snapshot, opts) do
    Agent.update(server(opts), fn tapes ->
      tape = Map.get(tapes, session_id, @empty)
      snapshots = Enum.take([snapshot | tape.snapshots], @kept)
      Map.put(tapes, session_id, %{tape | snapshots: snapshots})
    end)
  end

  @impl Shifu.Tape
  def load_snapshot(session_id, opts), do: {:ok, List.first(fetch(session_id, opts).snapshots)}

  @impl Shifu.Tape
  def load_snapshot(session_id, at_most, opts) do
    early = &match?(%{position: position} when position <= at_most, &1)
    {:ok, Enum.find(fetch(session_id, opts).snapshots, early)}
  end

  defp fetch(session_id, opts), do: Agent.get(server(opts), &Map.get(&1, session_id, @empty))

  defp server(opts), do: Keyword.fetch!(opts, :server)
end
