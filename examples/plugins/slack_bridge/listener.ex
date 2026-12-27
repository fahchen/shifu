defmodule Shifu.Examples.SlackBridge.Listener do
  @moduledoc """
  Turns the messages of a channel into inputs.

  A message is acknowledged once it is on the Tape, or a plugin has refused it.
  Sending it doesn't wait for that, so several may be on their way. When nobody
  knows whether one was written, it is sent again, and its ID keeps it from
  counting twice. The name of the agent stays valid when the agent restarts.
  """

  use GenServer

  # Before a message that may not have been written is sent again.
  @pause 100

  @doc "Listens on `:channel` of `:slack` for the Session of `:agent`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @impl GenServer
  def init(opts) do
    # Each message that isn't acknowledged yet, with what stands for its answer.
    state = Map.put(opts, :waiting, %{})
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

  # The chat sends a message again until it is acknowledged. One that is on its
  # way already isn't sent a second time.
  def handle_info({:slack, %{id: id}}, %{waiting: waiting} = state)
      when is_map_key(waiting, id),
      do: {:noreply, state}

  def handle_info({:slack, message}, state), do: {:noreply, send_on(message, state)}
  def handle_info({:again, message}, state), do: {:noreply, send_on(message, state)}

  def handle_info(other, state) do
    case Enum.find_value(state.waiting, &answer(other, &1)) do
      nil -> {:noreply, state}
      {reply, message} -> {:noreply, answered(reply, message, state)}
    end
  end

  defp send_on(message, state) do
    {:ok, ref} = Shifu.send_input(state.agent, message.id, message.text)
    put_in(state.waiting[message.id], {ref, message})
  end

  defp answer(other, {_id, {ref, message}}) do
    case Shifu.check_reply(other, ref) do
      {:reply, reply} -> {reply, message}
      :no_reply -> nil
    end
  end

  # It stays in `waiting`, so that what the chat sends meanwhile adds nothing.
  defp answered({:error, _reason}, message, state) do
    Process.send_after(self(), {:again, message}, @pause)
    state
  end

  defp answered(_taken_or_refused, message, state) do
    state.slack.ack(message)
    update_in(state.waiting, &Map.delete(&1, message.id))
  end
end
