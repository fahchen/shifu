defmodule Shifu.Examples.Builds.Watcher do
  @moduledoc """
  Looks after the builds that calls of `"start_build"` have started.

  It learns of them from the Tape and keeps nothing of its own, so it may start
  over at any time. It hears of a call once its outcome is written. No entry says that of
  one that was cut off, so it asks when a Run goes on or ends. What it does depends on the
  outcome:

    * `:ok` - the value says which build it is
    * `:cancelled` - if there is a build nevertheless, it is stopped. With
      `:forked` or `:rewound` as its value nothing is done: only that line has left the call
    * anything else - if there is a build nevertheless, it is taken over

  The service finds those by the idempotency key of the call.

  The result is an input with the ID `{:build, build}`, so it counts once. If it can't be
  written after a few tries, this process crashes: its supervisor starts another one,
  which learns of all builds again, or gives up.
  """

  use GenServer

  alias Shifu.Entry
  alias Shifu.Tool.Context

  # Until the thread is there.
  @pause 20
  # Until a result that may not have been written is sent again, twice as long each time.
  # All of it is less than half a minute.
  @first_pause 100
  @tries 8

  @doc "Watches the builds of the Session of `:thread` at `:service`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @impl GenServer
  def init(opts) do
    # `seen` is the last entry of each line that it has heard of. `waiting` has the
    # results that were sent and have no answer yet.
    state = Map.merge(opts, %{seen: %{}, monitor: nil, starting: MapSet.new(), waiting: %{}})
    {:ok, state, {:continue, :subscribe}}
  end

  @impl GenServer
  def handle_continue(:subscribe, state), do: {:noreply, subscribe(state)}

  @impl GenServer
  def handle_info({:shifu, id, {:entry, entry}}, state) do
    if entry.number > Map.get(state.seen, entry.line, 0),
      do: {:noreply, handle(entry, id, put_in(state.seen[entry.line], entry.number))},
      else: {:noreply, state}
  end

  def handle_info({:shifu, _id, {:notice, _notice}}, state), do: {:noreply, state}

  # The thread forgets who listens when it restarts.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{monitor: monitor} = state),
    do: {:noreply, subscribe(state)}

  def handle_info(:subscribe, state), do: {:noreply, subscribe(state)}

  def handle_info({:build, build, result}, state),
    do: {:noreply, send_on(build, result, 1, state)}

  def handle_info({:again, build, result, tries}, state),
    do: {:noreply, send_on(build, result, tries, state)}

  def handle_info(message, state) do
    case Enum.find_value(state.waiting, &answer(message, &1)) do
      nil -> {:noreply, state}
      {ref, reply} -> answered(reply, ref, state)
    end
  end

  defp answer(message, {ref, _result}) do
    case Shifu.check_reply(message, ref) do
      {:reply, reply} -> {ref, reply}
      :no_reply -> nil
    end
  end

  defp send_on(build, result, tries, state) do
    text = "Build #{build} is over: #{result}"
    {:ok, ref} = Shifu.push(state.thread, {:ci, text}, id: {:build, build})
    put_in(state.waiting[ref], {build, result, tries})
  end

  # One that may not have been written is sent again, under the same ID.
  defp answered(reply, ref, state) do
    {{build, result, tries}, waiting} = Map.pop!(state.waiting, ref)
    state = %{state | waiting: waiting}

    case reply do
      {:error, reason} when tries == @tries ->
        {:stop, {:not_written, build, reason}, state}

      {:error, _reason} ->
        pause = @first_pause * Integer.pow(2, tries - 1)
        Process.send_after(self(), {:again, build, result, tries + 1}, pause)
        {:noreply, state}

      _written_or_refused ->
        {:noreply, state}
    end
  end

  defp subscribe(state) do
    with pid when pid != nil <- GenServer.whereis(state.thread),
         monitor = Process.monitor(pid),
         :ok <- Shifu.subscribe(state.thread, state.seen) do
      %{state | monitor: monitor}
    else
      _not_there ->
        Process.send_after(self(), :subscribe, @pause)
        state
    end
  end

  defp handle(%{type: :call_requested, data: %{tool: "start_build"}} = entry, _id, state),
    do: %{state | starting: MapSet.put(state.starting, Entry.position(entry))}

  # The line has left the call, which is not to say that the build should end. If
  # something becomes of the call, that is another entry.
  defp handle(%{type: :call_finished, data: %{outcome: :cancelled, value: left}}, _id, state)
       when left in [:forked, :rewound],
       do: state

  defp handle(%{type: :call_finished, data: %{call_id: call} = data}, id, state) do
    if call in state.starting do
      started(data, Context.idempotency_key(id, call), state.service)
      %{state | starting: MapSet.delete(state.starting, call)}
    else
      state
    end
  end

  defp handle(%{type: type, line: line}, id, state)
       when type in [:run_restarted, :run_finished] do
    over =
      for {^line, _number} = call <- state.starting,
          {:ok, {outcome, value}} <- [Shifu.call_state(state.thread, call)] do
        data = %{outcome: outcome, value: value}
        started(data, Context.idempotency_key(id, call), state.service)
        call
      end

    %{state | starting: MapSet.difference(state.starting, MapSet.new(over))}
  end

  defp handle(_entry, _id, state), do: state

  defp started(%{outcome: :denied}, _key, _service), do: :ok

  defp started(%{outcome: :ok, value: %{build: build}}, _key, {module, account}),
    do: module.watch(account, build)

  defp started(%{outcome: outcome}, key, {module, account}) do
    case {module.find(account, key), outcome} do
      {nil, _outcome} -> :ok
      {build, :cancelled} -> module.stop(account, build)
      {build, _not_clear} -> module.watch(account, build)
    end
  end
end
