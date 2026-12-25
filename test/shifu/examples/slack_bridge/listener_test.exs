defmodule Shifu.Examples.SlackBridge.ListenerTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Chat
  alias Shifu.DefaultLoop
  alias Shifu.Examples.SlackBridge
  alias Shifu.FaultyTape
  alias Shifu.Toolbox

  setup context do
    channel = start_supervised!(Chat)
    test = self()

    # Answers with what was said last.
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      {:ok, %{text: "re: #{List.last(messages).content}", tools: []}}
    end

    # The post comes back as a message of the chat.
    post = fn %{"text" => text}, context ->
      send(test, {:posted, text})
      Chat.say(channel, "post #{context.call_id}", text, from_me: true)
      {:ok, nil}
    end

    agent =
      start(context,
        plugins: [{SlackBridge, channel: channel, slack: Chat}, DefaultLoop],
        toolbox: %{"model" => [run: model], "slack_post" => [run: post]},
        tools: %{"slack_post" => Toolbox}
      )

    %{agent: agent, channel: channel}
  end

  defp inputs(context),
    do: for(%{type: :input_received, data: data} <- entries(context), do: data.input_id)

  test "answers a message, and doesn't talk to itself", %{channel: channel} = context do
    :ok = Chat.say(channel, "m1", "hello")
    assert_receive {:posted, "re: hello"}
    await(fn -> Chat.open(channel) == [] end)
    await(fn -> List.last(types(context)) == :run_finished end)
    assert inputs(context) == ["m1"]
    refute_received {:posted, _text}
  end

  test "takes a message once, though it is sent again", %{channel: channel} = context do
    # On the Tape, but nobody gets to know.
    FaultyTape.break(context.faults, :append, :lost_answer)
    :ok = Chat.say(channel, "m1", "hello")
    assert_receive {:posted, "re: hello"}
    await(fn -> Chat.open(channel) == [] end)
    assert inputs(context) == ["m1"]
    refute_received {:posted, _text}
  end

  test "loses no message while the agent is gone", %{channel: channel} = context do
    for _message <- 1..2, do: FaultyTape.break(context.faults, :append, :error)
    :ok = Chat.say(channel, "m1", "hello")
    crash(context)
    await(fn -> Chat.open(channel) == [] end)
    assert inputs(context) == ["m1"]
    assert_receive {:posted, "re: hello"}
  end
end
