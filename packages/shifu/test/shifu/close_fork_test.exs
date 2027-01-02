defmodule Shifu.CloseForkTest do
  @moduledoc "A fork is closed after all below it, and each of them has that on its own line."

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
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
    at_rest(session, line)
    Forked.name(context, id)
  end

  defp at_rest(session, line) do
    await(fn ->
      match?(%{run: nil, calls: calls} when calls == %{}, Shifu.status(session, line: line))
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
    FaultyTape.break(context.faults, :append, fn _id, line, _last, _new, _opts ->
      if line in lines do
        hold_new(context, lines, test)
      else
        send(test, {:opens, line, self()})
        receive(do: (:go_on -> :ok))
      end
    end)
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

  test "a fork with processes writes that for those below it that have none", context do
    session = open(context)
    lines = [outer, middle, _inner] = tree(context, session)
    session = restart(context)
    {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: "m1", line: outer)
    assert Shifu.await_reply(ref) == :ok
    at_rest(session, outer)
    assert thread_of(context, outer) != nil
    assert thread_of(context, middle) == nil

    assert Shifu.close_fork(session, outer) == :ok
    assert from_the_lowest_up?(context, lines)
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

    FaultyTape.break(context.faults, :append, fn _id, "main", _last, _new, _opts -> :ok end)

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

    hold = fn _id, line, _last, _new, _opts ->
      if line == middle do
        send(test, {:one_is_closed, self()})
        Process.sleep(:infinity)
      end
    end

    # More than are written before the one that it is for.
    for _group <- 1..10, do: FaultyTape.break(context.faults, :append, hold)
    {:ok, _ref} = Shifu.push(session, {:call, "close_fork", %{"line" => outer}}, id: "c1")

    assert_receive {:one_is_closed, writer}
    assert [_one] = closed(context, inner)
    cut(context, writer)
    :ok = Agent.update(context.faults, fn _rest -> [] end)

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
    await(fn -> Forked.line(context, inner) != [] end)

    log =
      capture_log(fn ->
        Process.exit(supervisor_of(context, outer), :kill)
        await(fn -> from_the_lowest_up?(context, [outer, inner]) end)
      end)

    refute log =~ "can't write to the Tape"
  end
end
