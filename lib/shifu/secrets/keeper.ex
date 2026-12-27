defmodule Shifu.Secrets.Keeper do
  @moduledoc false
  # The process of `Shifu.Secrets`. It hands what a read got to whoever waits for
  # that very read, so that the value never is the result of a call.
  #
  # Values are inside functions everywhere in here and on the way: none shows up
  # when a state, a message or an exit reason is printed.

  use GenServer

  @typedoc "What a read got."
  @type answer :: {:ok, (-> term())} | {:error, :not_found | :unavailable | :unknown}

  # How long a caller is left waiting before it looks whether the read is still on.
  @tick 20

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "Says that the calling process waits for the read with that key."
  @spec expect(GenServer.name(), term()) :: :ok
  def expect(keeper, key), do: GenServer.call(keeper, {:expect, key})

  @doc "The answer of the read, or `:pending` if there is none yet after a while."
  @spec await(GenServer.name(), term()) :: answer() | :pending
  def await(keeper, key), do: GenServer.call(keeper, {:await, key}, :infinity)

  @doc "The answer if it is there, and stops waiting for it."
  @spec take(GenServer.name(), term()) :: answer() | :none
  def take(keeper, key), do: GenServer.call(keeper, {:take, key})

  @doc "Passes on what a read got."
  @spec deliver(GenServer.name(), term(), answer()) :: :ok
  def deliver(keeper, key, answer), do: GenServer.call(keeper, {:deliver, key, answer})

  @impl GenServer
  def init(_opts) do
    Process.flag(:sensitive, true)

    # By key: who waits, the answer and the process of the read while that goes on,
    # and the call that waits now.
    {:ok, %{waiting: %{}}}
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
        {:reply, :pending, state}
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
  def handle_call({:deliver, key, answer}, {reader, _tag}, state) do
    case state.waiting do
      %{^key => waiter} ->
        waiter = %{waiter | answer: answer, reader: Process.monitor(reader)}
        {:reply, :ok, put_in(state.waiting[key], waiter)}

      _nobody_waits ->
        {:reply, :ok, state}
    end
  end

  @impl GenServer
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

  defp forget(state, key) do
    {waiter, waiting} = Map.pop!(state.waiting, key)
    Process.demonitor(waiter.monitor, [:flush])
    %{state | waiting: waiting}
  end
end
