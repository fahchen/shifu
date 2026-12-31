defmodule Shifu.UnwrittenStopTest do
  @moduledoc "A stop has to work, also while the storage doesn't."

  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape

  # Starts a Session that has these tools called. Each tells the test
  # that it runs, and waits.
  defp run(context, names) do
    session = start(context, options(names))
    :ok = send_and_wait(session, "m1", "go")
    session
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
  defp break(context, session, reads \\ 4) do
    FaultyTape.break(context.faults, :append, :error)
    for _time <- 1..reads, do: FaultyTape.break(context.faults, :read, :error)
    assert {:error, _reason} = Shifu.append(session, "a1", Entry.custom_recorded("note", nil))
    assert %{state: :storage_down} = Shifu.status(session)
  end

  defp finished_calls(context) do
    for %{type: :call_finished, data: data} <- entries(context), into: %{} do
      {data.call_id, {data.outcome, data.value}}
    end
  end

  defp stops(context), do: for(%{type: :stop_requested, data: data} <- entries(context), do: data)
  # The thread hears that it is written after the Tape has it.
  defp finished(context) do
    await(fn ->
      without_pause(context)
      List.last(types(context)) == :run_finished
    end)

    rest(context)
  end

  # The pause before the Tape is read again grows with each failure.
  defp without_pause(context),
    do: :sys.replace_state(thread(context), &put_in(&1.runtime.failures, 0))

  for fault <- [:error, :exit, :lost_answer] do
    test "it ends the tool at once, and is written later, after #{fault}", context do
      session = run(context, ["a"])
      worker = running({"main", 4})
      FaultyTape.break(context.faults, :append, unquote(fault))
      assert {:error, _reason} = Shifu.stop(session, "s1", :run)
      await(fn -> not Process.alive?(worker) end)

      finished(context)

      assert types(context) ==
               [
                 :run_started,
                 :input_received,
                 :call_requested,
                 :stop_requested,
                 :call_finished,
                 :run_finished
               ]

      assert finished_calls(context) == %{{"main", 4} => {:cancelled, nil}}
      assert Shifu.stop(session, "s1", :run) == :ok
      assert send_and_wait(session, "m2", "again") == :ok
      assert running({"main", 10})
    end
  end

  test "it ends the tool while the Session can't be computed", context do
    session = run(context, ["a"])
    worker = running({"main", 4})
    break(context, session)
    assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
    await(fn -> not Process.alive?(worker) end)

    # Asked again and again, as an application should.
    assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
    finished(context)
    assert [%{stop_id: "s1", target: :run}] = stops(context)
    assert finished_calls(context) == %{{"main", 4} => {:cancelled, nil}}
  end

  test "it may be written twice without an ID, which changes nothing", context do
    session = run(context, ["a"])
    running({"main", 4})
    FaultyTape.break(context.faults, :append, :lost_answer)
    assert {:error, _reason} = Shifu.stop(session, nil, :run)
    finished(context)
    assert [_written, _again] = stops(context)
    assert finished_calls(context) == %{{"main", 4} => {:cancelled, nil}}
    assert Shifu.status(session).run == nil
  end

  test "asked again without an ID while the Tape can't be read, it is written once", context do
    session = run(context, ["a"])
    running({"main", 4})
    break(context, session)
    for _time <- 1..3, do: assert(Shifu.stop(session, nil, :run) == {:error, :storage_down})
    finished(context)
    assert [_once] = stops(context)
  end

  test "it leaves alone what is in the background", context do
    session = run(context, ["server", "a"])
    server = running({"main", 4})
    worker = running({"main", 6})
    break(context, session)
    assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
    await(fn -> not Process.alive?(worker) end)
    assert Process.alive?(server)
    finished(context)
    send(server, {:return, {:ok, "bye"}})
    await(fn -> map_size(finished_calls(context)) == 2 end)

    assert finished_calls(context) == %{
             {"main", 4} => {:ok, "bye"},
             {"main", 6} => {:cancelled, nil}
           }
  end

  test "it leaves alone what may have moved there", context do
    session = run(context, ["a", "b"])
    moved = running({"main", 4})
    worker = running({"main", 5})
    for _time <- 1..3, do: FaultyTape.break(context.faults, :read, :error)
    FaultyTape.break(context.faults, :append, :lost_answer)
    assert {:error, _reason} = Shifu.background(session, {"main", 4})
    assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
    await(fn -> not Process.alive?(worker) end)
    finished(context)
    send(moved, {:return, {:ok, 1}})

    await(fn ->
      finished_calls(context) == %{{"main", 4} => {:ok, 1}, {"main", 5} => {:cancelled, nil}}
    end)
  end

  test "it can be for one call", context do
    session = run(context, ["a", "b"])
    worker = running({"main", 4})
    other = running({"main", 5})
    break(context, session)
    assert Shifu.stop(session, "s1", {"main", 4}) == {:error, :storage_down}
    await(fn -> not Process.alive?(worker) end)
    send(other, {:return, {:ok, 1}})
    finished(context)
    assert finished_calls(context) == %{{"main", 4} => {:cancelled, nil}, {"main", 5} => {:ok, 1}}
    assert %{data: %{status: :completed}} = List.last(entries(context))
  end

  test "a result that was there first is written as it is", context do
    session = run(context, ["a", "b"])
    worker = running({"main", 4})
    other = running({"main", 5})
    break(context, session)
    send(worker, {:return, {:ok, 1, assigns: %{a: 1}}})
    await(fn -> done?(context, {"main", 4}) end)
    assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
    await(fn -> not Process.alive?(other) end)
    finished(context)
    assert finished_calls(context) == %{{"main", 4} => {:ok, 1}, {"main", 5} => {:cancelled, nil}}
    assert Shifu.status(session).assigns == %{a: 1}
  end

  test "it is kept until the Tape works, however often that breaks", context do
    session = run(context, ["a", "b"])
    running({"main", 4})
    running({"main", 5})
    break(context, session, 2)
    assert Shifu.stop(session, "s1", {"main", 4}) == {:error, :storage_down}
    assert Shifu.stop(session, "s2", :run) == {:error, :storage_down}
    # Those are the first two tries to write them.
    for _time <- 1..2, do: FaultyTape.break(context.faults, :append, :error)
    finished(context)
    assert Enum.sort(for %{stop_id: id} <- stops(context), do: id) == ["s1", "s2"]

    assert finished_calls(context) == %{
             {"main", 4} => {:cancelled, nil},
             {"main", 5} => {:cancelled, nil}
           }
  end

  test "it is forgotten if the line crashes", context do
    session = run(context, ["a"])
    running({"main", 4})
    # Not so often that the next one would wait for long.
    break(context, session, 2)
    assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
    crash(context)
    # Nobody knows any more that this was wanted, nor how the call ended.
    await(fn -> outcomes(context) == [{{"main", 4}, :unknown, :lost}] end)
    assert stops(context) == []
  end

  test "it ends what it covers at once also if the Tape can't be read again", context do
    session = run(context, ["a", "b"])
    worker = running({"main", 4})
    other = running({"main", 5})
    for _time <- 1..5, do: FaultyTape.break(context.faults, :read, :error)
    :ok = outdate(context)
    await(fn -> :sys.get_state(thread(context)).runtime.failures > 0 end)
    assert Shifu.stop(session, "s1", {"main", 4}) == {:error, :storage_down}
    await(fn -> not Process.alive?(worker) end)
    assert Shifu.stop(session, "s2", :run) == {:error, :storage_down}
    await(fn -> not Process.alive?(other) end)
    finished(context)

    assert finished_calls(context) == %{
             {"main", 4} => {:cancelled, nil},
             {"main", 5} => {:cancelled, nil}
           }
  end
end
