defmodule Shifu.LineTest do
  @moduledoc "The thread holds the line, writes it and tells everybody."

  use Shifu.SessionCase, async: true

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

  # Something that is written while a Run is open.
  defp note(session, id), do: Shifu.append(session, id, Entry.custom_recorded("note", nil))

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
    for {id, outcome, _value} <- outcomes(context), do: {id, outcome}
  end

  # Of the children of a supervisor, in the order they start.
  defp ids(context, part) do
    children = Supervisor.which_children(named(part, context))
    Enum.reduce(children, [], fn {id, _pid, _type, _modules}, ids -> [id | ids] end)
  end

  test "the tree of a Session", context do
    _session = start(context)

    assert ids(context, :session) ==
             [
               Shifu.Kernel.Thread,
               Shifu.Kernel.Plugins,
               :workers,
               :forks
             ]
  end

  test "a thread that is killed takes along what runs for it, and nothing runs twice", context do
    processes = {Starting, fun: fn -> Agent.start_link(fn -> nil end) end}
    {session, tool} = running(context, plugins: [processes])
    supervisor = named(:session, context)

    [{_id, child, _type, _modules}] =
      Supervisor.which_children(Names.via({:plugin_children, context.id, Starting}))

    ended = for pid <- [tool, child, plugin(context, Starting)], do: Process.monitor(pid)
    crash(context)

    for monitor <- ended, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})
    assert named(:session, context) == supervisor
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 4}, :unknown}]
    assert [{_id, :unknown, :lost}] = outcomes(context)
    refute_received {:running, _again}
    # The Run this opens calls the tool too, so nothing is refuted after it.
    assert send_and_wait(session, "m2", "again") == :ok
  end

  test "a thread killed right after it has written a group loses no call", context do
    test = self()
    session = start(context, toolbox: %{"a" => [run: waits(test)]})

    FaultyTape.after_group(context.faults, 1, fn ->
      Process.exit(named(:thread, context), :kill)
    end)

    assert {:error, {:no_reply, _killed}} = push_and_wait(session, {:call, "a", %{}}, id: "c1")
    await(fn -> finished(context) == [{{"main", 3}, :unknown}] end)
    ready(session)
    assert push_and_wait(session, {:call, "a", %{}}, id: "c1") == :ok
    assert [:run_started, :call_requested, :run_restarted | _run] = types(context)
    refute_received {:running, _pid}
  end

  test "a sender hears of a thread that is killed while it handles the input", context do
    session = start(context, plugins: [hangs_once(fn _entry -> true end)])
    input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
    assert_receive {:asking, _pipeline}
    kill(:thread, context)

    assert Task.await(input, 1_000) == {:error, {:no_reply, :killed}}
    ready(session)
    assert send_and_wait(session, "m1", "hi") == :ok
  end

  test "a stop while the next step is computed: it isn't written, the stop is", context do
    proposes = fn state ->
      if state.run && !state.run.stopping,
        do: {:ok, [Shifu.Plugin.custom("next", nil)]},
        else: :pass
    end

    {Gate, check} = hangs_once(&(&1.type == :custom_recorded))
    session = start(context, plugins: [{Gate, [propose: proposes] ++ check}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:asking, _pipeline}
    assert Shifu.stop(session, "s1", :run) == :ok
    await(fn -> :run_finished in types(context) end)
    assert types(context) == [:run_started, :input_received, :stop_requested, :run_finished]
  end

  test "a thread that keeps breaking: the line starts again, until the Session ends", context do
    {session, tool} = running(context)
    supervisor = named(:session, context)
    tool_monitor = Process.monitor(tool)

    for _time <- 1..10 do
      old = kill(:thread, context)
      next(:thread, context, old)
    end

    assert_receive {:DOWN, ^tool_monitor, :process, ^tool, :shutdown}
    await(fn -> finished(context) == [{{"main", 4}, :unknown}] end)
    assert [{_id, :unknown, :lost}] = outcomes(context)
    assert named(:session, context) == supervisor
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
        with pid when pid != nil <- named(:thread, context), do: Process.exit(pid, :kill)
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
    :ok = push_and_wait(session, {:call, "a", %{}}, id: "c1")
    assert_receive {:emit, emit}
    assert_receive {:shifu, _id, {:entry, %Entry{type: :call_finished}}}
    :ok = emit.("late")
    refute_received {:shifu, _id, {:notice, {:output, _call_id, _chunk}}}
  end

  test "a group computed before the Tape had more is computed again", context do
    session = start(context, run: :stays_open)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    write_elsewhere(context)

    assert note(session, "n1") == {:error, :conflict}
    await(fn -> note(session, "n1") == :ok end)

    assert [_run, %{number: 3}, %{number: 4}, %{number: 5, data: %{entry_id: "n1"}}] =
             entries(context)
  end

  test "what nobody sent is computed again, too", context do
    proposes = fn state ->
      if state.run && !state.assigns[:next],
        do: {:ok, [Shifu.Plugin.assign(:next, true)]},
        else: :pass
    end

    {Gate, check} = hangs_once(&(&1.type == :assigns_changed))
    session = start(context, plugins: [{Gate, [propose: proposes] ++ check}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:asking, pipeline}
    write_elsewhere(context)
    send(pipeline, :go_on)

    await(fn ->
      types(context) == [
        :run_started,
        :input_received,
        :custom_recorded,
        :assigns_changed,
        :run_finished
      ]
    end)
  end

  # A group that nobody here knows of.
  defp write_elsewhere(context) do
    %{number: last} = List.last(entries(context))
    elsewhere = Entry.custom_recorded("elsewhere", nil)
    entry = Entry.put_position(elsewhere, {"main", last + 1}, DateTime.utc_now())
    :ok = Tape.Memory.append(context.id, "main", last, [entry], elem(context.storage, 1))
  end

  test "what nobody told of is told once the line has read the Tape again", context do
    session = start(context, run: :stays_open)
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.subscribe(session, %{"main" => 3})
    _state = rest(context)
    late = Entry.put_position(Entry.input_received("late", "hi"), {"main", 4}, DateTime.utc_now())
    :ok = Tape.Memory.append(context.id, "main", 3, [late], elem(context.storage, 1))

    :ok = outdate(context)
    assert_receive {:shifu, _id, {:entry, ^late}}
    await(fn -> match?(%{state: :ready, position: {"main", 4}}, Shifu.status(session)) end)
    assert note(session, "n1") == :ok
    assert length(entries(context)) == 4
  end

  test "whoever waits while the Tape can't be read for a subscriber is answered", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    hang(context, :read)
    subscribed = Task.async(fn -> Shifu.subscribe(session) end)
    assert_receive {:held, reader}

    requests = [
      # A notice doesn't wait for the entries.
      fn ->
        Shifu.subscribe(session, %{"main" => 1})
        receive(do: ({:shifu, _id, {:entry, _entry}} = message -> message))
      end,
      # What starts now has to know the last number of each line.
      fn -> GenServer.call(thread(context), {:subscribe, self(), %{}, :now}) end
    ]

    waiting =
      for {request, count} <- Enum.with_index(requests, 1) do
        task = Task.async(request)
        await(fn -> :queue.len(:sys.get_state(thread(context)).runtime.news.jobs) == count end)
        task
      end

    # Which lines there are is known, and what is written is told in its place.
    assert Shifu.status(session, line: "7") == {:error, {:no_such_line, "7"}}
    assert send_and_wait(session, "m2", "hi") == :ok
    send(reader, :fail)

    assert Task.await(subscribed) == :ok
    assert [first, down] = Task.await_many(waiting)
    assert down == {:error, :storage_down}
    assert {:shifu, _id, {:entry, %{number: 2}}} = first
  end

  test "what is told twice is sent once, and what is missing is read", context do
    session = start(context, run: :stays_open)
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.subscribe(session, %{"main" => 3})
    _state = rest(context)
    [one, two] = for n <- 4..5, do: custom(n)
    :ok = Tape.Memory.append(context.id, "main", 3, [one, two], elem(context.storage, 1))
    thread = thread(context)

    # The first one is found on the Tape, and the second one with it.
    GenServer.cast(thread, {:heard, %{"main" => 5}, [two]})
    assert_receive {:shifu, _id, {:entry, ^one}}
    assert_receive {:shifu, _id, {:entry, ^two}}

    for entries <- [[one, two], []],
        do: GenServer.cast(thread, {:heard, %{"main" => 5}, entries})

    assert %{last: %{"main" => 5}, reading: nil} = :sys.get_state(thread).runtime.news
    refute_received {:shifu, _id, {:entry, _again}}
  end

  defp custom(number) do
    note = Entry.custom_recorded("note", number)
    Entry.put_position(note, {"main", number}, DateTime.utc_now())
  end

  test "what a line has missed of another one is read, and recorded with the rest", context do
    session = start(context, run: :stays_open)
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.subscribe(session, %{"main" => 3})
    _state = rest(context)

    [one, two] =
      for {entry, number} <- [
            {Entry.fork_started({"main", 3}), 1},
            {Entry.custom_recorded("note", 1), 2}
          ],
          do: Entry.put_position(entry, {"7", number}, DateTime.utc_now())

    :ok = Tape.Memory.append(context.id, "7", 0, [one, two], elem(context.storage, 1))
    hang(context, :read)
    GenServer.cast(thread(context), {:heard, %{"7" => 2}, [two]})
    assert_receive {:held, reader}
    # The line goes on meanwhile.
    assert note(session, "n1") == :ok
    refute_received {:shifu, _id, {:entry, _any}}
    send(reader, :go_on)

    for entry <- [one, two], do: assert_receive({:shifu, _id, {:entry, ^entry}})
    assert_receive {:shifu, _id, {:entry, %{line: "main", number: 4}}}
    # Nobody has opened it, so the line closes it as well.
    assert rest(context).runtime.kernel.lines.last == %{"main" => 4, "7" => 3}
  end

  test "what a thread has written right before it is gone can be read after that", context do
    session = start(context, run: :stays_open)
    FaultyTape.after_group(context.faults, 1, fn -> Process.exit(self(), :kill) end)
    assert {:error, {:no_reply, _killed}} = send_and_wait(session, "m1", "hi")
    await(fn -> Shifu.subscribe(session) == :ok end)
    assert_receive {:shifu, _id, {:entry, %Entry{number: 3}}}
    await(fn -> match?(%{state: :ready, position: {"main", 4}}, Shifu.status(session)) end)
    assert List.last(types(context)) == :run_restarted
  end

  test "a tool that was done when a stop came while the Tape was read keeps its result",
       context do
    {session, tool} = running(context)
    hang(context, :read)
    :ok = outdate(context)
    assert_receive {:held, reader}
    send(tool, {:return, {:ok, "there"}})

    await(fn -> done?(context, {"main", 4}) end)
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
    await(fn -> :sys.get_state(thread(context)).runtime.stops != [] end)
    send(reader, :go_on)

    assert Task.await(stop) == :ok
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 4}, :ok}]
  end

  test "a stop that comes before a new thread has read the Tape ends what was lost", context do
    {session, _tool} = running(context)
    # The first read is for the list of plugins.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
    hang(context, :read)
    kill(:thread, context)
    assert_receive {:held, reader}
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
    await(fn -> :sys.get_state(thread(context)).runtime.stops != [] end)
    send(reader, :go_on)

    assert Task.await(stop) == :ok
    await(fn -> :run_finished in types(context) end)
    assert finished(context) == [{{"main", 4}, :cancelled}]
  end

  test "an input waits until the plugins are ready", context do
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
    await(fn -> in_queue(context) == 1 end)
    send(reader, :go_on)
    # It is read by then, but there is no Session to ask about.
    await(fn -> match?(%{reading: nil, kernel: %{}}, :sys.get_state(thread(context)).runtime) end)
    assert Task.yield(input, 0) == nil
    send(child, :go_on)
    assert Task.await(input) == :ok
  end

  test "a thread that is killed while init is asked has it asked again", context do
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
    kill(:thread, context)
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
    line = named(:session, context)
    :ok = :sys.suspend(line)
    kill(:workers, context)
    reread(context)
    ready(session)
    input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
    assert Task.yield(input, 30) == nil

    :ok = :sys.resume(line)
    assert Task.await(input) == :ok
  end

  test "a new thread that can't read the Tape tries again", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    hang(context, :read)
    kill(:thread, context)
    assert_receive {:held, reader}
    send(reader, :fail)

    ready(session)
    assert send_and_wait(session, "m2", "hi") == :ok
  end

  test "which forks there are isn't known before the Tape was read", context do
    session = start(context)
    _state = rest(context)
    hang(context, :read)
    kill(:thread, context)
    assert_receive {:held, reader}
    assert Shifu.status(session, line: "7") == {:error, :starting}
    assert %{state: :starting} = Shifu.status(session)
    send(reader, :go_on)
    await(fn -> Shifu.status(session, line: "7") == {:error, {:no_such_line, "7"}} end)
  end

  test "a line drops what it has no use for of its plugins", context do
    session = start(context, plugins: [{Gate, key: "a"}])
    _state = rest(context)
    thread = thread(context)

    # From plugins that are gone, of a change that is over, and what is for nobody.
    GenServer.cast(thread, {:plugin, self(), Gate, {:failed, :late}})
    GenServer.cast(thread, {:plugin, plugin(context, Gate), Gate, {:init, :another, :late}})
    GenServer.cast(thread, {:plugin, self(), Gate, {:retrying, {"main", 100}, 2, :late}})
    GenServer.cast(thread, {:shares, self(), [Gate]})
    GenServer.cast(thread, {:shared, %{}, :late})
    GenServer.cast(thread, :plugins_supervised)

    for late <- [:read_again, {:start, Gate, make_ref()}],
        do: send(thread, {LinePlugins, late})

    send(thread, :stray)
    send(plugin(context, Gate), :stray)
    _state = :sys.get_state(plugin(context, Gate))

    assert send_and_wait(session, "m1", "hi") == :ok
    assert %{state: :ready, plugins: %{Gate => :no_processes}} = Shifu.status(session)
    assert thread(context) == thread
  end
end
