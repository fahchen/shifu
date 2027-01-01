defmodule Shifu.Examples.SlackBridge.ListenerTest do
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Chat
  alias Shifu.Examples.SlackBridge
  alias Shifu.FaultyTape
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Tool.Context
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
      Chat.say(channel, "post #{Context.idempotency_key(context)}", text, from_me: true)
      {:ok, nil}
    end

    session =
      start(context,
        plugins: [{SlackBridge, channel: channel, slack: Chat}, DefaultLoop],
        toolbox: %{"model" => [run: model], "slack_post" => [run: post]},
        tools: %{"slack_post" => Toolbox}
      )

    %{session: session, channel: channel}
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

  test "loses no message while the thread is gone", %{channel: channel} = context do
    for _message <- 1..2, do: FaultyTape.break(context.faults, :append, :error)
    :ok = Chat.say(channel, "m1", "hello")
    crash(context)
    await(fn -> Chat.open(channel) == [] end)
    assert inputs(context) == ["m1"]
    assert_receive {:posted, "re: hello"}
  end

  test "leaves a message to the chat after a few tries", %{channel: channel} = context do
    listener =
      {SlackBridge.Listener, thread: Shifu.thread("nobody"), slack: Chat, channel: channel}

    pid = start_supervised!(listener)

    log =
      capture_log(fn ->
        :ok = Chat.say(channel, "m1", "hello")
        await(fn -> :sys.get_state(pid).waiting != %{} end)
        # The chat goes on to send it, so this is the last try each time.
        assert Chat.open(channel) == ["m1"]
        message = %{id: "m2", text: "hi", channel: channel, from_me: false}
        send(pid, {:again, message, 8})
        await(fn -> not is_map_key(:sys.get_state(pid).waiting, "m2") end)
      end)

    assert log =~ "is left to the chat"
    assert inputs(context) == []
  end
end
