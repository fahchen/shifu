defmodule Shifu.Plugins.Secrets.Keeper do
  @moduledoc false
  # The process of `Shifu.Plugins.Secrets`. It hands what a read got to whoever waits for
  # that very read, so that the value never is the result of a call.
  #
  # It also has the value of each secret that still has to be taken out of entries,
  # for that and for nothing else. While it has one, a `Shifu.Plugins.Secrets.Follower` tells it
  # what is written. So it knows when to drop it.
  #
  # Values are inside functions everywhere in here and on the way: none shows up
  # when a state, a message or an exit reason is printed.

  use GenServer

  alias Shifu.Entry
  alias Shifu.Plugins.Secrets.Follower
  alias Shifu.Plugins.Secrets.Scope

  @typedoc "What a read got."
  @type answer :: {:ok, (-> term())} | {:error, :not_found | :absent | :unavailable | :unknown}

  @typedoc "A secret that has to be taken out from now on, and the read that got it."
  @type kept :: %{
          name: String.t(),
          value: (-> binary()),
          holder: Entry.call_id() | nil,
          background?: boolean()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "Says that the calling process waits for the read with that key."
  @spec expect(GenServer.name(), term()) :: :ok
  def expect(keeper, key), do: GenServer.call(keeper, {:expect, key})

  @doc "The answer of the read, which has ended by then. Nobody waits for it after that."
  @spec take(GenServer.name(), term()) :: answer() | :none
  def take(keeper, key), do: GenServer.call(keeper, {:take, key})

  @doc """
  Passes on what the read with that key and that call ID got, and first keeps what has to
  be taken out.
  """
  @spec deliver(GenServer.name(), term(), Entry.call_id(), answer(), kept() | nil) :: :ok
  def deliver(keeper, key, id, answer, kept),
    do: GenServer.call(keeper, {:deliver, key, id, answer, kept})

  @doc "The secrets that those reads got, or all that are kept for a line."
  @spec values(GenServer.name(), [Entry.call_id()] | {:all, Entry.line()}) ::
          [{String.t(), (-> binary())}]
  def values(keeper, which), do: GenServer.call(keeper, {:values, which})

  @impl GenServer
  def init(opts) do
    Process.flag(:sensitive, true)

    # `waiting`, by key: a monitor of who waits, and the answer. `kept`, by the read.
    # `follower` tells of what is written, and `seen` is the last number of each line that it
    # has told of, or that it started after.
    state = %{
      thread: Keyword.fetch!(opts, :thread),
      waiting: %{},
      kept: %{},
      seen: %{},
      follower: nil
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:expect, key}, {pid, _tag}, state) do
    {:reply, :ok, put_in(state.waiting[key], %{monitor: Process.monitor(pid), answer: :none})}
  end

  def handle_call({:take, key}, _from, state) do
    case Map.pop(state.waiting, key) do
      {nil, _waiting} ->
        {:reply, :none, state}

      {%{monitor: monitor, answer: answer}, waiting} ->
        Process.demonitor(monitor, [:flush])
        {:reply, answer, %{state | waiting: waiting}}
    end
  end

  def handle_call({:deliver, key, id, answer, kept}, _from, state) do
    waiting = Map.replace_lazy(state.waiting, key, &%{&1 | answer: answer})
    {:reply, :ok, keep(%{state | waiting: waiting}, id, kept)}
  end

  def handle_call({:values, which}, _from, state) do
    kept =
      case which do
        {:all, line} -> Map.filter(state.kept, &match?({{^line, _number}, _read}, &1))
        ids -> Map.take(state.kept, ids)
      end

    {:reply, for({_id, %{name: name, value: value}} <- kept, do: {name, value}), state}
  end

  @impl GenServer
  def handle_info({:written, follower, entry}, %{follower: follower} = state) do
    seen = Map.put(state.seen, entry.line, entry.number)
    before = {entry.line, entry.number - 1}
    kept = left(state.kept, before, &Scope.written(&1, entry))
    {:noreply, rest(%{state | seen: seen, kept: kept})}
  end

  # It says nothing about a read that hasn't been heard of yet.
  def handle_info({:idle, follower, line}, %{follower: follower} = state) do
    kept = left(state.kept, {line, Map.get(state.seen, line, 0)}, &Scope.idle/1)
    {:noreply, rest(%{state | kept: kept})}
  end

  # Who waited.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    waiting = Map.reject(state.waiting, fn {_key, waiter} -> waiter.monitor == monitor end)
    {:noreply, %{state | waiting: waiting}}
  end

  # From a follower that was stopped meanwhile.
  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, _state} -> {:state, :hidden}
      {:message, _message} -> {:message, :hidden}
      {:log, _events} -> {:log, []}
      other -> other
    end)
  end

  # Drops of the reads of a line up to a number what doesn't count any more. What happened
  # says nothing about one that was asked for after it.
  defp left(kept, {line, last}, drop) do
    {before, others} =
      Map.split_with(kept, &match?({{^line, number}, _read} when number <= last, &1))

    Map.merge(others, drop.(before))
  end

  # Nothing more has to be heard if nothing is kept.
  defp rest(%{kept: kept} = state), do: if(kept == %{}, do: unfollow(state), else: state)

  # Entries from the read on say what becomes of it. One that was asked for before what has
  # been heard of needs those once more.
  defp keep(state, _id, nil), do: state

  defp keep(state, id, kept) do
    state = put_in(state.kept[id], kept)
    if told?(state, id), do: follow(unfollow(state)), else: state
  end

  # Whether an entry that says something about the read may have been missed.
  defp told?(%{follower: nil}, _id), do: true
  defp told?(%{seen: seen}, {line, number}), do: number <= Map.get(seen, line, number)

  # From the first of those reads of each line on, and of the other lines only what
  # comes from now on. To hear of an entry twice does no harm.
  defp follow(state) do
    seen =
      Enum.reduce(Map.keys(state.kept), %{}, fn {line, number}, seen ->
        Map.update(seen, line, number - 1, &min(&1, number - 1))
      end)

    {:ok, follower} = Follower.start_link(state.thread, seen)
    %{state | follower: follower, seen: seen}
  end

  defp unfollow(%{follower: nil} = state), do: state

  defp unfollow(state) do
    :ok = GenServer.stop(state.follower)
    %{state | follower: nil, seen: %{}}
  end
end
