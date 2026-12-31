defmodule Shifu.LineTest do
  @moduledoc "The branch holds the line, the agent orders what is written."

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Index
  alias Shifu.Kernel.LinePlugins
  alias Shifu.Kernel.Names
  alias Shifu.Starting
  alias Shifu.Tape

  defmodule Gate do
    @moduledoc false
    use Shifu.Scripted
  end

  defp named(part, context), do: Names.whereis({part, context.id})

  defp next(part, context, old),
    do: await(fn -> named(part, context) not in [nil, old] && named(part, context) end)

  defp kill(part, context) do
    pid = named(part, context)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
    pid
  end

  defp ready(session), do: await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)

  # A tool that runs until the test ends it.
  defp waits(test) do
    fn _args, _context ->
      send(test, {:running, self()})
      receive(do: ({:return, result} -> result))
    end
  end

  defp running(context, opts \\ []) do
    plugins = [{Caller, calls: [{"a", %{}, []}]}] ++ Keyword.get(opts, :plugins, [])
    session = start(context, plugins: plugins, toolbox: %{"a" => [run: waits(self())]})
    :ok = send_and_wait(session, "m1", "go")
    assert_receive {:running, tool}
    {session, tool}
  end

  # A plugin that hangs on the first of the entries the function picks.
  defp hangs_once(picks) do
    test = self()
    count = :counters.new(1, [])

    check = fn _session, entry ->
      if picks.(entry) and :counters.get(count, 1) == 0 do
        :counters.add(count, 1, 1)
        send(test, {:asking, self()})
        receive(do: (:go_on -> :ok))
      else
        :ok
      end
    end

    {Gate, check_entry: check}
  end

  # A storage call that waits for the test, which says `:go_on` or `:fail`.
  defp held(test) do
    send(test, {:held, self()})

    receive do
      :go_on -> :ok
      :fail -> raise "the storage failed"
    end
  end

  defp hang(context, callback) do
    test = self()

    fun =
      case callback do
        :append -> fn _id, _line, _at, _entries, _opts -> held(test) end
        :read -> fn _id, _seen, _opts -> held(test) end
      end

    FaultyTape.break(context.faults, callback, fun)
  end

  defp finished(context) do
    for %{type: :call_finished, data: data} <- entries(context), do: {data.call_id, data.outcome}
  end

  # Of the children of a supervisor, in the order they start.
  defp ids(context, part) do
    children = Supervisor.which_children(named(part, context))
    Enum.reduce(children, [], fn {id, _pid, _type, _modules}, ids -> [id | ids] end)
  end

  test "the tree of a Session", context do
    _session = start(context)

    assert ids(context, :session) ==
             [Shifu.Kernel.Agent, Shifu.Kernel.TapeWriter, Shifu.Kernel.BranchSupervisor]

    assert ids(context, :branch_supervisor) ==
             [
               Shifu.Kernel.Branch,
               :entry_pipelines,
               Shifu.Kernel.Plugins,
               :tool_runners,
               :branches
             ]
  end

  test "a branch that is killed leaves the rest, and the result is written once", context do
    processes = {Starting, fun: fn -> Agent.start_link(fn -> nil end) end}
    {session, tool} = running(context, plugins: [processes])
    agent_pid = pid(context)

    [{_id, child, _type, _modules}] =
      Supervisor.which_children(Names.via({:plugin_children, context.id, Starting}))

    crash_branch(context)

    assert pid(context) == agent_pid
    assert Process.alive?(tool)
    assert Process.alive?(child)
    send(tool, {:return, {:ok, 1}})
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 3}, :ok}]
    refute_received {:running, _again}
    # The Run this opens calls the tool too, so nothing is refuted after it.
    assert send_and_wait(session, "m2", "again") == :ok
  end

  test "a branch killed right after it has handed over a group loses no call", context do
    test = self()
    session = start(context, toolbox: %{"a" => [run: waits(test)]})

    FaultyTape.after_group(context.faults, 1, fn ->
      Process.exit(named(:branch, context), :kill)
    end)

    # `:restarted` if the next branch is there before the news of the end of this one.
    assert {:error, reason} = Shifu.call(session, "a", %{}, id: "c1")
    assert reason in [:killed, :restarted]
    await(fn -> finished(context) == [{{"main", 2}, :unknown}] end)
    ready(session)
    assert Shifu.call(session, "a", %{}, id: "c1") == :ok
    assert [:call_requested, :call_finished | _run] = types(context)
    refute_received {:running, _pid}
  end

  test "a sender hears of a branch that is killed while it handles the input", context do
    session = start(context, plugins: [hangs_once(fn _entry -> true end)])
    input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
    assert_receive {:asking, _pipeline}
    kill(:branch, context)

    assert {:error, reason} = Task.await(input, 1_000)
    assert reason in [:killed, :restarted]
    ready(session)
    assert send_and_wait(session, "m1", "hi") == :ok
  end

  test "an agent that is killed: tools run on, and no entry is missed", context do
    {session, tool} = running(context)
    :ok = Shifu.subscribe(session)
    assert_receive {:shifu, _id, {:entry, %Entry{number: 3}}}
    branch_pid = branch(context)

    crash(context)

    assert branch(context) == branch_pid
    assert Process.alive?(tool)
    assert Shifu.subscribe(session, %{"main" => 3}) == :ok
    send(tool, {:return, {:ok, 1}})
    assert_receive {:shifu, _id, {:entry, %Entry{number: 4, type: :call_finished}}}
    assert_receive {:shifu, _id, {:entry, %Entry{number: 5, type: :run_finished}}}
    refute_received {:running, _again}
  end

  test "a stop while the next step is computed: it isn't written, the stop is", context do
    proposes = fn state ->
      if state.run && !state.run.stopped_at,
        do: {:ok, [Shifu.Plugin.custom("next", nil)]},
        else: :pass
    end

    {Gate, check} = hangs_once(&(&1.type == :custom_recorded))
    session = start(context, plugins: [{Gate, [propose: proposes] ++ check}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:asking, _pipeline}
    assert Shifu.stop(session, "s1", :run) == :ok
    await(fn -> :run_finished in types(context) end)
    assert types(context) == [:input_received, :stop_requested, :run_finished]
  end

  test "a branch that keeps breaking: the line starts again, then the Session ends", context do
    {session, tool} = running(context)
    supervisor = named(:session, context)
    line = named(:branch_supervisor, context)
    agent_pid = pid(context)
    tool_monitor = Process.monitor(tool)

    for _time <- 1..3 do
      old = kill(:branch, context)
      next(:branch, context, old)
    end

    kill(:branch, context)
    assert_receive {:DOWN, ^tool_monitor, :process, ^tool, :shutdown}
    next(:branch_supervisor, context, line)
    await(fn -> finished(context) == [{{"main", 3}, :unknown}] end)
    assert [:lost] = for(%{type: :call_finished, data: data} <- entries(context), do: data.value)
    assert named(:session, context) == supervisor
    assert pid(context) == agent_pid
    ready(session)

    monitor = Process.monitor(supervisor)
    keep_killing(context, monitor)
  end

  defp keep_killing(context, monitor, left \\ 2_000)
  defp keep_killing(_context, _monitor, 0), do: flunk("the Session never shut down")

  defp keep_killing(context, monitor, left) do
    receive do
      {:DOWN, ^monitor, :process, _pid, reason} -> assert reason == :shutdown
    after
      0 ->
        with pid when pid != nil <- named(:branch, context), do: Process.exit(pid, :kill)
        Process.sleep(1)
        keep_killing(context, monitor, left - 1)
    end
  end

  test "no output of a call comes after its outcome", context do
    test = self()

    run = fn _args, context ->
      send(test, {:emit, context.emit})
      {:ok, 1}
    end

    session = start(context, toolbox: %{"a" => [run: run]})
    :ok = Shifu.subscribe(session)
    :ok = Shifu.call(session, "a", %{}, id: "c1")
    assert_receive {:emit, emit}
    assert_receive {:shifu, _id, {:entry, %Entry{type: :call_finished}}}
    :ok = emit.("late")
    refute_received {:shifu, _id, {:notice, {:output, _call_id, _chunk}}}
  end

  test "a group computed before the Tape had more is computed again", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    write_elsewhere(context)

    assert send_and_wait(session, "m2", "hi") == :ok

    assert [%{number: 2}, %{number: 3}, %{number: 4, data: %{input_id: "m2"}}] =
             entries(context)
  end

  test "what nobody sent is computed again, too", context do
    proposes = fn state ->
      if state.run, do: {:ok, [Entry.run_finished(:done)]}, else: :pass
    end

    {Gate, check} = hangs_once(&(&1.type == :run_finished))
    session = start(context, plugins: [{Gate, [propose: proposes] ++ check}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:asking, pipeline}
    write_elsewhere(context)
    send(pipeline, :go_on)

    await(fn -> types(context) == [:input_received, :custom_recorded, :run_finished] end)
  end

  # A group that the agent has written and the branch doesn't know of.
  defp write_elsewhere(context) do
    %{number: last} = List.last(entries(context))
    elsewhere = Entry.custom_recorded("elsewhere", nil)
    entry = Entry.put_position(elsewhere, {"main", last + 1}, DateTime.utc_now())
    :ok = Tape.Memory.append(context.id, "main", last, [entry], elem(context.storage, 1))

    :sys.replace_state(pid(context), fn agent ->
      %{agent | index: Index.add(agent.index, [entry])}
    end)
  end

  test "a Tape that ends elsewhere than the agent says is read once more", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    late = Entry.put_position(Entry.input_received("late", "hi"), {"main", 3}, DateTime.utc_now())
    :ok = Tape.Memory.append(context.id, "main", 2, [late], elem(context.storage, 1))

    kill(:branch, context)
    await(fn -> match?(%{state: :ready, position: {"main", 3}}, Shifu.status(session)) end)
    assert send_and_wait(session, "m2", "hi") == :ok
    assert length(entries(context)) == 3
  end

  test "a group that waits while the Tape can't be read for a subscriber fails", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    hang(context, :read)
    subscribed = Task.async(fn -> Shifu.subscribe(session) end)
    assert_receive {:held, writer}
    input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
    await(fn -> :queue.len(:sys.get_state(pid(context)).jobs) == 1 end)
    # What starts now has to know the last number of each line.
    from_now = {:subscribe, self(), %{}, :now}
    from_now = Task.async(fn -> GenServer.call(pid(context), from_now) end)
    await(fn -> :queue.len(:sys.get_state(pid(context)).jobs) == 2 end)
    send(writer, :fail)

    assert Task.await(subscribed) == :ok
    assert Task.await(input) == {:error, :rebuilding}
    assert {:error, _reason} = Task.await(from_now)
    ready(session)
    assert send_and_wait(session, "m2", "hi") == :ok
  end

  test "a branch that has missed what another line has written reads the Tape again", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    ahead = Entry.put_position(Entry.input_received("x", "x"), {"7", 3}, DateTime.utc_now())
    hang(context, :read)
    send(branch(context), {Shifu.Kernel.Agent, :entries, [ahead]})
    assert_receive {:held, writer}
    send(writer, :go_on)

    ready(session)
    assert send_and_wait(session, "m2", "hi") == :ok
    refute is_map_key(rest(context).runtime.kernel.lines.last, "7")
  end

  test "what is being written for a branch that is gone is written", context do
    session = start(context)
    :ok = Shifu.subscribe(session)
    hang(context, :append)
    input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
    assert_receive {:held, writer}

    supervisor = named(:branch_supervisor, context)
    :ok = :sys.suspend(supervisor)
    kill(:branch, context)
    assert Task.await(input) == {:error, :killed}

    # It waits in the agent for the next branch.
    status = Task.async(fn -> Shifu.status(session) end)
    await(fn -> :queue.len(:sys.get_state(pid(context)).held) == 1 end)
    send(writer, :go_on)
    assert_receive {:shifu, _id, {:entry, %Entry{number: 2}}}
    :ok = :sys.resume(supervisor)

    assert %{state: _state} = Task.await(status)
    await(fn -> match?(%{state: :ready, position: {"main", 2}}, Shifu.status(session)) end)
  end

  test "a tool that was done when a stop came for a new branch keeps its result", context do
    {session, tool} = running(context)
    # The first read is for the list of plugins.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
    hang(context, :read)
    kill(:branch, context)
    assert_receive {:held, reader}
    send(tool, {:return, {:ok, "there"}})

    done = fn ->
      match?({_pid, {_deadline, :done}}, Names.lookup({:call, context.id, {"main", 3}}))
    end

    await(done)
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
    await(fn -> :sys.get_state(branch(context)).runtime.stops != [] end)
    send(reader, :go_on)

    assert Task.await(stop) == :ok
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 3}, :ok}]
  end

  test "what needs no plugin goes first while the Session isn't ready", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.close_session(context.id)
    plugins = [{Starting, fun: Starting.waits(self())}]
    # The first read is for the list of plugins, without which there is no start.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
    hang(context, :read)

    {:ok, session} =
      Shifu.start_session(
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name(plugins)
      )

    assert_receive {:starting, child}
    assert_receive {:held, reader}
    input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
    await(fn -> :queue.len(:sys.get_state(branch(context)).put_off) == 1 end)
    send(branch(context), :try_again)
    await(fn -> Process.info(branch(context), :message_queue_len) == {:message_queue_len, 0} end)
    await(fn -> :queue.len(:sys.get_state(branch(context)).put_off) == 2 end)
    send(reader, :go_on)

    await(fn -> :queue.len(:sys.get_state(branch(context)).put_off) == 1 end)
    send(child, :go_on)
    assert Task.await(input) == :ok
  end

  test "a branch that is killed while init is asked learns what came of it", context do
    test = self()

    init = fn _thread ->
      send(test, {:init, self()})
      receive(do: (:go_on -> %{}))
    end

    plugins = [{Gate, init: init}]

    starting =
      Task.async(fn ->
        Shifu.start_session(
          id: context.id,
          tape: context.storage,
          plugins: Shifu.Held.name(plugins)
        )
      end)

    assert_receive {:init, asking}
    old = kill(:branch, context)
    next(:branch, context, old)
    send(asking, :go_on)

    assert {:ok, session} = Task.await(starting)
    ready(session)
    assert %{plugins: %{Gate => :no_processes}} = Shifu.status(session)
    # It wasn't asked again.
    refute_received {:init, _another}
    assert send_and_wait(session, "m1", "hi") == :ok
  end

  # What `init` says while the next branch reads the list of plugins, and how often it is
  # asked again then.
  for {what, brought, again} <- [
        {"brings something", {:ok, %{}}, 0},
        {"breaks", :raises, 1},
        {"is gone with its process", :killed, 1}
      ] do
    test "a branch hears that init #{what} before it could ask for that", context do
      test = self()

      init = fn _thread ->
        send(test, {:init, self()})
        receive(do: ({:ok, brought} -> brought))
      end

      options = [
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name([{Gate, init: init}])
      ]

      starting = Task.async(fn -> Shifu.start_session(options) end)
      assert_receive {:init, asking}
      hang(context, :read)
      kill(:branch, context)
      assert_receive {:held, reader}
      await(fn -> :sys.get_state(branch(context)).plugins.brought != %{} end)

      case unquote(Macro.escape(brought)) do
        {:ok, brought} -> send(asking, {:ok, brought})
        :raises -> Process.exit(asking, :kill)
        :killed -> Process.exit(plugin(context, Gate), :kill)
      end

      await(fn -> :asked not in Map.values(:sys.get_state(branch(context)).plugins.brought) end)
      send(reader, :go_on)

      for _time <- 1..unquote(again)//1 do
        assert_receive {:init, asking}, 2_000
        send(asking, {:ok, %{}})
      end

      assert {:ok, session} = Task.await(starting)
      ready(session)
      refute_received {:init, _another}
    end
  end

  test "a branch reads the Tape once all it needs for it is there", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    line = named(:branch_supervisor, context)
    :ok = :sys.suspend(line)
    kill(:tool_runners, context)
    old = kill(:agent, context)
    next(:agent, context, old)
    await(fn -> :sys.get_state(branch(context)).runtime.agent == pid(context) end)
    assert %{state: :rebuilding} = Shifu.status(session)

    :ok = :sys.resume(line)
    ready(session)
    assert send_and_wait(session, "m2", "hi") == :ok
  end

  test "what is read for an agent that is gone meanwhile is dropped", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    hang(context, :read)
    kill(:branch, context)
    assert_receive {:held, reader}
    old = kill(:agent, context)
    next(:agent, context, old)
    await(fn -> :sys.get_state(branch(context)).runtime.agent == pid(context) end)
    send(reader, :go_on)

    ready(session)
    assert send_and_wait(session, "m2", "hi") == :ok
    assert length(entries(context)) == 2
  end

  test "a new branch that can't read the Tape tries again", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    hang(context, :read)
    kill(:branch, context)
    assert_receive {:held, reader}
    send(reader, :fail)

    ready(session)
    assert send_and_wait(session, "m2", "hi") == :ok
  end

  test "a line drops what it has no use for of its plugins", context do
    session = start(context, plugins: [{Gate, key: "a"}])
    _state = rest(context)
    branch = branch(context)

    # From plugins that are gone, of a change that is over, and what is for nobody.
    GenServer.cast(branch, {:plugin, self(), Gate, {:failed, :late}})
    GenServer.cast(branch, {:plugin, plugin(context, Gate), Gate, {:init, :another, :late}})
    GenServer.cast(branch, {:shares, self(), [Gate]})
    GenServer.cast(branch, {:shared, self(), %{}, :late})
    GenServer.cast(branch, {:share_again, self()})
    GenServer.cast(branch, :retry)
    GenServer.cast(branch, :plugins_supervised)

    for late <- [:read_again, :ask_parent, {:start, Gate, make_ref()}],
        do: send(branch, {LinePlugins, late})

    send(branch, :stray)
    send(plugin(context, Gate), :stray)
    _state = :sys.get_state(plugin(context, Gate))

    assert send_and_wait(session, "m1", "hi") == :ok
    assert %{state: :ready, plugins: %{Gate => :no_processes}} = Shifu.status(session)
    assert branch(context) == branch
  end

  test "a mistake in the agent is logged without the options and the message", context do
    session = start(context, plugins: [{Gate, key: "branch-test-option"}])
    _state = rest(context)
    old = pid(context)

    log =
      capture_log(fn ->
        GenServer.cast(Shifu.thread(session), {:unknown, "branch-test-message"})
        next(:agent, context, old)
        ready(session)
      end)

    assert log =~ "Shifu.Kernel.Agent"
    refute log =~ "branch-test-message"
    refute log =~ "branch-test-option"
  end
end
