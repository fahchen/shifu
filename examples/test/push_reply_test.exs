defmodule Shifu.Examples.PushReplyTest do
  @moduledoc "How the processes of the examples go by the answers of `Shifu.push/3`."

  use Shifu.SessionCase, async: true

  alias Shifu.Examples.Builds.Watcher
  alias Shifu.Examples.SlackBridge.Listener
  alias Shifu.FaultyTape

  defmodule Gate do
    @moduledoc false
    use Shifu.Scripted
  end

  # A chat that says to the test what is acknowledged.
  defmodule Slack do
    @moduledoc false
    def listen(_channel), do: :ok
    def ack(message), do: send(message.test, {:acked, message.id})
  end

  # An append that waits for the test, which says `:go_on` or `:fail`.
  defp hang_append(context) do
    test = self()

    FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
      send(test, {:held, self()})

      receive do
        :go_on -> :ok
        :fail -> raise "the storage failed"
      end
    end)
  end

  defp inputs(context),
    do: for(%{type: :input_received, data: data} <- entries(context), do: data.input_id)

  test "the watcher of builds keeps a result until it is written", context do
    session = start(context)
    :ok = Shifu.close_session(context.id)
    watcher = start_supervised!({Watcher, thread: Shifu.thread(session), service: nil})
    send(watcher, {:build, 1, "green"})
    send(watcher, :stray)
    _state = :sys.get_state(watcher)

    ^session = start(context)
    await(fn -> inputs(context) == [{:build, 1}] end)
    await(fn -> :sys.get_state(watcher).waiting == %{} end)
    send(watcher, :stray)
    assert %{waiting: waiting} = :sys.get_state(watcher)
    assert waiting == %{}
  end

  describe "the listener of a chat" do
    defp listener(session) do
      start_supervised!({Listener, thread: Shifu.thread(session), slack: Slack, channel: :dev})
    end

    defp say(listener, id, extra \\ %{}) do
      message = Map.merge(%{id: id, text: "hi", from_me: false, test: self()}, extra)
      send(listener, {:slack, message})
    end

    test "acknowledges what is written or refused, and sends the rest again", context do
      check = fn _session, entry ->
        if entry.data.input_id == "rude", do: {:deny, :rude}, else: :ok
      end

      session = start(context, plugins: [{Gate, check_entry: check}])
      listener = listener(session)
      hang_append(context)
      say(listener, "m1")
      assert_receive {:held, writer}
      # Several are on their way at once, and one that the chat sends again adds none.
      say(listener, "rude")
      say(listener, "m2")
      say(listener, "m1")
      assert %{waiting: waiting} = :sys.get_state(listener)
      assert Enum.sort(Map.keys(waiting)) == ["m1", "m2", "rude"]
      refute_received {:acked, _id}

      # What is written next hangs as well: nothing has been acknowledged by then,
      # though the first try has failed.
      hang_append(context)
      send(writer, :fail)
      assert_receive {:held, writer}
      _state = :sys.get_state(listener)
      refute_received {:acked, "m1"}
      refute_received {:acked, "m2"}

      send(writer, :go_on)
      for id <- ["m1", "m2", "rude"], do: assert_receive({:acked, ^id})
      assert Enum.sort(inputs(context)) == ["m1", "m2"]
      assert %{waiting: waiting} = :sys.get_state(listener)
      assert waiting == %{}

      # What is not an answer is nothing to it.
      send(listener, :stray)
      say(listener, "own", %{from_me: true})
      assert_receive {:acked, "own"}
    end

    test "acknowledges nothing while there is no Session", context do
      session = start(context)
      :ok = Shifu.close_session(context.id)
      listener = listener(session)
      say(listener, "m1")
      refute_receive {:acked, _id}, 250

      ^session = start(context)
      assert_receive {:acked, "m1"}, 600
      assert inputs(context) == ["m1"]
    end
  end
end
