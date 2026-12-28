defmodule Shifu.Examples.Builds.Watcher do
  @moduledoc """
  Looks after the builds that calls of `"start_build"` have started.

  It learns of them from the Tape and keeps nothing of its own, so it may start
  over at any time. It hears of a call once its outcome is written:

    * `:ok` - the value says which build it is
    * `:cancelled` - if there is a build nevertheless, it is stopped. With
      `:branched` as its value nothing is done: only that line has left the call
    * anything else - if there is a build nevertheless, it is taken over

  The service finds those by the idempotency key of the call.

  The result is an input with the ID `{:build, build}`, so it counts once.
  """

  use GenServer

  alias Shifu.Tool.Context

  @pause 20

  @doc "Watches the builds of the Session of `:agent` at `:service`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @impl GenServer
  def init(opts) do
    # `waiting` has the results that were sent and have no answer yet.
    state = Map.merge(opts, %{next: 1, monitor: nil, starting: MapSet.new(), waiting: %{}})
    {:ok, state, {:continue, :subscribe}}
  end

  @impl GenServer
  def handle_continue(:subscribe, state), do: {:noreply, subscribe(state)}

  @impl GenServer
  def handle_info({:shifu, id, {:entry, %{position: position} = entry}}, state) do
    if position >= state.next,
      do: {:noreply, handle(entry, id, %{state | next: position + 1})},
      else: {:noreply, state}
  end

  def handle_info({:shifu, _id, {:notice, _notice}}, state), do: {:noreply, state}

  # The agent forgets who listens when it restarts.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{monitor: monitor} = state),
    do: {:noreply, subscribe(state)}

  def handle_info(:subscribe, state), do: {:noreply, subscribe(state)}

  def handle_info({:build, build, result}, state) do
    text = "Build #{build} is over: #{result}"
    {:ok, ref} = Shifu.send_input(state.agent, {:build, build}, text)
    {:noreply, put_in(state.waiting[ref], {build, result})}
  end

  def handle_info(message, state) do
    case Enum.find_value(state.waiting, &answer(message, &1)) do
      nil -> {:noreply, state}
      {ref, reply} -> {:noreply, answered(reply, ref, state)}
    end
  end

  defp answer(message, {ref, _result}) do
    case Shifu.check_reply(message, ref) do
      {:reply, reply} -> {ref, reply}
      :no_reply -> nil
    end
  end

  # One that may not have been written is sent again, under the same ID.
  defp answered(reply, ref, state) do
    {{build, result}, waiting} = Map.pop!(state.waiting, ref)

    if match?({:error, _reason}, reply),
      do: Process.send_after(self(), {:build, build, result}, @pause)

    %{state | waiting: waiting}
  end

  defp subscribe(state) do
    with pid when pid != nil <- GenServer.whereis(state.agent),
         monitor = Process.monitor(pid),
         :ok <- Shifu.subscribe(state.agent, state.next) do
      %{state | monitor: monitor}
    else
      _not_there ->
        Process.send_after(self(), :subscribe, @pause)
        state
    end
  end

  defp handle(%{type: :call_requested, data: %{tool: "start_build"}} = entry, _id, state),
    do: %{state | starting: MapSet.put(state.starting, {entry.branch, entry.number})}

  defp handle(%{type: :call_finished, data: data, branch: branch}, id, state) do
    call = {branch, data.call_id}

    if call in state.starting do
      started(data, Context.idempotency_key(id, data.call_id, branch), state.service)
      %{state | starting: MapSet.delete(state.starting, call)}
    else
      state
    end
  end

  defp handle(_entry, _id, state), do: state

  defp started(%{outcome: :denied}, _key, _service), do: :ok

  # The line has left the call, which is not to say that the build should end.
  defp started(%{outcome: :cancelled, value: :branched}, _key, _service), do: :ok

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
