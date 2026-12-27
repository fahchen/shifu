defmodule Shifu.UnwrittenStopTest do
  @moduledoc "A stop has to work, also while the storage doesn't."

  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names

  # Starts a Session that has these tools called. Each tells the test
  # that it runs, and waits.
  defp run(context, names) do
    agent = start(context, options(names))
    :ok = Shifu.send_input(agent, "m1", "go")
    agent
  end

  defp options(names) do
    test = self()

    run = fn _args, context ->
      send(test, {:running, context.call_id, self()})
      receive(do: ({:return, result} -> result))
    end

    calls = for name <- names, do: {name, %{}, []}
    toolbox = %{"a" => [run: run], "b" => [run: run], "server" => [run: run, background: true]}
    [plugins: [{Caller, calls: calls}], toolbox: toolbox]
  end

  defp running(id) do
    assert_receive {:running, ^id, pid}, 2_000
    pid
  end

  # Something else can't be written, and then the Tape can't be read for a while.
  defp break(context, agent, reads \\ 4) do
    FaultyTape.break(context.faults, :append, :error)
    for _time <- 1..reads, do: FaultyTape.break(context.faults, :read, :error)
    assert {:error, _reason} = Shifu.append(agent, "a1", Entry.custom("note", nil))
    assert %{state: :rebuilding} = Shifu.status(agent)
  end

  defp outcomes(context) do
    for %{type: :call_finished, data: data} <- entries(context), into: %{} do
      {data.call_id, {data.outcome, data.value}}
    end
  end

  defp stops(context), do: for(%{type: :stop_requested, data: data} <- entries(context), do: data)
  # The agent hears that it is written after the Tape has it.
  defp finished(context) do
    await(fn -> List.last(types(context)) == :run_finished end)
    rest(context)
  end

  for fault <- [:error, :exit, :lost_answer] do
    test "it ends the tool at once, and is written later, after #{fault}", context do
      agent = run(context, ["a"])
      worker = running(2)
      FaultyTape.break(context.faults, :append, unquote(fault))
      assert {:error, _reason} = Shifu.stop(agent, "s1", :run)
      refute Process.alive?(worker)

      finished(context)

      assert types(context) ==
               [:input_received, :call_requested, :stop_requested, :call_finished, :run_finished]

      assert outcomes(context) == %{2 => {:cancelled, nil}}
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert Shifu.send_input(agent, "m2", "again") == :ok
      assert running(7)
    end
  end

  test "it ends the tool while the Session can't be computed", context do
    agent = run(context, ["a"])
    worker = running(2)
    break(context, agent)
    assert Shifu.stop(agent, "s1", :run) == {:error, :rebuilding}
    refute Process.alive?(worker)

    # Asked again and again, as an application should.
    assert Shifu.stop(agent, "s1", :run) == {:error, :rebuilding}
    finished(context)
    assert [%{stop_id: "s1", target: :run}] = stops(context)
    assert outcomes(context) == %{2 => {:cancelled, nil}}
  end

  test "it may be written twice without an ID, which changes nothing", context do
    agent = run(context, ["a"])
    running(2)
    FaultyTape.break(context.faults, :append, :lost_answer)
    assert {:error, _reason} = Shifu.stop(agent, nil, :run)
    finished(context)
    assert [_written, _again] = stops(context)
    assert outcomes(context) == %{2 => {:cancelled, nil}}
    assert Shifu.status(agent).run == nil
  end

  test "asked again without an ID while the Tape can't be read, it is written once", context do
    agent = run(context, ["a"])
    running(2)
    break(context, agent)
    for _time <- 1..3, do: assert(Shifu.stop(agent, nil, :run) == {:error, :rebuilding})
    finished(context)
    assert [_once] = stops(context)
  end

  test "it leaves alone what is in the background", context do
    agent = run(context, ["server", "a"])
    server = running(2)
    worker = running(4)
    break(context, agent)
    assert Shifu.stop(agent, "s1", :run) == {:error, :rebuilding}
    refute Process.alive?(worker)
    assert Process.alive?(server)
    finished(context)
    send(server, {:return, {:ok, "bye"}})
    await(fn -> map_size(outcomes(context)) == 2 end)
    assert outcomes(context) == %{2 => {:ok, "bye"}, 4 => {:cancelled, nil}}
  end

  test "it leaves alone what may have moved there", context do
    agent = run(context, ["a", "b"])
    moved = running(2)
    worker = running(3)
    for _time <- 1..3, do: FaultyTape.break(context.faults, :read, :error)
    FaultyTape.break(context.faults, :append, :lost_answer)
    assert {:error, _reason} = Shifu.background(agent, 2)
    assert Shifu.stop(agent, "s1", :run) == {:error, :rebuilding}
    refute Process.alive?(worker)
    finished(context)
    send(moved, {:return, {:ok, 1}})
    await(fn -> outcomes(context) == %{2 => {:ok, 1}, 3 => {:cancelled, nil}} end)
  end

  test "it can be for one call", context do
    agent = run(context, ["a", "b"])
    worker = running(2)
    other = running(3)
    break(context, agent)
    assert Shifu.stop(agent, "s1", 2) == {:error, :rebuilding}
    refute Process.alive?(worker)
    send(other, {:return, {:ok, 1}})
    finished(context)
    assert outcomes(context) == %{2 => {:cancelled, nil}, 3 => {:ok, 1}}
    assert %{data: %{reason: :done}} = List.last(entries(context))
  end

  test "a result that was there first is written as it is", context do
    agent = run(context, ["a", "b"])
    worker = running(2)
    other = running(3)
    break(context, agent)
    send(worker, {:return, {:ok, 1, assigns: %{a: 1}}})
    done = fn -> match?({_pid, {_deadline, :done}}, Names.lookup({:call, context.id, 2})) end
    await(done)
    assert Shifu.stop(agent, "s1", :run) == {:error, :rebuilding}
    refute Process.alive?(other)
    finished(context)
    assert outcomes(context) == %{2 => {:ok, 1}, 3 => {:cancelled, nil}}
    assert Shifu.status(agent).assigns == %{a: 1}
  end

  test "it is kept until the Tape works, however often that breaks", context do
    agent = run(context, ["a", "b"])
    running(2)
    running(3)
    break(context, agent, 2)
    assert Shifu.stop(agent, "s1", 2) == {:error, :rebuilding}
    assert Shifu.stop(agent, "s2", :run) == {:error, :rebuilding}
    # Those are the first two tries to write them.
    for _time <- 1..2, do: FaultyTape.break(context.faults, :append, :error)
    finished(context)
    assert Enum.sort(for %{stop_id: id} <- stops(context), do: id) == ["s1", "s2"]
    assert outcomes(context) == %{2 => {:cancelled, nil}, 3 => {:cancelled, nil}}
  end

  test "it is forgotten if the agent crashes, and works when it is sent again", context do
    agent = run(context, ["a"])
    running(2)
    break(context, agent)
    assert Shifu.stop(agent, "s1", :run) == {:error, :rebuilding}
    crash(context)
    # The process is gone, and nobody knows any more that this was wanted.
    await(fn -> outcomes(context) == %{2 => {:unknown, :lost}} end)
    assert Shifu.stop(agent, "s1", :run) == :ok
    assert [%{stop_id: "s1"}] = stops(context)
  end

  test "an agent that never read the Tape ends one call at once, and a Run later", context do
    agent = run(context, ["a", "b"])
    worker = running(2)
    other = running(3)
    for _time <- 1..5, do: FaultyTape.break(context.faults, :read, :error)
    crash(context)
    assert Shifu.stop(agent, "s1", 2) == {:error, :rebuilding}
    refute Process.alive?(worker)
    assert Shifu.stop(agent, "s2", :run) == {:error, :rebuilding}
    assert Process.alive?(other)
    finished(context)
    refute Process.alive?(other)
    assert outcomes(context) == %{2 => {:cancelled, nil}, 3 => {:cancelled, nil}}
  end
end
