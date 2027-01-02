defmodule Shifu.Kernel.ForksTest do
  @moduledoc "The processes of the forks of a Session, driven from the kernel."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Kernel.Forks
  alias Shifu.Kernel.LineForks
  alias Shifu.Kernel.Names
  alias Shifu.Starting
  alias Shifu.Tape

  defmodule Slow do
    @moduledoc false
    use Shifu.Scripted, only: [:check_entry]
  end

  defmodule Looping do
    @moduledoc false
    use Shifu.Scripted, only: [:propose, :apply_entry]
  end

  setup do
    %{owner: self(), toolbox: Forked.toolbox(self())}
  end

  defp open(context, opts \\ []) do
    plugins = Keyword.get(opts, :plugins, []) ++ Forked.plugins()
    start(context, plugins: plugins, toolbox: context.toolbox)
  end

  defp fork(session, id, text, opts \\ []) do
    args = %{text: text, from: opts[:from]}
    args = if opts[:timeout], do: Map.put(args, :timeout, opts[:timeout]), else: args
    background = Keyword.get(opts, :background, true)
    entry = Entry.fork_requested(args, source: {:app, id}, background: background, wake: true)
    on(session, Keyword.get(opts, :line, "main"), {:take, entry})
  end

  defp on(session, line, request) do
    case GenServer.whereis(Shifu.thread(session, line)) do
      nil -> GenServer.call(Shifu.thread(session), {:on, line, request})
      pid -> GenServer.call(pid, request)
    end
  end

  defp stop(session, stop_id, target, line \\ "main"),
    do: on(session, line, {:stop, Entry.stop_requested(target, stop_id)})

  # For the next Run of the line.
  defp input(session, line, id, content),
    do: on(session, line, {:push, Entry.input_received(id, content)})

  defp assign(session, line, values),
    do: on(session, line, {:take, Entry.assigns_changed(values)})

  defp waiting(name) do
    assert_receive {:waiting, ^name, pid, context}
    {pid, context}
  end

  defp waiting_any do
    assert_receive {:waiting, name, pid, _context}
    {name, pid}
  end

  defp process(context, part, line),
    do: Names.whereis({part, Names.line(context.id, line)})

  defp ids(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.reduce([], fn {id, _pid, _type, _modules}, ids -> [id | ids] end)
  end

  defp forks_of(context, line) do
    for {_id, pid, _type, _modules} <-
          Supervisor.which_children(process(context, :forks, line)),
        do: pid
  end

  # Kills the thread instead of writing how the call of a fork ended on the main
  # line, once. Every other group goes through.
  defp break_conclusion(faults, test) do
    concludes? = fn [_id, _line, _at, entries, _opts] ->
      Enum.any?(entries, &match?(%{type: :call_finished, line: "main"}, &1))
    end

    FaultyTape.break_if(faults, :append, concludes?, fn _id, _line, _at, _entries, _opts ->
      send(test, :writing)
      Shifu.SessionCase.die(:thread)
      raise "the storage failed"
    end)
  end

  defp run_of(context, id),
    do: await(fn -> outcome(context, id) end)

  test "forks, and one in a fork, make the tree of the design", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    :ok = fork(session, "f2", "wait b")
    waiting("a")
    waiting("b")
    first = name(context, "f1")
    :ok = fork(session, "f3", "wait c", line: first)
    waiting("c")
    nested = name(context, "f3")
    assert nested =~ "#{first}/"

    line = [
      Shifu.Kernel.Thread,
      Shifu.Kernel.Plugins,
      :workers,
      :forks
    ]

    assert ids(process(context, :session, "main")) == line

    second = name(context, "f2")
    assert ids(process(context, :session, first)) == line

    assert Enum.sort(forks_of(context, "main")) ==
             Enum.sort([
               process(context, :session, first),
               process(context, :session, second)
             ])

    assert forks_of(context, first) == [process(context, :session, nested)]
  end

  test "a fork that asks a slow plugin holds up no other line", context do
    test = context.owner

    check = fn state, entry ->
      if match?(%{type: :assigns_changed, data: %{assigns: %{slow: true}}}, entry) do
        send(test, {:asking, state.line, self()})
        receive(do: (:go_on -> :ok))
      else
        :ok
      end
    end

    session = open(context, plugins: [{Slow, check_entry: check, timeout: 30_000}])
    :ok = fork(session, "f1", "wait a")
    :ok = fork(session, "f2", "wait b")
    waiting("a")
    waiting("b")
    [first, second] = [name(context, "f1"), name(context, "f2")]

    slow = Task.async(fn -> assign(session, first, %{slow: true}) end)
    assert_receive {:asking, ^first, pipeline}
    assert assign(session, second, %{quick: true}) == :ok
    assert input(session, "main", "main", "hi") == :ok
    send(pipeline, :go_on)
    assert Task.await(slow) == :ok
  end

  test "200 groups on each of two forks keep the numbers of each line", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    :ok = fork(session, "f2", "wait b")
    waiting("a")
    waiting("b")
    names = [name(context, "f1"), name(context, "f2")]

    names
    |> Enum.map(fn line ->
      Task.async(fn ->
        for n <- 1..200,
            do: :ok = on(session, line, {:take, Entry.assigns_changed(%{line => n})})
      end)
    end)
    |> Task.await_many(30_000)

    for line <- ["main" | names] do
      numbers = context |> line(line) |> Enum.map(& &1.number)
      assert numbers == Enum.to_list(1..length(numbers))
    end

    before = Enum.map(names, &on(session, &1, :status))
    Enum.each(names, &Process.exit(process(context, :thread, &1), :kill))

    for {line, status} <- Enum.zip(names, before) do
      assert status.assigns[line] == 200
      # Plugins catch up with a state that was read anew in their next group.
      # A request that the kill takes with it is answered with an error.
      assert await(fn ->
               match?(%{assigns: a} when a == status.assigns, status(session, line))
             end)
    end
  end

  test "a thread that is killed takes its tools and its forks along, which go on after it",
       context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = fork(session, "f2", "wait b", line: first)
    {inner, _context} = waiting("b")
    :ok = fork(session, "f3", "wait c")
    {other, _context} = waiting("c")
    nested = process(context, :session, name(context, "f2"))
    monitors = for pid <- [inner, nested], do: Process.monitor(pid)
    supervisor = process(context, :session, first)
    thread = process(context, :thread, first)

    Process.exit(thread, :kill)
    for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})

    # Each asks its model once more, and nobody else has noticed.
    again = for _fork <- 1..2, do: waiting_any()
    assert again |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["a", "b"]
    assert process(context, :session, first) == supervisor
    assert Process.alive?(other)
    for {name, pid} <- again, do: send(pid, {:say, name})
    assert await(fn -> outcome(context, "f2") end) == {:ok, "b"}
    # It hears of that before it is done.
    assert {:ok, "done: " <> _what_b_said} = run_of(context, "f1")
    assert length(for(%{type: :fork_started} = entry <- tape(context), do: entry)) == 3
  end

  test "a tool that is cut off in a fork runs again as long as it has a try left", context do
    test = self()

    run = fn _args, %{call_id: id} ->
      send(test, {:runs, id})
      Process.sleep(:infinity)
    end

    toolbox = Map.put(context.toolbox, "held", run: run, max_retries: 1)
    context = %{context | toolbox: toolbox}
    session = open(context)
    :ok = fork(session, "f1", "run held")
    assert_receive {:runs, {line, _number} = id}
    assert line == name(context, "f1")

    Process.exit(process(context, :thread, line), :kill)
    assert_receive {:runs, ^id}
    assert [%{reason: :thread_restarted, again: [^id]}] = restarts(context, line)

    Process.exit(process(context, :thread, line), :kill)
    assert {:ok, "done: " <> _how_it_ended} = run_of(context, "f1")
    assert [%{again: [^id]}, %{again: []}] = restarts(context, line)
    refute_received {:runs, _id}
  end

  defp restarts(context, line),
    do: for(%{type: :run_restarted, line: ^line, data: data} <- tape(context), do: data)

  for {what, part} <- [
        {"of the forks", :forks},
        {"of the tools", :workers},
        {"of the plugins", :plugins}
      ] do
    test "the supervisor #{what} that breaks takes the forks along, which go on", context do
      session = open(context)
      :ok = fork(session, "f1", "wait a")
      {tool, _context} = waiting("a")
      monitor = Process.monitor(tool)
      thread = process(context, :thread, "main")

      Process.exit(process(context, unquote(part), "main"), :kill)
      assert_receive {:DOWN, ^monitor, :process, ^tool, _reason}
      {again, _context} = waiting("a")
      send(again, {:say, "found"})
      assert run_of(context, "f1") == {:ok, "found"}
      assert process(context, :thread, "main") == thread
    end
  end

  test "a fork that breaks again and again ends with its forks, as an error", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = fork(session, "f2", "wait b", line: first)
    {inner, _context} = waiting("b")
    monitor = Process.monitor(inner)
    supervisor = process(context, :session, first)
    over = Process.monitor(supervisor)

    Enum.reduce_while(1..12, nil, fn _time, last ->
      next = fn ->
        pid = process(context, :thread, first)

        cond do
          not Process.alive?(supervisor) -> :over
          pid in [nil, last] -> nil
          true -> pid
        end
      end

      case await(next) do
        :over ->
          {:halt, nil}

        pid ->
          Process.exit(pid, :kill)
          {:cont, pid}
      end
    end)

    assert_receive {:DOWN, ^over, :process, ^supervisor, _reason}
    assert_receive {:DOWN, ^monitor, :process, ^inner, _reason}
    assert {:error, {:exit, _text}} = run_of(context, "f1")
    assert input(session, "main", "m1", "hi") == :ok
  end

  test "a line that reads the Tape again leaves the tools of its forks to run", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    :ok = fork(session, "f2", "wait b")
    {a, _context} = waiting("a")
    {b, _context} = waiting("b")

    reread(context)

    assert Process.alive?(a)
    assert Process.alive?(b)
    send(a, {:say, "a"})
    send(b, {:say, "b"})
    assert {:ok, _value} = run_of(context, "f1")
    assert {:ok, _value} = run_of(context, "f2")
    refute_received {:waiting, _name, _pid, _context}
  end

  test "a fork that is done while the line reads the Tape again says so once more", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    {tool, _context} = waiting("a")
    main = process(context, :thread, "main")
    :ok = :sys.suspend(main)
    :ok = outdate(context)
    send(tool, {:say, "found"})
    await(fn -> reported?(context, name(context, "f1")) end)
    :ok = :sys.resume(main)
    assert run_of(context, "f1") == {:ok, "found"}
  end

  defp reported?(context, line),
    do: match?(%{type: :fork_reported}, List.last(line(context, line)))

  test "a stopped fork ends what it has open on the Tape, and can go on", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    {tool, _context} = waiting("a")
    first = name(context, "f1")
    supervisor = process(context, :session, first)
    gone = Process.monitor(tool)

    :ok = stop(session, "s1", call(context, "f1"))

    assert_receive {:DOWN, ^gone, :process, ^tool, _reason}
    assert run_of(context, "f1") == {:cancelled, nil}

    types = Enum.map(line(context, first), & &1.type)
    assert :stop_requested in types
    assert Enum.take(types, -2) == [:run_finished, :fork_reported]

    assert process(context, :session, first) == supervisor

    # The fork has reported before its call is over.
    tape = tape(context)
    reported = Enum.find_index(tape, &match?(%{type: :fork_reported, line: ^first}, &1))
    assert reported < Enum.find_index(tape, &match?(%{type: :call_finished, line: "main"}, &1))
    assert input(session, first, "m1", "go on") == :ok
  end

  test "a fork that doesn't answer is ended, while status and forks go on", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    supervisor = process(context, :session, first)
    over = Process.monitor(supervisor)
    thread = process(context, :thread, first)
    :ok = :sys.suspend(thread)

    :ok = stop(session, "s1", call(context, "f1"))

    assert %{state: :ready} = on(session, "main", :status)
    :ok = fork(session, "f2", "wait b")
    waiting("b")
    # As if the 5 seconds it has were over.
    main = thread(context)
    send(main, {:fork_timeout, first, call(context, "f1")})
    assert run_of(context, "f1") == {:cancelled, nil}
    # Its supervisor waits for it, as for any process that is closing.
    Process.exit(thread, :kill)
    assert_receive {:DOWN, ^over, :process, ^supervisor, _reason}

    # It isn't closed, and comes back to stop what it was at. The stop never reached
    # the thread that was suspended, so the open call may start again first.
    await(fn -> reported?(context, first) end)
    assert %{outcome: :cancelled, calls: [_call]} = List.last(line(context, first)).data
    stop_waiting_again("a")
    assert input(session, first, "m1", "go on") == :ok
  end

  defp stop_waiting_again(text) do
    receive do
      {:waiting, ^text, tool, _context} ->
        await(fn -> not Process.alive?(tool) end)
        stop_waiting_again(text)
    after
      0 -> :ok
    end
  end

  test "a fork that is killed while it reports does so again, once", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    {tool, _context} = waiting("a")
    first = name(context, "f1")
    test = context.owner

    # The conclusion is on its way to the Tape when the thread is killed.
    break_conclusion(context.faults, test)

    send(tool, {:say, "found"})
    assert_receive :writing

    assert {:ok, _value} = run_of(context, "f1")
    assert [_one] = for(%{type: :fork_reported} = e <- line(context, first), do: e)

    assert [_one] =
             for(
               %{type: :call_finished, line: "main", data: %{call_id: id}} = e <- tape(context),
               id == call(context, "f1"),
               do: e
             )
  end

  test "closing a Session ends the forks first, and they go on later", context do
    tools = %{"held" => held(context.owner, "tool")}
    context = %{context | toolbox: Forked.toolbox(context.owner, tools)}
    session = open(context)
    :ok = fork(session, "f1", "run held")
    {tool, _context} = waiting("tool")
    first = name(context, "f1")
    inner = Process.monitor(tool)
    thread = Process.monitor(process(context, :session, first))
    main = Process.monitor(process(context, :thread, "main"))

    :ok = Shifu.close_session(context.id)

    assert_receive {:DOWN, ^thread, :process, _pid, _reason}
    assert_receive {:DOWN, ^main, :process, _pid, _reason}
    assert_receive {:DOWN, ^inner, :process, _pid, _reason}
    assert outcome(context, "f1") == nil

    # The call of the tool is cut off, and the fork itself isn't.
    failed = fn
      %{type: :call_finished, data: %{outcome: outcome}} -> outcome in [:error, :unknown]
      _entry -> false
    end

    assert [%{line: ^first, data: %{outcome: :unknown, value: :lost}}] =
             Enum.filter(tape(context), failed)

    _session = open(context)
    assert {:ok, _value} = run_of(context, "f1")

    assert Enum.any?(
             line(context, first),
             &match?(%{type: :call_finished, data: %{outcome: :unknown, value: :lost}}, &1)
           )
  end

  # The position of the call that opened a fork.
  test "a fork that breaks after it has reported has worked", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    {tool, _held} = waiting("a")
    name = name(context, "f1")
    supervisor = process(context, :session, name)
    main = suspend(context)
    queued = fn -> main |> Process.info(:messages) |> elem(1) end
    send(tool, {:say, "a"})
    await(fn -> reported?(context, name) end)
    Process.exit(supervisor, :kill)
    await(fn -> Enum.any?(queued.(), &match?({:DOWN, _, :process, ^supervisor, _}, &1)) end)
    :ok = :sys.resume(main)
    assert run_of(context, "f1") == {:ok, "a"}
  end

  defp call(context, id) do
    [call] =
      for %{type: :call_requested, data: %{source: {:app, ^id}}} = entry <- tape(context),
          do: Entry.position(entry)

    call
  end

  defp status(session, line), do: on(session, line, :status)

  # A fork that has answered and is closed.
  defp done(context, session, id) do
    :ok = fork(session, id, "wait #{id}")
    {tool, _context} = waiting(id)
    send(tool, {:say, id})
    assert {:ok, _value} = run_of(context, id)
    name = name(context, id)
    :ok = Shifu.close_fork(session, name)
    await(fn -> process(context, :thread, name) == nil end)
    name
  end

  # Holds up the text that a fork is told until the test says so.
  defp slow(test) do
    check = fn session, entry ->
      if session.line != "main" and entry.type == :input_received and
           not is_binary(entry.data.input_id) do
        send(test, {:asking, self()})

        receive do
          {:answer, verdict} -> verdict
        end
      else
        :ok
      end
    end

    {Slow, check_entry: check, timeout: 30_000}
  end

  # The name of a process is free only once the registry has heard of its end.
  defp line_gone(context, name) do
    await(fn ->
      Registry.lookup(Shifu.Registry, {:thread, Names.line(context.id, name)}) == []
    end)
  end

  test "a fork that is closed takes no more requests, an unknown one none at all", context do
    session = open(context)
    first = done(context, session, "f1")

    assert status(session, first) == {:rejected, :fork_closed}
    assert input(session, first, "m1", "hi") == {:rejected, :fork_closed}
    assert input(session, first, {:shifu_fork, call(context, "f1")}, "wait f1") == :ok
    assert status(session, "999") == {:error, {:no_such_line, "999"}}
  end

  test "what is for a fork whose process isn't there is to be sent again", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    supervisor = process(context, :session, first)
    :ok = :sys.suspend(supervisor)
    Process.exit(process(context, :thread, first), :kill)
    line_gone(context, first)

    assert input(session, first, "m1", "hi") == {:error, :restarting}
    assert assign(session, first, %{a: 1}) == {:error, :restarting}
    assert Shifu.status(session).forks == %{first => %{state: :starting}}
    :ok = :sys.resume(supervisor)
    await(fn -> assign(session, first, %{a: 1}) == :ok end)
  end

  test "what was sent to a fork before it was closed is there, whoever answers", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    {told, text} = {{:shifu_fork, call(context, "f1")}, "wait a"}
    thread = process(context, :thread, first)
    # So the fork stays after its last entry.
    main = suspend(context)
    :ok = GenServer.cast(thread, {:close, :closed})
    await(fn -> match?(%{type: :fork_closed}, List.last(line(context, first))) end)
    assert input(session, first, told, text) == :ok
    assert input(session, first, "m2", "hi") == {:rejected, :fork_closed}
    assert status(session, first) == {:rejected, :fork_closed}

    :ok = :sys.resume(main)
    assert run_of(context, "f1") == {:cancelled, nil}
    await(fn -> process(context, :thread, first) == nil end)
    assert input(session, first, told, text) == :ok
    assert input(session, first, "m2", "hi") == {:rejected, :fork_closed}
  end

  test "a fork that is stopped before it has read the Tape stops once it has", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    old = process(context, :thread, first)
    rest(context)
    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reading, self()})
      receive(do: (:go_on -> :ok))
    end)

    Process.exit(old, :kill)
    assert_receive {:reading, reader}
    :ok = stop(session, "s1", call(context, "f1"))
    send(reader, :go_on)
    assert run_of(context, "f1") == {:cancelled, nil}
    # It is told again once it has read the Tape, and may have begun its call again by then.
    stop_waiting_again("a")
  end

  test "what a fork in a fork wrote as all of them broke is told by the next ones", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = fork(session, "f2", "wait b", line: first)
    waiting("b")
    second = name(context, "f2")
    rest(context)
    :ok = Shifu.subscribe(session)
    above = process(context, :thread, first)
    monitor = Process.monitor(above)

    # The one it tells is gone, and so is itself after that.
    FaultyTape.after_group(context.faults, 1, fn ->
      Process.exit(above, :kill)
      gone_with_the_rest()
    end)

    change = {:take, Entry.assigns_changed(%{b: 1})}
    spawn(fn -> on(session, second, change) end)
    assert_receive {:DOWN, ^monitor, :process, ^above, _killed}
    assert_receive {:shifu, _id, {:entry, %{line: ^second, type: :assigns_changed}}}
  end

  test "a notice of a fork says which one it is of", context do
    change = fn state, entry ->
      if state.line != "main" and entry.type == :assigns_changed,
        do: %{state | run: nil},
        else: state
    end

    processes = {Starting, fun: fn -> Agent.start_link(fn -> nil end) end}
    session = open(context, plugins: [{Looping, apply_entry: change}, processes])
    :ok = Shifu.subscribe(session)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = on(session, first, {:take, Entry.assigns_changed(%{a: 1})})

    assert_receive {:shifu, _id, {:fork, ^first, {:ignored_change, Looping, [:run]}}}
  end

  test "a fork has a time limit, which counts on when it starts again", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a", timeout: 1_000)
    waiting("a")
    first = name(context, "f1")
    Process.exit(process(context, :thread, first), :kill)

    assert run_of(context, "f1") == {:error, :timeout}
  end

  test "a fork that is to stop twice reports why it was first", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    thread = process(context, :thread, name(context, "f1"))
    # So the second one is there before it can report.
    :ok = :sys.suspend(thread)
    :ok = stop(session, "s1", call(context, "f1"))
    send(thread, {:time_limit, DateTime.utc_now()})
    :ok = :sys.resume(thread)

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "the Loop says what a fork concludes with", context do
    propose = fn state ->
      if state.line != "main" and state.run != nil,
        do: {:fail, :down},
        else: :pass
    end

    session = start(context, plugins: [{Looping, propose: propose}], toolbox: context.toolbox)
    :ok = fork(session, "f1", "anything")

    assert run_of(context, "f1") == {:error, :down}
  end

  test "a fork whose Run is stopped concludes with that", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")

    :ok = stop(session, "s1", :run, name(context, "f1"))

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "what is sent to a fork before it has its text waits", context do
    session = open(context, plugins: [slow(context.owner)])
    :ok = fork(session, "f1", "wait a")
    assert_receive {:asking, pipeline}
    first = name(context, "f1")

    assert %{state: :starting} = status(session, first)
    stopped = Task.async(fn -> stop(session, "s1", :run, first) end)

    await(fn ->
      waiting = :sys.get_state(process(context, :thread, first)).runtime.asked
      :queue.any(&match?(%{about: {:request, {:stop, _entry}}}, &1), waiting)
    end)

    send(pipeline, {:answer, :ok})

    assert Task.await(stopped) == :ok
    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a fork whose text is refused ends with that", context do
    session = open(context, plugins: [slow(context.owner)])
    :ok = fork(session, "f1", "wait a")
    assert_receive {:asking, pipeline}
    send(pipeline, {:answer, {:deny, :rude}})

    assert run_of(context, "f1") == {:error, {:rejected, :rude}}
  end

  test "a text that a plugin breaks on is told again", context do
    session = open(context, plugins: [slow(context.owner)])
    :ok = fork(session, "f1", "wait a")
    assert_receive {:asking, pipeline}
    Process.exit(pipeline, :kill)
    assert_receive {:asking, again}
    send(again, {:answer, :ok})

    waiting("a")
  end

  test "a fork that is stopped while it is told ends", context do
    session = open(context, plugins: [slow(context.owner)])
    :ok = fork(session, "f1", "wait a")
    assert_receive {:asking, pipeline}
    :ok = stop(session, "s1", call(context, "f1"))
    send(pipeline, {:answer, {:deny, :late}})

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a fork that is stopped while its Run opens stops that", context do
    session = open(context, plugins: [slow(context.owner)])
    :ok = fork(session, "f1", "wait a")
    assert_receive {:asking, pipeline}
    :ok = stop(session, "s1", call(context, "f1"))
    send(pipeline, {:answer, :ok})

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a fork that is stopped before it opened its line never does", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    :ok = stop(session, "s1", call(context, "f1"))

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "what a fork has reported is taken once, also if the line breaks before that", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    {tool, _context} = waiting("a")
    first = name(context, "f1")
    main = process(context, :thread, "main")
    :ok = :sys.suspend(main)
    send(tool, {:say, "found"})
    await(fn -> reported?(context, first) end)

    Process.exit(main, :kill)
    assert {:ok, _value} = run_of(context, "f1")
    # It is read from the Tape, so the fork isn't started for that.
    assert Shifu.status(session).forks == %{first => %{state: :idle}}
  end

  test "a fork doesn't rewind while it runs", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")

    assert on(session, first, {:rewind, Entry.thread_rewound({"main", 1}, "r1")}) ==
             {:error, :busy}
  end

  test "a plugin can't open a fork", context do
    propose = fn state ->
      if state.run != nil and state.line == "main",
        do: {:ok, [Entry.fork_requested(%{text: "hi", from: nil}, [])]},
        else: :pass
    end

    session = start(context, plugins: [{Looping, propose: propose}], toolbox: context.toolbox)
    :ok = Shifu.subscribe(session)
    :ok = input(session, "main", "m1", "hi")
    rest(context)

    refute Enum.any?(tape(context), &(&1.type == :call_requested))
  end

  test "a fork goes on from before the list changed, with the list of now", context do
    session = open(context)
    :ok = input(session, "main", "m1", "hi")
    before = Shifu.status(session).position
    :ok = Shifu.add_plugin(session, {Looping, []})

    :ok = fork(session, "f1", "wait a", from: before)
    waiting("a")

    assert Enum.any?(line(context, name(context, "f1")), &(&1.type == :plugins_changed))
  end

  test "a fork keeps its list when the application has another one", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = Shifu.close_session(context.id)

    session = open(context, plugins: [{Looping, []}])
    {tool, _context} = waiting("a")
    send(tool, {:say, "from a"})

    assert run_of(context, "f1") == {:ok, "from a"}
    refute Enum.any?(line(context, first), &(&1.type == :plugins_changed))
    assert %{position: {"main", _number}} = Shifu.status(session)
  end

  test "a stop that a fork didn't get to before a restart cancels its call", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    :ok = :sys.suspend(process(context, :thread, name(context, "f1")))
    :ok = stop(session, "s1", call(context, "f1"))
    :ok = Shifu.close_session(context.id)

    _session = open(context)

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a fork that can't read the Tape to open its line tries again", context do
    session = open(context)
    :ok = :sys.suspend(process(context, :forks, "main"))
    asked = Task.async(fn -> fork(session, "f1", "wait a") end)
    assert Task.await(asked) == :ok
    # The first read is the one of the new line, the next that of what it forks from.
    faults = context.faults
    after_load = fn -> FaultyTape.break(faults, :read, :error) end
    FaultyTape.break(faults, :read, {:after, after_load})
    :ok = :sys.resume(process(context, :forks, "main"))

    waiting("a")
  end

  test "a fork waits while the Forks of its line are gone", context do
    session = open(context)
    supervisor = process(context, :session, "main")
    :ok = Supervisor.terminate_child(supervisor, :forks)
    :ok = fork(session, "f1", "wait a")
    refute_received {:waiting, "a", _pid, _context}
    {:ok, _pid} = Supervisor.restart_child(supervisor, :forks)

    waiting("a")
  end

  test "lines that find they have missed something read the Tape again", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    :ok = fork(session, "f2", "wait b")
    waiting("a")
    waiting("b")
    [first, second] = [name(context, "f1"), name(context, "f2")]
    rest(context)

    # An entry of the main line that nobody has been told of.
    last = length(line(context, "main"))
    missed = Entry.assigns_changed(%{missed: true})
    entry = Entry.put_position(missed, {"main", last + 1}, DateTime.utc_now())
    :ok = Tape.append(context.tape, "main", last, [entry])
    crash(context)
    assert %{assigns: %{missed: true}} = Shifu.status(session)

    _refused = on(session, first, {:take, Entry.assigns_changed(%{a: 1})})
    # One of them may still be reading.
    await(fn -> on(session, second, {:take, Entry.assigns_changed(%{b: 1})}) == :ok end)
    await(fn -> match?(%{assigns: %{b: 1}}, status(session, second)) end)
  end

  test "a line that can't read the Tape says so to who asks a fork", context do
    session = open(context)
    :ok = fork(session, "f1", "wait a")
    waiting("a")
    rest(context)
    fork = name(context, "f1")
    # The next thread finds the list of plugins, and nothing after that.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
    for _time <- 1..20, do: FaultyTape.break(context.faults, :read, :error)
    old = thread(context)
    Process.exit(old, :kill)
    await(fn -> thread(context) not in [nil, old] end)
    await(fn -> status(session, fork) == {:error, :storage_down} end)
  end

  test "a time limit for a call that is over says nothing", context do
    session = open(context)
    send(process(context, :thread, "main"), {:fork_timeout, "99", {"main", 99}})
    send(process(context, :thread, "main"), {:fork_timeout, "99", :all})

    assert %{state: :ready} = Shifu.status(session)
  end

  test "the supervisor of a fork is started once", context do
    _session = open(context)
    args = fn -> %{text: "x", from: nil} end

    opts = [
      id: context.id,
      tape: context.tape,
      line: "77",
      fork: %{parent: context.id, call: {"main", 77}, args: args},
      given: fn -> %{} end,
      snapshot_every: 100,
      max_proposals: 100,
      max_run_restarts: 5,
      leftover_timeout: 5_000
    ]

    assert {:ok, pid} = Forks.start(context.id, opts)
    assert Forks.start(context.id, opts) == {:ok, pid}

    assert {:error, {%KeyError{}, _stacktrace}} =
             Forks.start(context.id, Keyword.delete(opts, :id))

    assert Forks.start({context.id, "none"}, opts) == :unavailable
    over = Process.monitor(pid)
    assert Forks.stop(pid) == :ok
    assert_receive {:DOWN, ^over, :process, ^pid, _reason}
    assert Forks.stop(pid) == :ok
  end

  # Answers whoever has it start a fork.
  defmodule Answers do
    use GenServer

    @impl GenServer
    def init(answer), do: {:ok, answer}

    @impl GenServer
    def handle_call({:start_child, _child}, _from, answer), do: {:reply, answer, answer}
  end

  test "a fork that was killed as it started may be tried again", context do
    killed = {:shutdown, {:failed_to_start_child, Shifu.Kernel.Thread, :killed}}

    for {reason, answer} <- [
          {killed, {:killed, killed}},
          {:killed, {:killed, :killed}},
          {:no, {:error, :no}}
        ] do
      line = {context.id, inspect(reason)}
      name = Names.via({:forks, line})

      start_link_supervised!(%{
        id: name,
        start: {GenServer, :start_link, [Answers, {:error, reason}, [name: name]]}
      })

      assert Forks.start(line, id: context.id, line: "1") == answer
    end
  end

  test "a fork that is killed again and again has its call fail", context do
    session = open(context)
    line = Names.whereis({:session, context.id})
    name = {:forks, context.id}
    forks = Names.whereis(name)
    {id, _pid, _type, _modules} = List.keyfind(Supervisor.which_children(line), forks, 1)
    :ok = Supervisor.terminate_child(line, id)

    start_link_supervised!(%{
      id: name,
      start: {GenServer, :start_link, [Answers, {:error, :killed}, [name: Names.via(name)]]}
    })

    :ok = fork(session, "f1", "hi")
    await(fn -> outcome(context, "f1") end)
    assert outcome(context, "f1") == {:error, {:exit, "killed"}}
    assert %{state: :ready} = Shifu.status(session)
  end

  test "a fork that is gone with nothing left to have started it isn't what broke", context do
    forks = %LineForks{session_id: context.id, line: "main"}
    process = %{pid: self(), monitor: make_ref(), forks: nil, told: [], ended?: false}

    assert {:ended, %{up: up}} = LineForks.gone(%{forks | up: %{"1" => process}}, "1")
    assert up == %{}

    assert {:broke, _forks} =
             LineForks.gone(%{forks | up: %{"1" => %{process | forks: self()}}}, "1")
  end
end
