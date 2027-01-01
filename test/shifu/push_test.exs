defmodule Shifu.PushTest do
  # What comes from outside waits for the next Run, and what comes from inside doesn't.
  use Shifu.SessionCase, async: true

  @moduletag :capture_log

  alias Shifu.Caller
  alias Shifu.FaultyTape

  defmodule Guard do
    use Shifu.Scripted, only: [:check_entry, :propose]
  end

  defp blocks(test) do
    [
      run: fn _args, %{call_id: id} ->
        send(test, {:runs, id, self()})
        receive(do: (result -> result))
      end
    ]
  end

  defp entry(context, type), do: for(%{type: ^type, data: data} <- entries(context), do: data)

  defp busy(context, tools \\ %{}) do
    tools = Map.put(tools, "a", blocks(self()))
    session = start(context, plugins: [{Caller, calls: [{"a", %{}, []}]}], toolbox: tools)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, _id, pid}
    {session, pid}
  end

  test "waits for the next Run, which takes all of it in its order", context do
    {session, tool} = busy(context, %{"echo" => [run: fn _args, _context -> {:ok, 1} end]})
    {:ok, two} = Shifu.push(session, {:user, "two"}, id: "m2")
    {:ok, again} = Shifu.push(session, {:user, "two"}, id: "m2")
    {:ok, three} = Shifu.push(session, {:call, "echo", %{}})
    {:ok, four} = Shifu.push(session, {:sensor, %{t: 62}})
    assert Shifu.await_reply(two, 20) == {:error, :timeout}
    assert %{queue: 3} = Shifu.status(session)
    send(tool, {:ok, 1})
    for ref <- [two, again, three, four], do: assert(Shifu.await_reply(ref, 3_000) == :ok)

    assert [_one, %{content: "two", source: "user"}, %{content: %{t: 62}, source: "sensor"}] =
             entry(context, :input_received)

    assert [%{kind: :model}, %{kind: :model}] = entry(context, :run_started)
  end

  test "begins right after a stop", context do
    {session, _tool} = busy(context)
    {:ok, two} = Shifu.push(session, {:user, "two"}, id: "m2")
    :ok = Shifu.stop(session, "s1", :run)
    assert Shifu.await_reply(two) == :ok
    assert [%{status: :cancelled} | _earlier] = entry(context, :run_finished)
  end

  test "is lost with the line, and whoever sent it hears that", context do
    {session, _tool} = busy(context)
    {:ok, two} = Shifu.push(session, {:user, "two"})
    Process.exit(thread(context), :kill)
    assert {:error, {:no_reply, _killed}} = Shifu.await_reply(two)
  end

  test "sent again while the Tape is read, it is there if it was written before", context do
    session = start(context, run: :stays_open)
    :ok = send_and_wait(session, "m1", "hi")
    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reading, self()})
      receive(do: (:go_on -> :ok))
    end)

    Process.exit(thread(context), :kill)
    assert_receive {:reading, reader}
    {:ok, again} = Shifu.push(session, {:user, "hi"}, id: "m1")
    {:ok, two} = Shifu.push(session, {:user, "two"}, id: "m2")
    assert Shifu.await_reply(again, 20) == {:error, :timeout}
    send(reader, :go_on)

    # The Run goes on, so what is new waits.
    assert Shifu.await_reply(again, 1_000) == :ok
    assert %{queue: 1, run: %{}} = Shifu.status(session)
    assert Shifu.await_reply(two, 0) == {:error, :timeout}
  end

  test "is written once if the open Run has taken the same by then", context do
    {session, tool} = busy(context)
    {:ok, ref} = Shifu.push(session, {:user, "two"}, id: "m2")
    await(fn -> in_queue(context) == 1 end)
    :ok = say_inside(session, "m2", "two")
    send(tool, {:ok, 1})
    assert Shifu.await_reply(ref, 3_000) == :ok
    assert [_one, %{content: "two"}] = entry(context, :input_received)
  end

  test "from inside of a tool nothing waits for the Run", context do
    test = self()

    outer = fn _args, context ->
      {:ok, {:ok, 2}} = Shifu.Tool.call(context, "inner", %{})
      {:rejected, _reason} = Shifu.Tool.call(context, "none", %{})
      send(test, :through)
      {:ok, 3}
    end

    tools = %{"outer" => [run: outer], "inner" => [run: fn _args, _context -> {:ok, 2} end]}
    session = start(context, toolbox: tools)

    for background <- [false, true] do
      :ok = push_and_wait(session, {:call, "outer", %{}}, id: background, background: background)
      assert_receive :through
      await(fn -> match?(%{run: nil, calls: calls} when calls == %{}, Shifu.status(session)) end)
    end

    assert [_outer, %{source: {:call, _id}, background: false}, _other, %{background: true}] =
             entry(context, :call_requested)

    assert {:ok, {:ok, 2}} = Shifu.Plugin.call_now(Shifu.thread(context.id), "inner", %{})
  end

  test "what a call has asked for from inside is stopped with it, and moves with it", context do
    test = self()
    outer = fn _args, context -> {:ok, inspect(Shifu.Tool.call(context, "a", %{}))} end
    session = start(context, toolbox: %{"outer" => [run: outer], "a" => blocks(test)})
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:runs, inner, _pid}
    [outer] = Map.keys(Shifu.status(session).calls) -- [inner]
    :ok = Shifu.background(session, outer)
    await(fn -> Shifu.status(session).run == nil end)
    :ok = Shifu.stop(session, "s1", outer)
    await(fn -> Shifu.status(session).calls == %{} end)
    assert [%{outcome: :cancelled}, %{outcome: :cancelled}] = entry(context, :call_finished)
  end

  test "what a call has asked for from inside also moves with it if a plugin moves it", context do
    outer = fn _args, context -> {:ok, inspect(Shifu.Tool.call(context, "a", %{}))} end

    # Once the inner one is there.
    propose = fn %{calls: calls} ->
      case Enum.find(calls, &match?({_id, %{source: {:call, _outer}, mode: :foreground}}, &1)) do
        {_id, %{source: {:call, outer}}} -> {:ok, [Shifu.Plugin.defer(outer)]}
        nil -> :pass
      end
    end

    tools = %{"outer" => [run: outer], "a" => blocks(self())}
    session = start(context, plugins: [{Guard, propose: propose}], toolbox: tools)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:runs, inner, _pid}
    await(fn -> Shifu.status(session).run == nil end)
    assert %{calls: %{^inner => %{mode: :background}}} = Shifu.status(session)
    assert length(entry(context, :call_deferred)) == 2
  end

  test "what a call has asked for from inside is stopped once that is over", context do
    outer = fn _args, context -> Shifu.Tool.call(context, "a", %{}) end
    tools = %{"outer" => [run: outer, timeout: 200], "a" => blocks(self())}
    session = start(context, toolbox: tools)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:runs, inner, pid}
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    await(fn -> Shifu.status(session).run == nil end)
    assert [{_outer, :error, :timeout}, {^inner, :cancelled, nil}] = outcomes(context)
  end

  test "what a try has asked for from inside is stopped before the next one", context do
    outer = fn _args, context -> Shifu.Tool.call(context, "a", %{}) end
    limits = [timeout: 200, max_retries: 1, retry_delay: 60_000]
    tools = %{"outer" => [run: outer] ++ limits, "a" => blocks(self())}
    session = start(context, toolbox: tools)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:runs, inner, _pid}
    await(fn -> outcomes(context) == [{inner, :cancelled, nil}] end)
    assert map_size(Shifu.status(session).calls) == 1
  end

  test "what a try has asked for from inside isn't written once that is over", context do
    test = self()
    outer = fn _args, context -> Shifu.Tool.call(context, "a", %{}) end
    limits = [timeout: 200, max_retries: 1, retry_delay: 60_000]
    tools = %{"outer" => [run: outer] ++ limits, "a" => blocks(test)}

    # It is asked about the inner one until the test says so, which it never does.
    check = fn
      _session, %{type: :call_requested, data: %{tool: "a"}} ->
        send(test, :asked)
        Process.sleep(:infinity)

      _session, _entry ->
        :ok
    end

    plugins = [{Guard, check_entry: check, timeout: :infinity}]
    session = start(context, plugins: plugins, toolbox: tools)
    :ok = Shifu.subscribe(session)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive :asked
    assert_receive {:shifu, _id, {:notice, {:retrying, outer, :timeout}}}
    _state = rest(context)
    assert Map.keys(Shifu.status(session).calls) == [outer]
  end

  test "what a call has asked for from inside doesn't outlive a crash of the Run", context do
    test = self()

    outer = fn _args, context ->
      send(test, {:outer, self()})
      Shifu.Tool.call(context, "a", %{})
    end

    tools = %{"outer" => [run: outer, max_retries: 1], "a" => blocks(test)}
    session = start(context, toolbox: tools)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:outer, _pid}
    assert_receive {:runs, inner, _pid}
    {run, _monitor} = :sys.get_state(thread(context)).runtime.run
    Process.exit(run, :kill)
    assert_receive {:outer, _pid}
    assert_receive {:runs, another, pid}
    assert another != inner
    send(pid, {:ok, 1})
    await(fn -> Shifu.status(session).run == nil end)

    assert [{^inner, :unknown, :lost}, {^another, :ok, _inner}, {_outer, :ok, _result}] =
             outcomes(context)
  end

  test "what is in the background is stopped, too, if who asked for it runs again", context do
    test = self()

    outer = fn _args, context ->
      send(test, {:outer, self()})
      Shifu.Tool.call(context, "a", %{})
    end

    tools = %{"outer" => [run: outer, max_retries: 1], "a" => blocks(test)}
    session = start(context, toolbox: tools)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:runs, inner, pid}
    :ok = Shifu.background(session, inner)
    monitor = Process.monitor(pid)
    {run, _monitor} = :sys.get_state(thread(context)).runtime.run
    Process.exit(run, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert_receive {:runs, another, pid} when another != inner
    send(pid, {:ok, 1})
    await(fn -> Shifu.status(session).run == nil end)

    assert [{^inner, :cancelled, nil}, {^another, :ok, 1}, {_outer, :ok, {:ok, 1}}] =
             outcomes(context)
  end

  test "a call only moves with all it has asked for from inside", context do
    outer = fn _args, context -> {:ok, inspect(Shifu.Tool.call(context, "a", %{}))} end
    tools = %{"outer" => [run: outer], "a" => blocks(self())}

    check = fn session, entry ->
      with %{type: :call_deferred, data: %{call_id: id}} <- entry,
           "a" <- session.calls[id].tool do
        {:deny, "not that one"}
      else
        _other -> :ok
      end
    end

    session = start(context, plugins: [{Guard, check_entry: check}], toolbox: tools)
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:runs, inner, _pid}
    [outer] = Map.keys(Shifu.status(session).calls) -- [inner]
    assert Shifu.background(session, outer) == {:rejected, "not that one"}
    refute :call_deferred in types(context)
  end

  test "a call from inside that can't be written is an error for whoever asked", context do
    test = self()

    outer = fn _args, tool_context ->
      FaultyTape.break(context.faults, :append, :error)
      send(test, {:inner, Shifu.Tool.call(tool_context, "a", %{})})
      :ok
    end

    session = start(context, toolbox: %{"outer" => [run: outer], "a" => blocks(test)})
    :ok = push_and_wait(session, {:call, "outer", %{}}, id: "c1")
    assert_receive {:inner, {:error, _reason}}
    refute_received {:runs, _id, _pid}
  end
end
