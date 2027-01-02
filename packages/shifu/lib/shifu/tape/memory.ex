defmodule Shifu.Tape.Memory do
  @moduledoc """
  Keeps Tapes in the memory of one process.

  They survive a crash of the processes of the Session, but not of this one
  or of the node. Meant for tests, and for Sessions that may be lost.

      {:ok, _pid} = Shifu.Tape.Memory.start_link(name: MyApp.Tapes)
      Shifu.Tape.new("s_1", {Shifu.Tape.Memory, server: MyApp.Tapes})

  ## Options

    * `:server` - the process. Required.
    * `:timeout` - how many milliseconds to wait for it, 5_000 by default. After that
      the answer is `{:error, :timeout}`.
  """

  @behaviour Shifu.Tape

  use Agent

  alias Shifu.Kernel.Options

  @schema Options.schema!(
            server: [type: :any, required: true],
            timeout: [type: :timeout, default: 5_000]
          )

  @empty %{entries: [], number: 0, snapshots: []}

  # A rewind goes back to an earlier one. The older ones are dropped.
  @kept 10

  @doc "Starts a process that holds any number of Tapes. Takes the options of `GenServer`."
  @spec start_link(GenServer.options()) :: Agent.on_start()
  def start_link(opts \\ []), do: Agent.start_link(fn -> %{} end, opts)

  # Each line of each Session has its entries, newest first.

  @impl Shifu.Tape
  def append(session_id, line, expected, entries, opts) do
    ask(opts, fn sessions ->
      case fetch(sessions, session_id, line) do
        %{number: ^expected} = tape ->
          all = Enum.reverse(entries, tape.entries)
          tape = %{tape | entries: all, number: expected + length(entries)}
          {:ok, put(sessions, session_id, line, tape)}

        _moved_on ->
          {{:error, :conflict}, sessions}
      end
    end)
  end

  @impl Shifu.Tape
  def read(session_id, seen, opts) do
    ask(opts, fn sessions ->
      lines = Map.get(sessions, session_id, %{})
      {{:ok, Map.new(lines, &unseen(&1, seen))}, sessions}
    end)
  end

  # This stops at the first entry that isn't wanted.
  defp unseen({line, %{entries: entries}}, seen) do
    last = Map.get(seen, line, 0)
    {line, entries |> Enum.take_while(&(&1.number > last)) |> Enum.reverse()}
  end

  @impl Shifu.Tape
  def save_snapshot(session_id, line, snapshot, opts) do
    ask(opts, fn sessions ->
      tape = fetch(sessions, session_id, line)
      tape = %{tape | snapshots: Enum.take([snapshot | tape.snapshots], @kept)}
      {:ok, put(sessions, session_id, line, tape)}
    end)
  end

  @impl Shifu.Tape
  def load_snapshot(session_id, line, at_most, opts) do
    ask(opts, fn sessions ->
      %{snapshots: snapshots} = fetch(sessions, session_id, line)
      {{:ok, Enum.find(snapshots, &(at_most == nil or &1.number <= at_most))}, sessions}
    end)
  end

  defp fetch(sessions, session_id, line),
    do: get_in(sessions, [session_id, line]) || @empty

  defp put(sessions, session_id, line, tape),
    do: put_in(sessions, [Access.key(session_id, %{}), line], tape)

  defp ask(opts, fun) do
    opts = Options.validate!(opts, @schema)

    try do
      Agent.get_and_update(opts[:server], fun, opts[:timeout])
    catch
      :exit, {:timeout, _call} -> {:error, :timeout}
    end
  end
end
