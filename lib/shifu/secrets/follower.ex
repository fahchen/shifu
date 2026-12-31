defmodule Shifu.Secrets.Follower do
  @moduledoc false
  # Tells the keeper of `Shifu.Secrets` what is written, for as long as it keeps
  # something. A Session has no way to stop following but the end of the process,
  # and afterwards nothing is sent for it any more.

  use GenServer

  @doc """
  Follows the Session for the calling process: the lines in `seen` after those numbers,
  and the others from now on.
  """
  @spec start_link(Shifu.thread(), %{optional(Shifu.Entry.line()) => non_neg_integer()}) ::
          GenServer.on_start()
  def start_link(thread, seen), do: GenServer.start_link(__MODULE__, {self(), thread, seen})

  @impl GenServer
  def init({keeper, thread, seen}),
    do: {:ok, %{keeper: keeper, thread: thread, seen: seen}, {:continue, :subscribe}}

  @impl GenServer
  def handle_continue(:subscribe, state), do: {:noreply, subscribe(state)}

  @impl GenServer
  def handle_info({:shifu, _id, {:entry, entry}}, state) do
    send(state.keeper, {:written, self(), entry})
    {:noreply, put_in(state.seen[entry.line], entry.number)}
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
        :gen_server.send_request(thread, {:subscribe, self(), state.seen, :now})
    end

    state
  end
end
