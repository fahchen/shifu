defmodule Shifu.Secrets.Keeper do
  @moduledoc false
  # The process of `Shifu.Secrets`. It hands what a read got to whoever waits for
  # that very read, so that the value never is the result of a call.
  #
  # It also has the value of each secret that still has to be taken out of entries,
  # for that and for nothing else. While it has one, or an answer waits, a
  # `Shifu.Secrets.Follower` tells it what is written. So it knows when to drop the one,
  # and to give the other only once the read is on the Tape.
  #
  # Values are inside functions everywhere in here and on the way: none shows up
  # when a state, a message or an exit reason is printed.

  use GenServer

  alias Shifu.Entry
  alias Shifu.Secrets.Follower
  alias Shifu.Secrets.Scope

  @typedoc "What a read got."
  @type answer :: {:ok, (-> term())} | {:error, :not_found | :absent | :unavailable | :unknown}

  # What is said to who never said that it waits, or did to another keeper.
  @nobody :gone

  @typedoc "A secret that has to be taken out from now on, and the read that got it."
  @type kept :: %{
          name: String.t(),
          value: (-> binary()),
          holder: Entry.call_id() | nil,
          background?: boolean()
        }

  # How long a caller is left waiting before it looks whether the read is still on.
  @tick 20

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "Says that the calling process waits for the read with that key."
  @spec expect(GenServer.name(), term()) :: :ok
  def expect(keeper, key), do: GenServer.call(keeper, {:expect, key})

  @doc "The answer of the read, or `:pending` if there is none yet after a while."
  @spec await(GenServer.name(), term()) :: answer() | :pending | :gone
  def await(keeper, key), do: GenServer.call(keeper, {:await, key}, :infinity)

  @doc """
  The answer if it is there, and stops waiting for it. `:pending` if there is one, and what
  became of the read is yet to be heard of.
  """
  @spec take(GenServer.name(), term()) :: answer() | :pending | :none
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

    # `waiting`, by key: who waits, the answer, the read until its outcome is written,
    # and the call that waits now. `kept`, by the read. `follower` tells of what
    # is written, and `seen` is the last number of each line that it has told of, or that
    # it started after.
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
    waiter = %{pid: pid, monitor: Process.monitor(pid), answer: nil, read: nil, from: nil}
    {:reply, :ok, put_in(state.waiting[key], waiter)}
  end

  def handle_call({:await, key}, {pid, _tag} = from, state) do
    case state.waiting do
      %{^key => %{pid: ^pid, read: nil, answer: answer}} when answer != nil ->
        {:reply, answer, forget(state, key)}

      %{^key => %{pid: ^pid} = waiter} ->
        Process.send_after(self(), {:tick, key, from}, @tick)
        {:noreply, put_in(state.waiting[key], %{waiter | from: from})}

      _not_for_this_one ->
        {:reply, @nobody, state}
    end
  end

  def handle_call({:take, key}, {pid, _tag}, state) do
    case state.waiting do
      %{^key => %{pid: ^pid, read: id}} when id != nil -> {:reply, :pending, state}
      %{^key => %{pid: ^pid, answer: answer}} -> {:reply, answer || :none, forget(state, key)}
      _not_for_this_one -> {:reply, :none, state}
    end
  end

  def handle_call({:deliver, key, id, answer, kept}, _from, state) do
    kept = if kept, do: Map.put(state.kept, id, kept), else: state.kept

    waiting =
      Map.replace_lazy(state.waiting, key, &%{&1 | answer: answer, read: id})

    {:reply, :ok, from_there(%{state | kept: kept, waiting: waiting}, id)}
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
    {:noreply, rest(answer(%{state | seen: seen, kept: kept}, entry))}
  end

  # It says nothing about a read that hasn't been heard of yet.
  def handle_info({:idle, follower, line}, %{follower: follower} = state) do
    kept = left(state.kept, {line, Map.get(state.seen, line, 0)}, &Scope.idle/1)
    {:noreply, rest(%{state | kept: kept})}
  end

  def handle_info({:tick, key, from}, state) do
    case state.waiting do
      %{^key => %{from: ^from} = waiter} ->
        GenServer.reply(from, :pending)
        {:noreply, put_in(state.waiting[key], %{waiter | from: nil})}

      _answered ->
        {:noreply, state}
    end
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

  # Nothing more has to be heard if nothing is kept and nobody waits.
  defp rest(state), do: if(reads(state) == [], do: unfollow(state), else: state)

  # The outcome of a read. One that was ended has no value for anybody.
  defp answer(state, %{type: :call_finished, data: %{call_id: id, outcome: outcome}}) do
    case Enum.find(state.waiting, fn {_key, waiter} -> waiter.read == id end) do
      {key, waiter} ->
        answer = if outcome not in [:cancelled, :unknown], do: waiter.answer
        over(state, key, %{waiter | read: nil, answer: answer})

      nil ->
        state
    end
  end

  defp answer(state, _another), do: state

  # Whoever waits looks for itself before long if there is none.
  defp over(state, key, %{from: from, answer: answer}) when from != nil and answer != nil do
    GenServer.reply(from, answer)
    forget(state, key)
  end

  defp over(state, key, waiter), do: put_in(state.waiting[key], waiter)

  # Entries from the read on say what becomes of it. One that was asked for before what has
  # been heard of needs those once more.
  defp from_there(state, id) do
    if id in reads(state) and told?(state, id), do: follow(unfollow(state)), else: state
  end

  # Those of which more has to be heard.
  defp reads(%{kept: kept, waiting: waiting}) do
    unwritten = for {_key, %{read: id}} when id != nil <- waiting, do: id
    Map.keys(kept) ++ unwritten
  end

  # Whether an entry that says something about the read may have been missed.
  defp told?(%{follower: nil}, _id), do: true
  defp told?(%{seen: seen}, {line, number}), do: number <= Map.get(seen, line, number)

  # From the first of those reads of each line on, and of the other lines only what
  # comes from now on. To hear of an entry twice does no harm.
  defp follow(state) do
    seen =
      Enum.reduce(reads(state), %{}, fn {line, number}, seen ->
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

  defp forget(state, key) do
    {waiter, waiting} = Map.pop!(state.waiting, key)
    Process.demonitor(waiter.monitor, [:flush])
    %{state | waiting: waiting}
  end
end
