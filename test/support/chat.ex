defmodule Shifu.Chat do
  @moduledoc """
  A chat service for tests. The channel is its process.

  Like the real ones it sends a message again until it is acknowledged.
  """

  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

  @doc "Has the calling process receive messages, in place of any other."
  @spec listen(pid()) :: :ok
  def listen(channel), do: GenServer.call(channel, :listen)

  @doc "Keeps a message from being sent again."
  @spec ack(map()) :: :ok
  def ack(message), do: GenServer.call(message.channel, {:ack, message.id})

  @doc "Sends a message to whoever listens."
  @spec say(pid(), String.t(), String.t(), keyword()) :: :ok
  def say(channel, id, text, opts \\ []) do
    message = %{id: id, text: text, channel: channel, from_me: Keyword.get(opts, :from_me, false)}
    GenServer.call(channel, {:say, message})
  end

  @doc "The IDs of the messages that aren't acknowledged yet."
  @spec open(pid()) :: [String.t()]
  def open(channel), do: GenServer.call(channel, :open)

  @impl GenServer
  def init(nil), do: {:ok, %{listener: nil, open: []}}

  @impl GenServer
  def handle_call(:listen, {listener, _tag}, state) do
    if state.listener == nil, do: again()
    {:reply, :ok, %{state | listener: listener}}
  end

  def handle_call({:say, message}, _from, state) do
    send(state.listener, {:slack, message})
    {:reply, :ok, %{state | open: Enum.concat(state.open, [message])}}
  end

  def handle_call({:ack, id}, _from, state),
    do: {:reply, :ok, %{state | open: Enum.reject(state.open, &(&1.id == id))}}

  def handle_call(:open, _from, state), do: {:reply, Enum.map(state.open, & &1.id), state}

  @impl GenServer
  def handle_info(:again, state) do
    for message <- state.open, do: send(state.listener, {:slack, message})
    again()
    {:noreply, state}
  end

  defp again, do: Process.send_after(self(), :again, 10)
end
