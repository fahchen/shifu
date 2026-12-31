defmodule Shifu.SendInputTest do
  @moduledoc "`Shifu.send_input/4` returns at once, and the answer comes later."

  use Shifu.SessionCase, async: true

  alias Shifu.Examples.Builds.Watcher
  alias Shifu.Examples.SlackBridge.Listener
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Starting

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

  defp kill(part, context) do
    pid = Names.whereis({part, context.id})
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  defp ready(session), do: await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)

  # Its answer is the next message for `ref`, and there is no second one. By the
  # time the status is back, the thread has said all it had to say before.
  defp answered_once(session, ref) do
    answer = Shifu.await_reply(ref, 3_000)
    _status = Shifu.status(session)
    assert Process.info(self(), :messages) == {:messages, []}
    answer
  end

  test "returns at once while the storage hangs, and says later that it is written", context do
    session = start(context)
    hang_append(context)
    assert {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: 0)
    assert_receive {:held, writer}

    times =
      for id <- 1..21 do
        {time, {:ok, _ref}} = :timer.tc(fn -> Shifu.push(session, {:user, "hi"}, id: id) end)
        time
      end

    # The one in the middle, so that a busy machine doesn't decide it.
    assert Enum.at(Enum.sort(times), 10) < 10_000

    send(writer, :go_on)
    assert_receive message
    assert Shifu.check_reply(message, ref) == {:reply, :ok}
  end

  test "an input that a plugin refuses is answered with that", context do
    check = fn _session, _entry -> {:deny, :rude} end
    session = start(context, plugins: [{Gate, check_entry: check}])
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert answered_once(session, ref) == {:rejected, :rude}
  end

  test "without a thread there is one error, and the same input is written once", context do
    session = start(context)
    :ok = Shifu.close_session(context.id)
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert Shifu.await_reply(ref, 3_000) == {:error, {:no_reply, :noproc}}
    refute_received _second

    ^session = start(context)
    assert send_and_wait(session, "m1", "hi") == :ok
    assert inputs(context) == ["m1"]
  end

  test "a thread that crashes while it writes: one error", context do
    session = start(context)
    hang_append(context)
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert_receive {:held, line}
    send(line, :fail)
    assert {:error, _reason} = answered_once(session, ref)

    ready(session)
    hang_append(context)
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert_receive {:held, _writer}
    kill(:thread, context)
    assert {:error, {:no_reply, :killed}} = Shifu.await_reply(ref, 3_000)
    refute_received _second

    await(fn -> Names.whereis({:thread, context.id}) != nil end)
    ready(session)
    assert send_and_wait(session, "m1", "hi") == :ok
    assert inputs(context) == ["m1"]
  end

  test "a thread that crashes before it writes: one error", context do
    test = self()
    asked = :counters.new(1, [])

    check = fn _session, _entry ->
      if :counters.get(asked, 1) == 0 do
        :counters.add(asked, 1, 1)
        send(test, {:asking, self()})
        receive(do: (:never -> :ok))
      end

      :ok
    end

    session = start(context, plugins: [{Gate, check_entry: check}])
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert_receive {:asking, _pipeline}
    kill(:thread, context)
    assert answered_once(session, ref) == {:error, {:no_reply, :killed}}

    ready(session)
    assert send_and_wait(session, "m1", "hi") == :ok
    assert inputs(context) == ["m1"]
  end

  for number <- 1..5 do
    @tag :random
    test "20 inputs while the thread is killed at random, Session #{number} of 5", context do
      seed = :erlang.phash2({ExUnit.configuration()[:seed], unquote(number)})
      :rand.seed(:exsss, seed)
      session = start(context)
      # Fewer than would have the Session given up.
      kills = Enum.take_random(1..20, 2)

      refs =
        for id <- 1..20, into: %{} do
          if id in kills do
            Process.sleep(:rand.uniform(5) - 1)
            pid = await(fn -> Names.whereis({:thread, context.id}) end)
            Process.exit(pid, :kill)
          end

          {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: id)
          {ref, id}
        end

      answers = one_answer_each(refs, %{}, seed)
      await(fn -> Names.whereis({:thread, context.id}) != nil end)
      ready(session)
      assert Process.info(self(), :messages) == {:messages, []}, "seed #{seed}"

      for {id, answer} <- answers, answer != :ok do
        assert {:error, _reason} = answer, "seed #{seed}"
        assert send_and_wait(session, id, "hi") == :ok, "seed #{seed}"
      end

      assert Enum.sort(inputs(context)) == Enum.to_list(1..20), "seed #{seed}"
    end
  end

  # Takes messages until each ref has had its answer. A second one for a ref
  # would be left over, or match no other.
  defp one_answer_each(refs, answers, _seed) when map_size(refs) == 0, do: answers

  defp one_answer_each(refs, answers, seed) do
    receive do
      message ->
        matching =
          for {ref, id} <- refs, {:reply, answer} <- [Shifu.check_reply(message, ref)] do
            {ref, id, answer}
          end

        assert [{ref, id, answer}] = matching, "seed #{seed}: #{inspect(message)}"
        one_answer_each(Map.delete(refs, ref), Map.put(answers, id, answer), seed)
    after
      5_000 -> flunk("seed #{seed}: no answer for #{inspect(Map.values(refs))}")
    end
  end

  test "another message is not the answer, and is left to the caller", context do
    session = start(context)
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert Shifu.check_reply(:other, ref) == :no_reply
    assert Shifu.check_reply({make_ref(), :ok}, ref) == :no_reply
    assert answered_once(session, ref) == :ok
  end

  test "an answer that was waited for too short can be waited for again", context do
    session = start(context)
    hang_append(context)
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert_receive {:held, writer}
    assert Shifu.await_reply(ref, 10) == {:error, :timeout}

    send(writer, :go_on)
    assert answered_once(session, ref) == :ok
  end

  test "before the Session is ready it returns, and is answered once it is", context do
    plugins = [{Starting, fun: Starting.waits(self())}]

    {:ok, session} =
      Shifu.start_session(
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name(plugins)
      )

    assert_receive {:starting, child}
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
    assert %{state: :starting} = Shifu.status(session)
    assert Shifu.await_reply(ref, 0) == {:error, :timeout}

    send(child, :go_on)
    assert answered_once(session, ref) == :ok
    assert inputs(context) == ["m1"]
  end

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
      assert_receive {:held, writer}, 2_000
      _state = :sys.get_state(listener)
      refute_received {:acked, "m1"}
      refute_received {:acked, "m2"}

      send(writer, :go_on)
      for id <- ["m1", "m2", "rude"], do: assert_receive({:acked, ^id}, 2_000)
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
      assert_receive {:acked, "m1"}, 2_000
      assert inputs(context) == ["m1"]
    end
  end
end
