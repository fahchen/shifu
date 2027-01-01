defmodule Shifu.Examples.SlackBridge.Listener do
  @moduledoc """
  Turns the messages of a channel into inputs.

  A message is acknowledged once it is on the Tape, or a plugin has refused it.
  Sending it doesn't wait for that, so several may be on their way. When nobody
  knows whether one was written, it is sent again, and its ID keeps it from
  counting twice. The name in `:thread` stays valid when the process behind it restarts.

  After a few tries it is left to the chat, which sends what isn't acknowledged again.
  """

  use GenServer

  require Logger

  # Before a message that may not have been written is sent again, twice as long each
  # time. All of it is less than half a minute.
  @pause 100
  @tries 8

  @doc "Listens on `:channel` of `:slack` for the Session of `:thread`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @impl GenServer
  def init(opts) do
    # Each message that isn't acknowledged yet, with what stands for its answer and how
    # often it was sent.
    state = Map.put(opts, :waiting, %{})
    :ok = state.slack.listen(state.channel)
    {:ok, state}
  end

  # Its own posts come back as messages. Taking them as inputs would have the
  # Session talk to itself.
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

  def handle_info({:slack, message}, state), do: {:noreply, send_on(message, 1, state)}

  def handle_info({:again, message, tries}, state),
    do: {:noreply, send_on(message, tries, state)}

  def handle_info(other, state) do
    case Enum.find_value(state.waiting, &answer(other, &1)) do
      nil -> {:noreply, state}
      {reply, message, tries} -> {:noreply, answered(reply, message, tries, state)}
    end
  end

  defp send_on(message, tries, state) do
    {:ok, ref} = Shifu.push(state.thread, {:user, message.text}, id: message.id)
    put_in(state.waiting[message.id], {ref, message, tries})
  end

  defp answer(other, {_id, {ref, message, tries}}) do
    case Shifu.check_reply(other, ref) do
      {:reply, reply} -> {reply, message, tries}
      :no_reply -> nil
    end
  end

  # It stays in `waiting`, so that what the chat sends meanwhile adds nothing.
  defp answered({:error, _reason}, message, tries, state) when tries < @tries do
    pause = @pause * Integer.pow(2, tries - 1)
    Process.send_after(self(), {:again, message, tries + 1}, pause)
    state
  end

  defp answered({:error, _reason}, message, _tries, state) do
    Logger.error(
      "a message for #{inspect(state.thread)} can't be written, it is left to the chat"
    )

    drop(message, state)
  end

  defp answered(_taken_or_refused, message, _tries, state) do
    state.slack.ack(message)
    drop(message, state)
  end

  defp drop(message, state), do: update_in(state.waiting, &Map.delete(&1, message.id))
end
