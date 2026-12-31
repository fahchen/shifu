defmodule Shifu.LineTest do
  @moduledoc "The branch holds the line and writes it, the agent tells everybody."

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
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
             [Shifu.Kernel.Agent, Shifu.Kernel.BranchSupervisor]

    assert ids(context, :branch_supervisor) ==
             [
               Shifu.Kernel.Branch,
               Shifu.Kernel.Plugins,
               :workers,
               :branches
             ]
  end

  test "a branch that is killed takes along what runs for it, and nothing runs twice", context do
    processes = {Starting, fun: fn -> Agent.start_link(fn -> nil end) end}
    {session, tool} = running(context, plugins: [processes])
    agent_pid = pid(context)
    supervisor = named(:branch_supervisor, context)

    [{_id, child, _type, _modules}] =
      Supervisor.which_children(Names.via({:plugin_children, context.id, Starting}))

    ended = for pid <- [tool, child, plugin(context, Starting)], do: Process.monitor(pid)
    crash_branch(context)

    for monitor <- ended, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})
    assert pid(context) == agent_pid
    assert named(:branch_supervisor, context) == supervisor
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 3}, :unknown}]
    assert [:lost] = for(%{type: :call_finished, data: data} <- entries(context), do: data.value)
    refute_received {:running, _again}
    # The Run this opens calls the tool too, so nothing is refuted after it.
    assert send_and_wait(session, "m2", "again") == :ok
  end

  test "a branch killed right after it has written a group loses no call", context do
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

    for _time <- 1..10 do
      old = kill(:branch, context)
      next(:branch, context, old)
    end

    assert_receive {:DOWN, ^tool_monitor, :process, ^tool, :shutdown}
    assert named(:branch_supervisor, context) == line
    kill(:branch, context)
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

    assert send_and_wait(session, "m2", "hi") == {:error, :conflict}
    await(fn -> send_and_wait(session, "m2", "hi") == :ok end)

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

  # A group that nobody here knows of.
  defp write_elsewhere(context) do
    %{number: last} = List.last(entries(context))
    elsewhere = Entry.custom_recorded("elsewhere", nil)
    entry = Entry.put_position(elsewhere, {"main", last + 1}, DateTime.utc_now())
    :ok = Tape.Memory.append(context.id, "main", last, [entry], elem(context.storage, 1))
  end

  test "what nobody told of is told once the line has read the Tape again", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.subscribe(session, %{"main" => 2})
    _state = rest(context)
    late = Entry.put_position(Entry.input_received("late", "hi"), {"main", 3}, DateTime.utc_now())
    :ok = Tape.Memory.append(context.id, "main", 2, [late], elem(context.storage, 1))

    kill(:branch, context)
    assert_receive {:shifu, _id, {:entry, ^late}}
    await(fn -> match?(%{state: :ready, position: {"main", 3}}, Shifu.status(session)) end)
    assert send_and_wait(session, "m2", "hi") == :ok
    assert length(entries(context)) == 3
  end

  test "whoever waits while the Tape can't be read for a subscriber is answered", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    hang(context, :read)
    subscribed = Task.async(fn -> Shifu.subscribe(session) end)
    assert_receive {:held, reader}

    requests = [
      fn -> Shifu.subscribe(session, %{"main" => 1}) && receive(do: (message -> message)) end,
      # What starts now has to know the last number of each line, or which lines there are.
      fn -> GenServer.call(pid(context), {:subscribe, self(), %{}, :now}) end,
      fn -> Shifu.status(session, line: "7") end
    ]

    waiting =
      for {request, count} <- Enum.with_index(requests, 1) do
        task = Task.async(request)
        await(fn -> :queue.len(:sys.get_state(pid(context)).jobs) == count end)
        task
      end

    # What is written is told in its place.
    assert send_and_wait(session, "m2", "hi") == :ok
    send(reader, :fail)

    assert Task.await(subscribed) == :ok
    assert [first, down, down] = Task.await_many(waiting)
    assert down == {:error, :storage_down}
    assert {:shifu, _id, {:entry, %{number: 2}}} = first
  end

  test "what is told twice is sent once, and what is missing is read", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.subscribe(session, %{"main" => 2})
    _state = rest(context)
    [one, two] = for n <- 3..4, do: custom(n)
    :ok = Tape.Memory.append(context.id, "main", 2, [one, two], elem(context.storage, 1))
    agent = pid(context)

    # The first one is found on the Tape, and the second one with it.
    GenServer.cast(agent, {:heard, "main", 4, [two]})
    assert_receive {:shifu, _id, {:entry, ^one}}
    assert_receive {:shifu, _id, {:entry, ^two}}
    for entries <- [[one, two], []], do: GenServer.cast(agent, {:heard, "main", 4, entries})
    send(agent, :stray)
    assert %{index: %{lines: %{last: %{"main" => 4}}}, reading: nil} = :sys.get_state(agent)
    refute_received {:shifu, _id, {:entry, _again}}
  end

  defp custom(number) do
    note = Entry.custom_recorded("note", number)
    Entry.put_position(note, {"main", number}, DateTime.utc_now())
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

  test "what a branch has written right before it is gone is told by the next", context do
    session = start(context)
    :ok = Shifu.subscribe(session)
    supervisor = named(:branch_supervisor, context)

    FaultyTape.after_group(context.faults, 1, fn ->
      :ok = :sys.suspend(supervisor)
      Process.exit(self(), :kill)
    end)

    assert send_and_wait(session, "m1", "hi") == {:error, :killed}

    # It waits in the agent for the next branch.
    status = Task.async(fn -> Shifu.status(session) end)
    await(fn -> :queue.len(:sys.get_state(pid(context)).held) == 1 end)
    refute_received {:shifu, _id, {:entry, %Entry{number: 2}}}
    :ok = :sys.resume(supervisor)

    assert_receive {:shifu, _id, {:entry, %Entry{number: 2}}}
    assert %{state: _state} = Task.await(status)
    await(fn -> match?(%{state: :ready, position: {"main", 2}}, Shifu.status(session)) end)
  end

  test "a tool that was done when a stop came for a new agent keeps its result", context do
    {session, tool} = running(context)
    hang(context, :read)
    kill(:agent, context)
    assert_receive {:held, reader}
    send(tool, {:return, {:ok, "there"}})

    await(fn -> done?(context, {"main", 3}) end)
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
    await(fn -> :sys.get_state(branch(context)).runtime.stops != [] end)
    send(reader, :go_on)

    assert Task.await(stop) == :ok
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 3}, :ok}]
  end

  test "a stop that comes before a new branch has read the Tape ends what was lost", context do
    {session, _tool} = running(context)
    # The first read is for the list of plugins.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
    hang(context, :read)
    kill(:branch, context)
    assert_receive {:held, reader}
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
    await(fn -> :sys.get_state(branch(context)).runtime.stops != [] end)
    send(reader, :go_on)

    assert Task.await(stop) == :ok
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 3}, :cancelled}]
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

  test "a branch that is killed while init is asked has it asked again", context do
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

    assert_receive {:init, first}
    monitor = Process.monitor(first)
    kill(:branch, context)
    assert_receive {:DOWN, ^monitor, :process, ^first, _reason}
    assert_receive {:init, second}
    send(second, :go_on)

    assert {:ok, session} = Task.await(starting)
    ready(session)
    assert %{plugins: %{Gate => :no_processes}} = Shifu.status(session)
    refute_received {:init, _another}
    assert send_and_wait(session, "m1", "hi") == :ok
  end

  test "without the supervisor of the tasks a line reads the Tape, and then waits", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    line = named(:branch_supervisor, context)
    :ok = :sys.suspend(line)
    kill(:workers, context)
    old = kill(:agent, context)
    next(:agent, context, old)
    await(fn -> :sys.get_state(branch(context)).runtime.agent == pid(context) end)
    ready(session)
    input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
    assert Task.yield(input, 30) == nil

    :ok = :sys.resume(line)
    assert Task.await(input) == :ok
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
    GenServer.cast(branch, {:shared, %{}, :late})
    GenServer.cast(branch, :retry)
    GenServer.cast(branch, :plugins_supervised)

    for late <- [:read_again, {:start, Gate, make_ref()}],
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
