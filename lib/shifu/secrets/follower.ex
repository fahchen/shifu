defmodule Shifu.Secrets.Follower do
  @moduledoc false
  # Tells the keeper of `Shifu.Secrets` what is written, for as long as it keeps
  # something. A Session has no way to stop following but the end of the process,
  # and afterwards nothing is sent for it any more.

  use GenServer

  @doc "Follows the Session from that position on, for the calling process."
  @spec start_link(Shifu.thread(), Shifu.Entry.position()) :: GenServer.on_start()
  def start_link(thread, from), do: GenServer.start_link(__MODULE__, {self(), thread, from})

  @impl GenServer
  def init({keeper, thread, from}),
    do: {:ok, %{keeper: keeper, thread: thread, from: from}, {:continue, :subscribe}}

  @impl GenServer
  def handle_continue(:subscribe, state), do: {:noreply, subscribe(state)}

  @impl GenServer
  def handle_info({:shifu, _id, {:entry, entry}}, state) do
    send(state.keeper, {:written, self(), entry})
    {:noreply, %{state | from: entry.position + 1}}
  end

  def handle_info(:subscribe, state), do: {:noreply, subscribe(state)}

  # The next one knows nothing of who followed the last.
  def handle_info({:DOWN, _monitor, :process, _pid, _reason}, state),
    do: {:noreply, subscribe(state)}

  # Notices, and the answer to subscribing.
  def handle_info(_other, state), do: {:noreply, state}

  # Without waiting for the answer: the agent may be busy with the storage.
  defp subscribe(state) do
    case GenServer.whereis(state.thread) do
      nil ->
        Process.send_after(self(), :subscribe, 10)

      thread ->
        Process.monitor(thread)
        :gen_server.send_request(thread, {:subscribe, self(), state.from})
    end

    state
  end
end
