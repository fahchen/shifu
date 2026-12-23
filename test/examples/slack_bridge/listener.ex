defmodule Shifu.Examples.SlackBridge.Listener do
  @moduledoc """
  Turns the messages of a channel into inputs.

  A message is acknowledged once it is on the Tape. Until then the chat sends it
  again, and its ID keeps it from counting twice. The name of the agent stays
  valid when the agent restarts.
  """

  use GenServer

  @doc "Listens on `:channel` of `:slack` for the Session of `:agent`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @impl GenServer
  def init(state) do
    :ok = state.slack.listen(state.channel)
    {:ok, state}
  end

  # Its own posts come back as messages. Taking them as inputs would have the
  # agent talk to itself.
  @impl GenServer
  def handle_info({:slack, %{from_me: true} = message}, state) do
    state.slack.ack(message)
    {:noreply, state}
  end

  def handle_info({:slack, message}, state) do
    case Shifu.send_input(state.agent, message.id, message.text) do
      {:error, _reason} -> :sent_again
      _taken_or_refused -> state.slack.ack(message)
    end

    {:noreply, state}
  end
end
