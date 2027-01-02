defmodule Shifu.RestartTest do
  # A Run that is cut off goes on.
  use Shifu.SessionCase, async: true

  @moduletag :capture_log

  alias Shifu.Caller
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names

  defmodule Scripted do
    use Shifu.Scripted, only: [:check_entry, :propose]
  end

  defmodule Changing do
    @moduledoc "Brings a tool that is another one once the test says so."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, opts), do: %{tools: [:persistent_term.get({__MODULE__, opts[:id]})]}
  end

  defp blocks(test, opts \\ []) do
    run = fn _args, %{call_id: id} ->
      send(test, {:runs, id, self()})
      receive(do: (result -> result))
    end

    [run: run] ++ opts
  end

  defp open(context, tools, calls, opts \\ []) do
    start(context, [plugins: [{Caller, calls: calls}], toolbox: tools] ++ opts)
  end

  defp kill_run(context) do
    {pid, _monitor} = await(fn -> :sys.get_state(thread(context)).runtime.run end)
    Process.exit(pid, :kill)
  end

  defp entry(context, type), do: for(%{type: ^type, data: data} <- entries(context), do: data)

  test "after its process broke, with the tool that nobody can tell about", context do
    session = open(context, %{"a" => blocks(self())}, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, pid}
    monitor = Process.monitor(pid)
    kill_run(context)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    await(fn -> :run_finished in types(context) end)

    assert [
             :run_started,
             :input_received,
             :call_requested,
             :call_finished,
             :run_restarted,
             :run_finished
           ] =
             types(context)

    assert [%{call_id: ^id, outcome: :unknown, value: :lost}] = entry(context, :call_finished)
    assert [%{reason: :run_crashed, kept: []}] = entry(context, :run_restarted)
    assert Shifu.call_state(session, id) == {:ok, {:unknown, :lost}}
  end

  test "says so if what looks for a call is killed, and takes only the ID of one", context do
    session = open(context, %{}, [])
    _state = rest(context)

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      Process.exit(self(), :kill)
    end)

    assert Shifu.call_state(session, {"main", 1}) == {:error, {:no_reply, :killed}}
    assert Shifu.call_state(session, {"main", 1}) == {:rejected, :not_found}
    assert_raise FunctionClauseError, fn -> Shifu.call_state(session, {"main", 0}) end

    # That it has ended is no second answer.
    await(fn -> :sys.get_state(thread(context)).runtime.passed_on == %{} end)
    refute_received {_tag, {:error, {:no_reply, _reason}}}
  end

  test "with a try that is left", context do
    session =
      open(context, %{"a" => blocks(self(), max_retries: 1, retry_delay: 1)}, [{"a", %{}, []}])

    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    kill_run(context)
    assert_receive {:runs, ^id, pid}
    assert Shifu.call_state(session, id) == {:ok, :running}
    send(pid, {:ok, "done"})
    await(fn -> :run_finished in types(context) end)
    assert [%{outcome: :ok, value: "done"}] = entry(context, :call_finished)
    assert [%{status: :completed}] = entry(context, :run_finished)
  end

  test "with the last try that is left, also after the thread broke or the Session was closed",
       context do
    tools = %{"a" => blocks(self(), max_retries: 1)}
    options = [plugins: [{Caller, calls: [{"a", %{}, []}]}], toolbox: tools]
    session = start(context, options)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    Process.exit(thread(context), :kill)
    assert_receive {:runs, ^id, _pid}
    assert [%{reason: :thread_restarted, again: [^id]}] = entry(context, :run_restarted)

    # That is no failure.
    :ok = Shifu.close_session(context.id)
    start(context, options)
    assert_receive {:runs, ^id, _pid}

    Process.exit(thread(context), :kill)
    await(fn -> :run_finished in types(context) end)
    assert outcomes(context) == [{id, :unknown, :lost}]
  end

  test "with the same calls whatever plugins the Session has later", context do
    tools = %{"a" => blocks(self(), max_retries: 1)}
    session = open(context, tools, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    kill_run(context)
    assert_receive {:runs, ^id, pid}

    # The state is computed again, without the tool. Its call goes on.
    line = thread(context)
    assert Shifu.update_plugin(session, Shifu.Toolbox, tools: %{}) == :ok
    _state = rest(context)
    assert Shifu.call_state(session, id) == {:ok, :running}
    send(pid, {:ok, "done"})
    await(fn -> :run_finished in types(context) end)
    assert outcomes(context) == [{id, :ok, "done"}]
    assert thread(context) == line
  end

  for {what, target} <- [{"a call", :call}, {"the Run", :run}] do
    @target target
    test "but not if #{what} was to stop meanwhile, and the call ends once", context do
      tools = %{"a" => blocks(self(), max_retries: 1)}
      session = open(context, tools, [{"a", %{}, []}])
      :ok = send_and_wait(session, "m1", "hi")
      assert_receive {:runs, id, _pid}

      # The stop comes after the end of the Run, and before the thread hears how the call ended.
      {run, _monitor} = :sys.get_state(thread(context)).runtime.run
      toolbox = plugin(context, Shifu.Toolbox)
      :ok = :sys.suspend(toolbox)
      Process.exit(run, :kill)
      await(fn -> :sys.get_state(thread(context)).runtime.run == {:broken, run} end)
      assert Shifu.stop(session, "s1", if(@target == :run, do: :run, else: id)) == :ok
      :ok = :sys.resume(toolbox)
      await(fn -> :run_finished in types(context) end)
      assert outcomes(context) == [{id, :cancelled, nil}]
      refute_received {:runs, _id, _pid}
    end
  end

  test "but not with a call that was to stop, if the thread breaks once that is written",
       context do
    tools = %{"a" => blocks(self(), max_retries: 1)}
    session = open(context, tools, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    _state = rest(context)
    line = thread(context)
    FaultyTape.after_group(context.faults, 1, fn -> Process.exit(line, :kill) end)

    _died = Shifu.stop(session, "s1", id)
    await(fn -> :run_finished in types(context) end)
    assert [%{reason: :thread_restarted, again: []}] = entry(context, :run_restarted)
    assert outcomes(context) == [{id, :cancelled, nil}]
    refute_received {:runs, _id, _pid}
  end

  test "after the thread broke, and nobody has written how the call ended", context do
    session = open(context, %{"a" => blocks(self())}, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    Process.exit(thread(context), :kill)
    await(fn -> :run_finished in types(context) end)

    assert [:run_started, :input_received, :call_requested, :run_restarted, :run_finished] =
             types(context)

    assert [%{reason: :thread_restarted}] = entry(context, :run_restarted)
    assert Shifu.call_state(session, id) == {:ok, {:unknown, :lost}}
    assert Shifu.call_state(session, {"main", 1}) == {:rejected, :not_found}
  end

  test "after the Session was closed, which doesn't count", context do
    tools = %{"a" => blocks(self(), max_retries: 1), "b" => blocks(self())}
    options = [plugins: [{Caller, calls: [{"a", %{}, []}, {"b", %{}, []}]}], toolbox: tools]
    session = start(context, options)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, one, _pid}
    assert_receive {:runs, other, _pid}
    :ok = Shifu.close_session(context.id)
    assert [%{call_id: lost, outcome: :unknown}] = entry(context, :call_finished)
    assert :session_closed = List.last(types(context))
    start(context, options)
    assert [again] = [one, other] -- [lost]
    assert_receive {:runs, ^again, pid}
    assert [%{reason: :session_closed}] = entry(context, :run_restarted)
    send(pid, {:ok, 1})
    await(fn -> :run_finished in types(context) end)
  end

  test "after the thread broke, also if the Session was closed before that Run", context do
    options = [plugins: [], toolbox: %{"a" => blocks(self())}, run: :stays_open]
    session = start(context, options)
    :ok = push_and_wait(session, {:call, "a", %{}}, id: "c1", background: true)
    assert_receive {:runs, _id, _pid}
    :ok = Shifu.stop(session, "s1", :run)
    await(fn -> :run_finished in types(context) end)
    :ok = Shifu.close_session(context.id)
    assert :session_closed in types(context)

    session = start(context, options)
    :ok = send_and_wait(session, "m1", "hi")
    Process.exit(thread(context), :kill)
    await(fn -> :run_restarted in types(context) end)
    assert [%{reason: :thread_restarted}] = entry(context, :run_restarted)
  end

  test "says that the line is idle, also if the thread broke as the Run was over", context do
    test = self()

    propose = fn
      %{run: nil} ->
        send(test, {:over, self()})
        receive(do: (:go_on -> :pass))

      _session ->
        :pass
    end

    session = start(context, plugins: [{Scripted, propose: propose, timeout: :infinity}])
    assert_receive {:over, plugin}
    send(plugin, :go_on)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:over, _plugin}
    assert List.last(types(context)) == :run_finished
    line = thread(context)
    Process.exit(line, :kill)
    assert_receive {:over, plugin}
    await(fn -> thread(context) not in [nil, line] end)
    :ok = Shifu.subscribe(session)
    send(plugin, :go_on)
    assert_receive {:shifu, _id, {:notice, {:idle, "main"}}}
  end

  test "no more than so often in a row", context do
    session =
      open(context, %{"a" => blocks(self(), max_retries: 9)}, [{"a", %{}, []}],
        max_run_restarts: 2
      )

    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    kill_run(context)
    assert_receive {:runs, ^id, _pid}
    Process.exit(thread(context), :kill)
    assert_receive {:runs, ^id, _pid}
    kill_run(context)
    await(fn -> :run_finished in types(context) end)
    assert [%{status: :crashed, reason: :run_crashed}] = entry(context, :run_finished)
    assert outcomes(context) == [{id, :unknown, :lost}]
    assert length(entry(context, :run_restarted)) == 2
    assert Shifu.status(session).run == nil
    assert Names.whereis({:thread, context.id})
  end

  test "as often as the application wants, before the Session is given up", context do
    session = start(context, run: :stays_open, max_run_restarts: 12)
    :ok = send_and_wait(session, "m1", "hi")

    for count <- 1..12 do
      Process.exit(thread(context), :kill)
      await(fn -> length(entry(context, :run_restarted)) == count end)
    end

    Process.exit(thread(context), :kill)
    await(fn -> :run_finished in types(context) end)
    assert [%{status: :crashed, reason: :thread_restarted}] = entry(context, :run_finished)
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)
  end

  test "with a tool that is gone, or is run again only now", context do
    tools = %{"a" => blocks(self(), max_retries: 1), "b" => blocks(self())}
    options = [plugins: [{Caller, calls: [{"a", %{}, []}, {"b", %{}, []}]}], snapshot_every: 1]
    session = start(context, [toolbox: tools] ++ options)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, _id, _pid}
    assert_receive {:runs, _id, _pid}
    die_all(context)

    start(context, [toolbox: %{"b" => blocks(self(), resend: true)}] ++ options)
    assert_receive {:runs, again, pid}
    send(pid, {:ok, 1})
    await(fn -> List.last(types(context)) == :run_finished end)
    assert {_gone, :unknown, :lost} = List.first(outcomes(context))
    assert [%{call_id: ^again, outcome: :ok}] = entry(context, :call_finished)
  end

  test "but not with a call whose Session is no longer read, though it could run again now",
       context do
    tool = struct!(Shifu.Tool, [name: "c", input_schema: %{}] ++ blocks(self()))
    key = {Changing, context.id}
    :persistent_term.put(key, tool)
    on_exit(fn -> :persistent_term.erase(key) end)
    plugins = [{Changing, id: context.id}, {Caller, calls: [{"c", %{}, []}]}]
    options = [plugins: plugins, snapshot_every: 1]
    session = start(context, options)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    :ok = Shifu.append(session, "n1", Shifu.Entry.custom_recorded("note", nil))
    _state = rest(context)
    die_all(context)

    :persistent_term.put(key, %{tool | resend: true})
    start(context, options)
    await(fn -> List.last(types(context)) == :run_finished end)
    assert [%{call_id: ^id, outcome: :unknown, value: :lost}] = entry(context, :call_finished)
    refute_received {:runs, _id, _pid}
  end

  test "and a call that has just moved to the background runs again there", context do
    test = self()

    check = fn
      _session, %{type: :call_deferred} ->
        send(test, {:moving, self()})
        receive(do: (:go_on -> :ok))

      _session, _entry ->
        :ok
    end

    plugins = [{Caller, calls: [{"a", %{}, []}]}, {Scripted, check_entry: check}]
    tools = %{"a" => blocks(self(), max_retries: 1)}
    session = start(context, plugins: plugins, toolbox: tools)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    moved = Task.async(fn -> Shifu.background(session, id) end)
    assert_receive {:moving, checker}

    # The answer is there before the end of the Run, and that before the thread looks at it.
    {run, _monitor} = :sys.get_state(thread(context)).runtime.run
    line = thread(context)
    :ok = :sys.suspend(line)
    send(checker, :go_on)
    await_mail(line, 1)
    Process.exit(run, :kill)
    await_mail(line, 3)
    :ok = :sys.resume(line)
    assert Task.await(moved) == :ok
    assert_receive {:runs, ^id, _pid}
    assert Shifu.call_state(session, id) == {:ok, :running}

    await(fn ->
      match?(%{run: nil, calls: %{^id => %{mode: :background}}}, Shifu.status(session))
    end)
  end

  test "after something else had the thread end", context do
    session = open(context, %{"a" => blocks(self())}, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, _id, _pid}
    line = thread(context)
    Process.exit(line, :odd)
    await(fn -> thread(context) not in [nil, line] end)
    await(fn -> :run_finished in types(context) end)
    assert [%{reason: :thread_restarted}] = entry(context, :run_restarted)
  end

  test "the state of a call stays what it was after a rewind", context do
    session = start(context, toolbox: %{"b" => [run: fn _args, _context -> {:ok, 1} end]})
    :ok = push_and_wait(session, {:call, "b", %{}}, id: "c1")
    await(fn -> :run_finished in types(context) end)
    [{id, :ok, 1}] = outcomes(context)
    await(fn -> Shifu.status(session).run == nil end)
    assert Shifu.rewind(session, "r1", {"main", 0}) == :ok
    assert Shifu.call_state(session, id) == {:ok, {:ok, 1}}
  end

  test "a call is as it is on its own line, whatever a fork makes of it", context do
    session = open(context, %{"a" => blocks(self())}, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, pid}
    :ok = fork_and_wait(session, "go", id: "f1", from: id)
    cancelled? = &match?(%{type: :call_finished, data: %{call_id: ^id, value: :forked}}, &1)
    await(fn -> Enum.any?(all_entries(context), cancelled?) end)
    assert Shifu.call_state(session, id) == {:ok, :running}
    send(pid, {:ok, 1})
    await(fn -> outcomes(context) != [] end)
    assert Shifu.call_state(session, id) == {:ok, {:ok, 1}}
  end

  test "needs a number that makes sense", context do
    for max <- [-1, :infinity, "1"] do
      options = [id: context.id, tape: context.storage, plugins: [], max_run_restarts: max]

      assert Shifu.start_session(options) == {:error, {:invalid_option, :max_run_restarts}}
    end
  end

  test "doesn't say again that the line is idle, once it was closed and is opened", context do
    test = self()

    # Once the test says so, or the line would be idle before anybody follows it.
    propose = fn _session ->
      send(test, {:asked, self()})
      receive(do: (:go_on -> :pass))
    end

    options = [plugins: [{Scripted, propose: fn _session -> :pass end}]]
    session = start(context, options)
    :ok = send_and_wait(session, "m1", "hi")
    await_idle(context)
    :ok = Shifu.close_session(session)

    session = start(context, plugins: [{Scripted, propose: propose, timeout: :infinity}])
    assert_receive {:asked, plugin}
    :ok = Shifu.subscribe(session)
    send(plugin, :go_on)
    await_idle(context)
    refute_received {:shifu, _id, {:notice, {:idle, "main"}}}

    {:ok, ref} = Shifu.push(session, {:user, "again"}, id: "m2")
    assert Shifu.await_reply(ref, 3_000) == :ok
    assert List.last(entry(context, :run_started)).fresh
    refute_received {:shifu, _id, {:notice, {:idle, "main"}}}
    assert_receive {:asked, plugin}
    send(plugin, :go_on)
    assert_receive {:asked, plugin}
    send(plugin, :go_on)
    assert_receive {:shifu, _id, {:notice, {:idle, "main"}}}
    assert List.last(types(context)) == :run_finished
  end

  # As if the node went down: nobody writes anything.
  defp die_all(context) do
    tree = Names.whereis({:session, context.id})
    monitor = Process.monitor(tree)
    Process.exit(thread(context), :kill)
    Process.exit(tree, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tree, _reason}
    await(fn -> thread(context) == nil end)
  end
end
