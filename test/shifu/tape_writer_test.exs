defmodule Shifu.TapeWriterTest do
  @moduledoc "Storage that hangs, breaks or takes long holds up the writer and nothing else."

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Starting
  alias Shifu.Tape

  # A Tape that notes when an append comes in and when it leaves.
  defmodule Watched do
    @behaviour Shifu.Tape

    alias Shifu.Tape.Memory

    @impl Shifu.Tape
    def append(id, line, expected, entries, opts) do
      Agent.update(opts[:log], &[:in | &1])
      # Long enough for another one to come in, if anything let it.
      Process.sleep(2)
      result = Memory.append(id, line, expected, entries, opts)
      Agent.update(opts[:log], &[:out | &1])
      result
    end

    @impl Shifu.Tape
    defdelegate read(id, seen, opts), to: Memory
    @impl Shifu.Tape
    defdelegate save_snapshot(id, line, snapshot, opts), to: Memory
    @impl Shifu.Tape
    defdelegate load_snapshot(id, line, at_most, opts), to: Memory
  end

  defmodule Guard do
    use Shifu.Scripted, only: [:check_entry]
  end

  # The next call of the callback waits until the test says what becomes of it.
  defp hang(context, callback \\ :append),
    do: FaultyTape.break(context.faults, callback, {:instead, held(callback, self())})

  defp held(:append, test), do: &held(test, :append, [&1, &2, &3, &4, &5])
  defp held(:read, test), do: &held(test, :read, [&1, &2, &3])
  defp held(:save_snapshot, test), do: &held(test, :save_snapshot, [&1, &2, &3, &4])

  defp held(test, callback, args) do
    send(test, {:held, self()})

    receive do
      :go_on -> apply(Tape.Memory, callback, args)
      :time_out -> {:error, :timeout}
      :fail -> raise "the Tape is down"
    end
  end

  defp held do
    assert_receive {:held, writer}, 2_000
    writer
  end

  defp writer(context), do: Names.whereis({:tape_writer, context.id})
  defp note(id), do: Entry.custom_recorded("note", id)

  defp put_off(context), do: :queue.len(:sys.get_state(branch(context)).put_off)
  defp stops(context), do: length(:sys.get_state(branch(context)).runtime.stops)

  defp new_writer(context, old),
    do: await(fn -> writer(context) not in [nil, old] && writer(context) end, 2_000)

  defp new_agent(context, old),
    do: await(fn -> pid(context) not in [nil, old] && pid(context) end, 2_000)

  defp ready(context),
    do: await(fn -> match?(%{state: :ready}, Shifu.status(Shifu.thread(context.id))) end, 2_000)

  # Starts a Session with a tool that runs until the test ends it.
  defp running(context) do
    test = self()

    run = fn _args, _context ->
      send(test, {:running, self()})
      receive(do: ({:return, result} -> result))
    end

    plugins = [{Caller, calls: [{"a", %{}, []}]}]
    session = start(context, plugins: plugins, toolbox: %{"a" => [run: run]})
    :ok = send_and_wait(session, "m1", "go")
    assert_receive {:running, tool}, 2_000
    {session, tool}
  end

  describe "a storage that hangs" do
    test "leaves status and stop to work, and the tools end at once", context do
      {session, tool} = running(context)
      monitor = Process.monitor(tool)
      hang(context)
      append = Task.async(fn -> Shifu.append(session, "a1", note(1)) end)
      writer = held()

      status = Task.async(fn -> Shifu.status(session) end)
      assert {:ok, %{state: :ready}} = Task.yield(status, 100)

      stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
      assert_receive {:DOWN, ^monitor, :process, ^tool, :killed}, 100
      assert Task.yield(stop, 20) == nil

      send(writer, :go_on)
      assert Task.await(append) == :ok
      assert Task.await(stop) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)

      assert [_input, _call, %{type: :custom_recorded}, %{type: :stop_requested}, finished, _end] =
               entries(context)

      assert %{outcome: :cancelled, value: nil} = finished.data
    end

    test "until the time of the adapter is over is an error, and the sender tries again",
         context do
      %{storage: {FaultyTape, opts}} = context
      context = %{context | storage: {FaultyTape, [timeout: 50] ++ opts}}
      session = start(context)
      {agent, writer} = {pid(context), writer(context)}
      _state = rest(context)

      :ok = :sys.suspend(opts[:server])
      assert send_and_wait(session, "m1", "hi") == {:error, :timeout}
      :ok = :sys.resume(opts[:server])

      ready(context)
      assert send_and_wait(session, "m1", "hi") == :ok
      # Also if the storage has got to the first one after all.
      assert [%{data: %{input_id: "m1"}}] = entries(context)
      assert {pid(context), writer(context)} == {agent, writer}
    end

    test "may write after all, and nothing is written twice", context do
      session = start(context)
      test = self()

      # The write goes on somewhere else, past the time of the adapter.
      late = fn id, line, expected, entries, opts ->
        other =
          spawn(fn ->
            receive(do: (:go_on -> :ok = Tape.Memory.append(id, line, expected, entries, opts)))
          end)

        send(test, {:late, other})
        {:error, :timeout}
      end

      FaultyTape.break(context.faults, :append, {:instead, late})
      assert send_and_wait(session, "m1", "hi") == {:error, :timeout}
      assert_receive {:late, other}
      ready(context)

      reference = Process.monitor(other)
      send(other, :go_on)
      assert_receive {:DOWN, ^reference, :process, ^other, :normal}

      # The Session hasn't seen it.
      assert send_and_wait(session, "m1", "hi") == {:error, :conflict}
      ready(context)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert send_and_wait(session, "m2", "hi") == :ok

      assert [%{number: 2, data: %{input_id: "m1"}}, %{number: 3}] = entries(context)
      before = Shifu.status(session)
      crash(context)
      ready(context)
      assert Shifu.status(session) == before
    end

    test "holds up an agent that started again only as long", context do
      session = start(context)
      {agent, writer} = {pid(context), writer(context)}
      hang(context)
      sender = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
      ^writer = held()
      Process.exit(agent, :kill)
      assert {:error, _reason} = Task.await(sender)

      new_agent(context, agent)
      assert %{state: :rebuilding} = Shifu.status(session)
      send(writer, :time_out)
      ready(context)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert writer(context) == writer
    end

    for how <- [:go_on, :time_out, :fail] do
      test "on a snapshot holds up only what is to be written, until: #{how}", context do
        session = start(context, snapshot_every: 1)
        _state = rest(context)
        hang(context, :save_snapshot)

        assert send_and_wait(session, "m1", "hi") == :ok
        writer = held()
        assert %{state: :ready, position: {"main", 2}} = Shifu.status(session)

        input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
        await(fn -> :sys.get_state(pid(context)).busy != nil end)
        send(writer, unquote(how))
        assert Task.await(input) == :ok
        assert %{position: {"main", 3}} = Shifu.status(session)
      end
    end

    test "again and again doesn't end the Session", context do
      session = start(context)
      monitor = Process.monitor(Names.whereis({:session, context.id}))
      writer = writer(context)

      out_of_time = fn callback, fun ->
        FaultyTape.break(context.faults, callback, {:instead, fun})
      end

      out_of_time.(:append, fn _id, _line, _last, _entries, _opts -> {:error, :timeout} end)

      for _time <- 1..5 do
        out_of_time.(:load_snapshot, fn _id, _line, _at_most, _opts -> {:error, :timeout} end)
        out_of_time.(:read, fn _id, _seen, _opts -> {:error, :timeout} end)
      end

      assert send_and_wait(session, "m1", "hi") == {:error, :timeout}
      await(fn -> send_and_wait(session, "m1", "hi") == :ok end, 2_000)
      assert writer(context) == writer
      refute_received {:DOWN, ^monitor, :process, _pid, _reason}
    end
  end

  test "while a Session isn't ready, what needs no plugin goes on after a read", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.close_session(context.id)

    plugins = [{Starting, fun: Starting.waits(self())}]

    {:ok, session} =
      Shifu.start_session(
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name(plugins)
      )

    assert_receive {:starting, child}
    await(fn -> :sys.get_state(branch(context)).runtime.kernel end)

    hang(context, :read)
    subscribed = Task.async(fn -> Shifu.subscribe(session) end)
    reader = held()
    # One that has to wait for the plugins, and one that doesn't, behind it.
    input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
    await(fn -> put_off(context) == 1 end)
    another = Task.async(fn -> Shifu.subscribe(session, %{"main" => 2}) end)
    await(fn -> :queue.len(:sys.get_state(pid(context)).jobs) == 1 end)
    send(reader, :go_on)

    assert Task.await_many([subscribed, another]) == [:ok, :ok]
    assert %{state: :starting} = Shifu.status(session)
    assert put_off(context) == 1
    send(child, :go_on)
    assert Task.await(input) == :ok
  end

  describe "a stop while the Tape is being read" do
    setup context do
      {_session, tool} = running(context)
      hang(context, :read)
      Process.exit(pid(context), :kill)
      reader = held()
      monitor = Process.monitor(tool)
      stop = Task.async(fn -> Shifu.stop(Shifu.thread(context.id), "s1", {"main", 3}) end)
      assert_receive {:DOWN, ^monitor, :process, ^tool, :killed}, 2_000
      assert Task.yield(stop, 20) == nil
      %{reader: reader, stop: stop}
    end

    test "is answered once it is written", %{reader: reader, stop: stop} = context do
      send(reader, :go_on)
      assert Task.await(stop) == :ok
      await(fn -> :call_finished in types(context) end)
      assert [_input, _call, %{type: :stop_requested}, %{data: data} | _end] = entries(context)
      assert data.outcome == :cancelled
    end

    test "is not written if that fails, and written later", context do
      send(context.reader, :fail)
      assert Task.await(context.stop) == {:error, :rebuilding}
      await(fn -> :call_finished in types(context) end)
      assert [_input, _call, %{type: :stop_requested} | _end] = entries(context)
    end
  end

  describe "what waits for a group that is being written" do
    test "comes after the stops, which keep their order", context do
      {session, _tool} = running(context)
      hang(context)
      append = Task.async(fn -> Shifu.append(session, "a1", note(1)) end)
      writer = held()

      input = Task.async(fn -> send_and_wait(session, "m2", "more") end)
      await(fn -> put_off(context) == 1 end)
      call = Task.async(fn -> Shifu.stop(session, "s1", {"main", 3}) end)
      await(fn -> stops(context) == 1 end)
      run = Task.async(fn -> Shifu.stop(session, "s2", :run) end)
      await(fn -> stops(context) == 2 end)
      again = Task.async(fn -> Shifu.stop(session, "s2", :run) end)

      await(fn ->
        match?([_one, {_entry, [_first, _second]}], :sys.get_state(branch(context)).runtime.stops)
      end)

      # Neither has to wait for anything, and no call with that ID is open.
      missing = Task.async(fn -> Shifu.stop(session, "s3", {"main", 100}) end)
      await(fn -> stops(context) == 3 end)
      # What a group would wait for is put off as well.
      send(branch(context), :resume_group)

      send(writer, :go_on)
      assert Task.await_many([append, call, run, again, input]) == [:ok, :ok, :ok, :ok, :ok]
      assert Task.await(missing) == {:rejected, :not_open}

      await(fn -> :run_finished in types(context) end)
      written = entries(context)

      assert [%{stop_id: "s1"}, %{stop_id: "s2"}] =
               for(%{type: :stop_requested, data: data} <- written, do: data)

      last_stop = Enum.find_index(written, &(&1.data[:stop_id] == "s2"))
      assert last_stop < Enum.find_index(written, &(&1.data[:input_id] == "m2"))
    end

    test "hears that the stop isn't written if the group fails", context do
      {session, tool} = running(context)
      monitor = Process.monitor(tool)
      hang(context)
      append = Task.async(fn -> Shifu.append(session, "a1", note(1)) end)
      writer = held()

      stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
      assert_receive {:DOWN, ^monitor, :process, ^tool, :killed}
      send(writer, :fail)

      assert {:error, {:error, %RuntimeError{}}} = Task.await(append)
      assert {:error, {:error, %RuntimeError{}}} = Task.await(stop)
      await(fn -> List.last(types(context)) == :run_finished end)

      assert [_input, _call, %{type: :stop_requested}, %{data: %{outcome: :cancelled}}, _end] =
               entries(context)
    end

    test "is written one group at a time", context do
      log = start_supervised!({Agent, fn -> [] end}, id: :log)
      {_adapter, opts} = context.storage
      session = start(%{context | storage: {Watched, [log: log] ++ opts}})

      1..20
      |> Enum.map(fn id -> Task.async(fn -> send_and_wait(session, id, "hi") end) end)
      |> Task.await_many()

      _state = rest(context)
      calls = log |> Agent.get(& &1) |> Enum.reverse()
      # The list of plugins and the twenty inputs.
      assert calls == Enum.flat_map(1..21, fn _id -> [:in, :out] end)
    end
  end

  test "a writer that is killed leaves the tools to run", context do
    {session, tool} = running(context)
    agent_pid = pid(context)
    hang(context)
    append = Task.async(fn -> Shifu.append(session, "a1", note(1)) end)
    Process.exit(held(), :kill)

    assert Task.await(append) == {:error, :killed}
    ready(context)
    assert pid(context) == agent_pid
    assert Process.alive?(tool)
    send(tool, {:return, {:ok, "done"}})
    await(fn -> List.last(types(context)) == :run_finished end)
    assert [_input, _call, %{data: %{outcome: :ok}}, _end] = entries(context)
  end

  test "a writer that is killed during a snapshot leaves the group that goes on", context do
    test = self()

    check = fn
      _session, %{data: %{input_id: "m2"}} ->
        send(test, {:checking, self()})
        receive(do: (:go_on -> :ok))

      _session, _entry ->
        :ok
    end

    session = start(context, plugins: [{Guard, check_entry: check}], snapshot_every: 1)
    _state = rest(context)
    hang(context, :save_snapshot)
    assert send_and_wait(session, "m1", "hi") == :ok
    writer = held()
    input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
    assert_receive {:checking, group}, 2_000

    Process.exit(writer, :kill)
    new_writer(context, writer)
    send(group, :go_on)
    assert Task.await(input) == :ok
    assert [%{number: 2}, %{number: 3}] = entries(context)
  end

  test "a call that is lost is written again if that fails", context do
    {_session, _tool} = running(context)
    :ok = Shifu.close_session(context.id)
    # The new list of plugins comes first.
    FaultyTape.break(context.faults, :append, fn _id, _line, _at, _entries, _opts -> :ok end)
    FaultyTape.break(context.faults, :append, :error)
    start(context)

    await(fn -> length(entries(context)) == 3 end)
    assert %{outcome: :unknown, value: :lost} = List.last(entries(context)).data
  end

  test "shows neither the entries nor the options of the storage", context do
    start(context)
    writer = writer(context)
    send(writer, :late)
    status = inspect(:sys.get_status(writer), limit: :infinity)
    assert status =~ context.id
    refute status =~ "faults"

    log =
      capture_log(fn ->
        catch_exit(GenServer.call(writer, {:nonsense, "whisper"}))
        new_writer(context, writer)
      end)

    assert log =~ "Shifu.Kernel.TapeWriter"
    refute log =~ "whisper"
  end
end
