defmodule Shifu.CloseForkTest do
  @moduledoc "A fork is closed after all below it, and each of them has that on its own line."

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Storage
  alias Shifu.Session
  alias Shifu.SmallForking

  setup context do
    on_exit(fn -> assert Shifu.ForkRules.problems(Forked.tape(context)) == [] end)
    %{toolbox: Forked.toolbox(self())}
  end

  defp options(context), do: [plugins: Forked.plugins(), toolbox: context.toolbox]
  defp open(context), do: start(context, options(context))

  defp restart(context) do
    :ok = Shifu.close_session(context.id)
    start_again(context, options(context))
  end

  # A fork of `line` that has answered.
  defp idle(context, session, id, line) do
    :ok = fork_and_wait(session, id, id: id, line: line, meta: %{wake: false})
    assert {:ok, _text} = await(fn -> Forked.outcome(context, id) end)
    at_rest(context)
    Forked.name(context, id)
  end

  # Each thread knows all that is on the Tape, and no line has anything to do.
  defp at_rest(context) do
    await(fn ->
      tips = Map.new(Forked.tape(context), &Entry.position/1)
      threads = for {line, _last} <- tips, pid = thread_of(context, line), do: pid

      Enum.all?(threads, fn thread ->
        %{runtime: %{kernel: %{lines: lines, session: session}}} = :sys.get_state(thread)
        lines.last == tips and not Lines.running?(lines, "main") and not Session.open?(session)
      end)
    end)
  end

  # Three idle forks, each opened from the one before it, and the lowest last.
  defp tree(context, session) do
    for id <- ["a", "b", "c"], reduce: ["main"] do
      [above | _others] = lines -> [idle(context, session, id, above) | lines]
    end
    |> Enum.drop(-1)
    |> Enum.reverse()
  end

  defp works(session, line, name) do
    {:ok, ref} = Shifu.push(session, {:user, "wait #{name}"}, id: name, line: line)
    assert Shifu.await_reply(ref) == :ok
    assert_receive {:waiting, ^name, model, _context}
    Process.monitor(model)
    model
  end

  defp closed(context, line),
    do: for(%{type: :fork_closed} = entry <- Forked.line(context, line), do: entry)

  defp reasons(context, lines),
    do: for(line <- lines, entry <- closed(context, line), do: entry.data.reason)

  defp from_the_lowest_up?(context, lines) do
    times = for line <- Enum.reverse(lines), entry <- closed(context, line), do: entry.written_at
    length(times) == length(lines) and times == Enum.sort(times, DateTime)
  end

  defp thread_of(context, line), do: Names.whereis({:thread, Names.line(context.id, line)})
  defp supervisor_of(context, line), do: Names.whereis({:session, Names.line(context.id, line)})

  # As if the power was cut, also for who writes just now.
  defp cut(context, writer) do
    for pid <- [Names.whereis({:session, context.id}), writer] do
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
    end
  end

  # The first entries of a line that isn't one of those wait until the test lets them be written.
  defp hold_new(context, lines, test) do
    new? = fn [_id, line, _last, _new, _opts] -> line not in lines end

    FaultyTape.break_if(context.faults, :append, new?, fn _id, line, _last, _new, _opts ->
      send(test, {:opens, line, self()})
      receive(do: (:go_on -> :ok))
    end)
  end

  # The next write of that line waits until the test lets it go on.
  defp hold(%{faults: faults}, line) do
    test = self()

    FaultyTape.break_if(faults, :append, &match?([_id, ^line | _others], &1), fn _id,
                                                                                 _line,
                                                                                 _last,
                                                                                 _new,
                                                                                 _opts ->
      send(test, {:writes, line, self()})
      receive(do: (:go_on -> :ok))
    end)
  end

  defp asks?(thread, pid) do
    {:messages, messages} = Process.info(thread, :messages)
    Enum.any?(messages, &match?({:"$gen_call", {^pid, _tag}, _question}, &1))
  end

  # As on a storage that is slow: the first entries of a line that isn't one of those are written
  # once the test calls the function that it gets, also if nobody waits for that any more.
  defp write_late(context, lines, test) do
    new? = fn [_id, line, _last, _new, _opts] -> line not in lines end

    late = fn id, line, last, new, opts ->
      {adapter, opts} = FaultyTape.under(opts)
      writer = self()

      write = fn ->
        written = adapter.append(id, line, last, new, opts)
        send(writer, :too_late)
        written
      end

      send(test, {:writes, line, write})
      receive(do: (:too_late -> {:error, :timeout}))
    end

    FaultyTape.break_if(context.faults, :append, new?, {:instead, late})
  end

  # As it would be without room for more processes.
  defp start_no_forks(context),
    do: :ok = Supervisor.terminate_child(Names.whereis({:session, context.id}), :forks)

  test "each writes that itself, after those below it, and what is at work is stopped", context do
    session = open(context)
    lines = [outer, _middle, inner] = tree(context, session)
    model = works(session, inner, "on")

    # None has to be ended by the line above, which would take 5 seconds.
    closing = Task.async(fn -> Shifu.close_fork(session, outer) end)
    assert Task.yield(closing, 2_000) == {:ok, :ok}
    assert_receive {:DOWN, _monitor, :process, ^model, _reason}
    assert from_the_lowest_up?(context, lines)
    assert reasons(context, lines) == [:closed, :closed, :closed]
    assert %{data: %{outcome: :cancelled}} = Enum.at(Forked.line(context, inner), -2)
  end

  test "one line writes that for all that have no processes, and starts none", context do
    session = open(context)
    lines = [outer | _below] = tree(context, session)
    session = restart(context)
    start_no_forks(context)

    assert Shifu.close_fork(session, outer) == :ok
    assert from_the_lowest_up?(context, lines)
  end

  test "a line still answers while it writes that for many", context do
    session = open(context)
    lines = [outer, _middle, inner] = tree(context, session)
    session = restart(context)
    hold(context, inner)
    hold(context, outer)

    closing = Task.async(fn -> Shifu.close_fork(session, outer) end)
    assert_receive {:writes, ^inner, writer}
    asking = Task.async(fn -> Shifu.call_state(session, Lines.opening(outer)) end)
    # Its question waits for the thread, which writes.
    await(fn -> asks?(writer, asking.pid) end)
    send(writer, :go_on)
    assert_receive {:writes, ^outer, ^writer}
    assert {:ok, {:ok, _text}} = Task.await(asking)

    send(writer, :go_on)
    assert Task.await(closing) == :ok
    assert from_the_lowest_up?(context, lines)
  end

  test "a fork with processes writes that for those below it that have none", context do
    session = open(context)
    lines = [outer, middle, _inner] = tree(context, session)
    session = restart(context)
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1", line: outer)
    assert Shifu.await_reply(ref) == :ok
    at_rest(context)
    assert thread_of(context, outer) != nil
    assert thread_of(context, middle) == nil

    assert Shifu.close_fork(session, outer) == :ok
    assert from_the_lowest_up?(context, lines)
  end

  test "nothing comes after that on the line, also if it was at work", context do
    session = open(context)
    fork = idle(context, session, "a", "main")
    model = works(session, fork, "on")

    # As the line above does for one that it takes for dead.
    last = length(Forked.line(context, fork))
    closed = Entry.fork_closed(:closed, [])
    closed = Entry.put_position(closed, {fork, last + 1}, DateTime.utc_now())
    :ok = Storage.append(context.tape, fork, last, [closed])

    # It finds out as it goes on, and is ended.
    thread = Process.monitor(thread_of(context, fork))
    send(model, {:say, "done"})
    assert_receive {:DOWN, ^thread, :process, _pid, :shutdown}
    assert List.last(Forked.line(context, fork)) == closed
  end

  test "a rewind is the reason for all of them", context do
    session = open(context)
    lines = tree(context, session)

    assert Shifu.rewind(session, "r1", {"main", 0}) == :ok
    await(fn -> from_the_lowest_up?(context, lines) end)
    assert reasons(context, lines) == [:rewound, :rewound, :rewound]
  end

  test "a rewind closes those without processes as well", context do
    session = open(context)
    lines = tree(context, session)
    session = restart(context)
    start_no_forks(context)

    assert Shifu.rewind(session, "r1", {"main", 0}) == :ok
    await(fn -> from_the_lowest_up?(context, lines) end)
    assert reasons(context, lines) == [:rewound, :rewound, :rewound]
  end

  test "those below one that broke didn't break, and say which calls waited for them", context do
    session = open(context)
    lines = [outer, middle, inner] = tree(context, session)
    :ok = fork_and_wait(session, "wait d", id: "d", line: inner)
    assert_receive {:waiting, "d", _model, _context}
    lowest = Forked.name(context, "d")
    await(fn -> Shifu.status(session, line: lowest).run end)

    Process.exit(supervisor_of(context, outer), :kill)
    await(fn -> from_the_lowest_up?(context, Enum.concat(lines, [lowest])) end)

    assert [{:failed, _reason}] = reasons(context, [outer])
    assert reasons(context, [middle, inner, lowest]) == [:closed, :closed, :closed]
    assert [%{data: %{calls: [call]}}] = closed(context, lowest)
    assert Lines.child(call) == lowest
    assert [%{data: %{calls: []}}] = closed(context, middle)
  end

  test "one that doesn't close in time is closed with all below it by the line above", context do
    session = open(context)
    lines = [outer, middle, _inner] = tree(context, session)
    stuck = thread_of(context, middle)
    :ok = :sys.suspend(stuck)
    gone = Process.monitor(stuck)
    closing = Task.async(fn -> Shifu.close_fork(session, outer) end)
    above = thread_of(context, outer)

    await(fn -> match?(%{runtime: %{forks: %{ending: :closed}}}, :sys.get_state(above)) end)
    # As if the 5 seconds it has were over.
    send(above, {:fork_timeout, middle, :close})
    assert_receive {:DOWN, ^gone, :process, _pid, _reason}
    assert Task.await(closing) == :ok
    assert from_the_lowest_up?(context, lines)
  end

  test "what is cut off halfway leaves those above open, and can be done again", context do
    session = open(context)
    lines = [outer, middle, inner] = tree(context, session)
    session = restart(context)
    test = self()

    FaultyTape.after_group(context.faults, 1, fn ->
      send(test, {:one_is_closed, self()})
      Process.sleep(:infinity)
    end)

    spawn(fn -> Shifu.close_fork(session, outer) end)
    assert_receive {:one_is_closed, writer}
    cut(context, writer)

    session = start_again(context, options(context))
    assert Enum.sort(Map.keys(Shifu.status(session).forks)) == [outer, middle]
    assert Shifu.status(session, line: inner) == {:rejected, :fork_closed}
    assert Shifu.close_fork(session, outer) == :ok
    assert from_the_lowest_up?(context, lines)
  end

  test "a rewind that is cut off halfway has the rest closed after the restart", context do
    session = open(context)
    lines = [_outer, middle, inner] = tree(context, session)
    session = restart(context)
    test = self()

    FaultyTape.break_if(context.faults, :append, &match?([_id, "main" | _others], &1), fn _id,
                                                                                          _line,
                                                                                          _last,
                                                                                          _new,
                                                                                          _opts ->
      :ok
    end)

    FaultyTape.after_group(context.faults, 1, fn ->
      send(test, {:one_is_closed, self()})
      Process.sleep(:infinity)
    end)

    spawn(fn -> Shifu.rewind(session, "r1", {"main", 0}) end)
    assert_receive {:one_is_closed, writer}
    assert [_one] = closed(context, inner)
    assert closed(context, middle) == []
    cut(context, writer)

    _session = start_again(context, options(context))
    await(fn -> from_the_lowest_up?(context, lines) end)
    assert reasons(context, lines) == [:rewound, :rewound, :rewound]
  end

  test "a tool that closes a fork and is cut off halfway goes on after the restart", context do
    options = Keyword.update!(options(context), :plugins, &[SmallForking | &1])
    session = start(context, options)
    lines = [outer, middle, inner] = tree(context, session)
    :ok = Shifu.close_session(context.id)
    session = start_again(context, options)
    test = self()

    of_middle? = fn [_id, line, _last, _new, _opts] -> line == middle end

    FaultyTape.break_if(context.faults, :append, of_middle?, fn _id, _line, _last, _new, _opts ->
      send(test, {:one_is_closed, self()})
      Process.sleep(:infinity)
    end)

    {:ok, _ref} = Shifu.push(session, {:call, "close_fork", %{"line" => outer}}, id: "c1")

    assert_receive {:one_is_closed, writer}
    assert [_one] = closed(context, inner)
    cut(context, writer)

    _session = start_again(context, options)
    await(fn -> from_the_lowest_up?(context, lines) end)
    assert reasons(context, lines) == [:closed, :closed, :closed]
  end

  test "what one below has written right before the one above it broke isn't missed", context do
    session = open(context)
    outer = idle(context, session, "a", "main")
    hold_new(context, ["main", outer], self())
    :ok = fork_and_wait(session, "b", id: "b", line: outer)
    assert_receive {:opens, inner, writer}
    :ok = :sys.suspend(thread_of(context, outer))
    send(writer, :go_on)
    # After that it writes nothing any more that could come in between.
    await(fn -> match?(%{type: :fork_reported}, List.last(Forked.line(context, inner))) end)

    log =
      capture_log(fn ->
        Process.exit(supervisor_of(context, outer), :kill)
        await(fn -> from_the_lowest_up?(context, [outer, inner]) end)
      end)

    # Other tests log at the same time.
    refute log =~ "can't write to the Tape of #{context.id}"
  end

  test "one that was about to begin as the one above it broke stays closed if it begins",
       context do
    session = open(context)
    outer = idle(context, session, "a", "main")
    middle = idle(context, session, "b", outer)
    write_late(context, ["main", outer, middle], self())
    :ok = fork_and_wait(session, "c", id: "c", line: middle)
    assert_receive {:writes, inner, write}

    # The main line doesn't hear of that, so it has to read it before it hears that the middle
    # one is closed. Until then nothing is to begin: that would wait for the late write.
    :ok = :sys.suspend(thread_of(context, outer))
    assert Shifu.assign(session, :late, 1, line: middle) == :ok

    Process.exit(supervisor_of(context, outer), :kill)
    await(fn -> from_the_lowest_up?(context, [outer, middle]) end)
    assert write.() == :ok
    assert [%{type: :fork_started} | _others] = Forked.line(context, inner)

    session = restart(context)
    refute is_map_key(Shifu.status(session), :forks)
    assert Shifu.rewind(session, "r1", {"main", 0}) == :ok
  end
end
