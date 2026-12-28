defmodule Shifu.Secrets.Keeper do
  @moduledoc false
  # The process of `Shifu.Secrets`. It hands what a read got to whoever waits for
  # that very read, so that the value never is the result of a call.
  #
  # It also has the value of each secret that still has to be taken out of entries,
  # for that and for nothing else. While it has one, a `Shifu.Secrets.Follower` tells
  # it what is written, so it knows when to drop it.
  #
  # Values are inside functions everywhere in here and on the way: none shows up
  # when a state, a message or an exit reason is printed.

  use GenServer

  alias Shifu.Secrets.Follower
  alias Shifu.Secrets.Scope

  @typedoc "What a read got."
  @type answer :: {:ok, (-> term())} | {:error, :not_found | :absent | :unavailable | :unknown}

  # What is said to who never said that it waits, or did to another keeper.
  @nobody :gone

  @typedoc """
  A secret that has to be taken out from now on, and the read that got it. No
  `branch` is the main line.
  """
  @type kept :: %{
          required(:id) => Shifu.Entry.call_id(),
          required(:name) => String.t(),
          required(:value) => (-> binary()),
          required(:holder) => Shifu.Entry.call_id() | nil,
          required(:background?) => boolean(),
          optional(:branch) => Shifu.Entry.branch()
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

  @doc "The answer if it is there, and stops waiting for it."
  @spec take(GenServer.name(), term()) :: answer() | :none
  def take(keeper, key), do: GenServer.call(keeper, {:take, key})

  @doc "Passes on what a read got, and first keeps what has to be taken out."
  @spec deliver(GenServer.name(), term(), answer(), kept() | nil) :: :ok
  def deliver(keeper, key, answer, kept),
    do: GenServer.call(keeper, {:deliver, key, answer, kept})

  @doc "The secrets that those reads of a line got, or all that are kept for it."
  @spec values(GenServer.name(), [Shifu.Entry.call_id()] | :all, Shifu.Entry.branch()) ::
          [{String.t(), (-> binary())}]
  def values(keeper, ids, branch \\ nil), do: GenServer.call(keeper, {:values, ids, branch})

  @impl GenServer
  def init(opts) do
    Process.flag(:sensitive, true)

    # `waiting`, by key: who waits, the answer and the process of the read while that
    # goes on, and the call that waits now. `kept`, by the read, see `key/2`.
    # `follower` tells of the Tape from `from` on. `seen` is the last number of the
    # main line that it has told of, and `seen_in` that of each branch.
    state = %{
      agent: Keyword.fetch!(opts, :agent),
      waiting: %{},
      kept: %{},
      seen: nil,
      seen_in: %{},
      from: nil,
      follower: nil
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:expect, key}, {pid, _tag}, state) do
    waiter = %{pid: pid, monitor: Process.monitor(pid), answer: nil, reader: nil, from: nil}
    {:reply, :ok, put_in(state.waiting[key], waiter)}
  end

  def handle_call({:await, key}, {pid, _tag} = from, state) do
    case state.waiting do
      %{^key => %{pid: ^pid, reader: nil, answer: answer}} when answer != nil ->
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
      %{^key => %{pid: ^pid, answer: answer}} -> {:reply, answer || :none, forget(state, key)}
      _not_for_this_one -> {:reply, :none, state}
    end
  end

  # The process of a call ends once its outcome is on the Tape, so the answer waits
  # for that.
  def handle_call({:deliver, key, answer, kept}, {reader, _tag}, state) do
    state = keep(state, kept)

    case state.waiting do
      %{^key => waiter} ->
        waiter = %{waiter | answer: answer, reader: Process.monitor(reader)}
        {:reply, :ok, put_in(state.waiting[key], waiter)}

      _nobody_waits ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:values, ids, branch}, _from, state) do
    kept =
      if ids == :all,
        do: Map.filter(state.kept, fn {_key, read} -> read[:branch] == branch end),
        else: Map.take(state.kept, Enum.map(ids, &key(branch, &1)))

    {:reply, for({_key, %{name: name, value: value}} <- kept, do: {name, value}), state}
  end

  @impl GenServer
  # Each line has numbers of its own, and reads of its own.
  def handle_info({:written, follower, entry}, %{follower: follower} = state) do
    # One that nobody has numbered has the number of its position.
    entry = %{entry | number: entry.number || entry.position}
    state = %{seen(state, entry) | kept: written(state.kept, entry)}
    if state.kept == %{}, do: {:noreply, unfollow(state)}, else: {:noreply, state}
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

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Enum.find(state.waiting, fn {_key, waiter} -> waiter.reader == monitor end) do
      {key, waiter} -> {:noreply, over(state, key, waiter, reason)}
      nil -> {:noreply, gone(state, monitor)}
    end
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

  # The numbers of two lines may be the same.
  defp key(nil, id), do: id
  defp key(branch, id), do: {branch, id}

  defp seen(state, %{branch: nil, number: number}), do: %{state | seen: number}

  defp seen(state, %{branch: branch, number: number}),
    do: put_in(state.seen_in[branch], number)

  # What an entry says about the reads of its line.
  defp written(kept, %{branch: branch} = entry) do
    {of_line, others} = Enum.split_with(kept, fn {_key, read} -> read[:branch] == branch end)
    reads = Map.new(of_line, fn {_key, read} -> {read.id, read} end)
    left = for {id, read} <- Scope.written(reads, entry), do: {key(branch, id), read}

    Map.new(Enum.concat(others, left))
  end

  # One that was ended otherwise never got its outcome written this way.
  defp over(state, key, waiter, reason) do
    answer = if reason == :normal, do: waiter.answer
    waiter = %{waiter | reader: nil, answer: answer}
    state = put_in(state.waiting[key], waiter)

    if answer != nil and waiter.from != nil do
      GenServer.reply(waiter.from, answer)
      forget(state, key)
    else
      state
    end
  end

  # Who waited.
  defp gone(state, monitor) do
    waiting = Map.reject(state.waiting, fn {_key, waiter} -> waiter.monitor == monitor end)
    %{state | waiting: waiting}
  end

  # Entries from the read on say when it can be dropped. One that was asked for
  # before what has been heard of needs those once more.
  defp keep(state, nil), do: state

  defp keep(state, %{id: id} = kept) do
    branch = kept[:branch]
    state = put_in(state.kept[key(branch, id)], kept)

    if state.follower == nil or told?(state, branch, id),
      do: follow(unfollow(state), id),
      else: state
  end

  # Whether the follower is past an entry that says something about the read.
  defp told?(state, nil, id), do: id <= state.seen

  defp told?(state, branch, id),
    do: id < state.from or id <= Map.get(state.seen_in, branch, 0)

  # A number is never above the position of its entry, so nothing is missed.
  defp follow(state, from) do
    {:ok, follower} = Follower.start_link(state.agent, from)
    %{state | follower: follower, from: from, seen: from - 1, seen_in: %{}}
  end

  defp unfollow(%{follower: nil} = state), do: state

  defp unfollow(state) do
    :ok = GenServer.stop(state.follower)
    %{state | follower: nil, from: nil, seen: nil, seen_in: %{}}
  end

  defp forget(state, key) do
    {waiter, waiting} = Map.pop!(state.waiting, key)
    Process.demonitor(waiter.monitor, [:flush])
    %{state | waiting: waiting}
  end
end
