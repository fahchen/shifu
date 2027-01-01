defmodule Shifu.Plugins.Secrets.Follower do
  @moduledoc false
  # Tells the keeper of `Shifu.Plugins.Secrets` what is written and which line is idle, for as long
  # as it keeps something, and ends with the Session. That has no way to stop following but the end of the process,
  # and afterwards nothing is sent for it any more.

  use GenServer

  alias Shifu.Kernel.LineName

  @doc """
  Follows the Session for the calling process: the lines in `seen` after those numbers,
  and the others from now on.
  """
  @spec start_link(Shifu.thread(), %{optional(Shifu.Entry.line()) => non_neg_integer()}) ::
          GenServer.on_start()
  def start_link(thread, seen), do: GenServer.start_link(__MODULE__, {self(), thread, seen})

  @impl GenServer
  # At once, or it could miss that the line is idle: that is only said once.
  def init({keeper, thread, seen}),
    do: {:ok, subscribe(%{keeper: keeper, thread: thread, seen: seen})}

  @impl GenServer
  def handle_info({:shifu, _id, {:entry, entry}}, state) do
    send(state.keeper, {:written, self(), entry})
    {:noreply, put_in(state.seen[entry.line], entry.number)}
  end

  def handle_info({:shifu, _id, {:notice, {:idle, line}}}, state), do: idle(state, line)
  def handle_info({:shifu, _id, {:fork, _name, {:idle, line}}}, state), do: idle(state, line)
  def handle_info(:subscribe, state), do: {:noreply, subscribe(state)}

  # Other notices, and the answer to subscribing.
  def handle_info(_other, state), do: {:noreply, state}

  defp idle(state, line) do
    send(state.keeper, {:idle, self(), line})
    {:noreply, state}
  end

  # At the main line, whichever one the keeper is of, and without waiting for the answer: it
  # may be busy with the storage.
  defp subscribe(state) do
    {session_id, _line} = LineName.line(state.thread)

    case session_id |> Shifu.thread() |> GenServer.whereis() do
      nil ->
        Process.send_after(self(), :subscribe, 10)

      thread ->
        :gen_server.send_request(thread, {:subscribe, self(), state.seen, :now})
    end

    state
  end
end
