defmodule Shifu.TapeWriterTest do
  @moduledoc "Storage that hangs, breaks or takes long holds up the writer and nothing else."

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Limits
  alias Shifu.Kernel.Names
  alias Shifu.Starting
  alias Shifu.Tape

  # A Tape that notes when an append comes in and when it leaves.
  defmodule Watched do
    @behaviour Shifu.Tape

    alias Shifu.Tape.Memory

    @impl Shifu.Tape
    def append(id, expected, entries, opts) do
      Agent.update(opts[:log], &[:in | &1])
      # Long enough for another one to come in, if anything let it.
      Process.sleep(2)
      result = Memory.append(id, expected, entries, opts)
      Agent.update(opts[:log], &[:out | &1])
      result
    end

    @impl Shifu.Tape
    defdelegate read(id, from, opts), to: Memory
    @impl Shifu.Tape
    defdelegate save_snapshot(id, snapshot, opts), to: Memory
    @impl Shifu.Tape
    defdelegate load_snapshot(id, opts), to: Memory
  end

  # A Tape that is read one entry at a time, slowly.
  defmodule Slow do
    @behaviour Shifu.Tape

    alias Shifu.Tape.Memory

    @impl Shifu.Tape
    def read_part(id, from, opts) do
      Process.sleep(opts[:delay])

      case Memory.read(id, from, opts) do
        {:ok, [first, _next | _later]} -> {:ok, [first], :more}
        {:ok, last} -> {:ok, last, :done}
      end
    end

    @impl Shifu.Tape
    defdelegate append(id, expected, entries, opts), to: Memory
    @impl Shifu.Tape
    def read(_id, _from, _opts), do: raise("read in parts instead")
    @impl Shifu.Tape
    defdelegate save_snapshot(id, snapshot, opts), to: Memory
    @impl Shifu.Tape
    defdelegate load_snapshot(id, opts), to: Memory
  end

  # A plugin that never comes back from checking the second input.
  defmodule Stuck do
    @behaviour Shifu.Plugin

    @impl Shifu.Plugin
    def check_entry(_session, %{data: %{input_id: "m2"}}), do: receive(do: (:never -> :ok))
    def check_entry(_session, _entry), do: :ok
  end

  # The next append waits until the test says what becomes of it.
  defp hang(context) do
    test = self()
    FaultyTape.break(context.faults, :append, fn _id, _at, _entries, _opts -> held(test) end)
  end

  # The next snapshot never gets done.
  defp hang_snapshot(context) do
    test = self()
    FaultyTape.break(context.faults, :save_snapshot, fn _id, _snapshot, _opts -> held(test) end)
  end

  defp held(test) do
    send(test, {:held, self()})

    receive do
      :go_on -> :ok
      :fail -> raise "the Tape is down"
    end
  end

  defp held do
    assert_receive {:held, writer}, 2_000
    writer
  end

  defp writer(context), do: Names.whereis({:tape_writer, context.id})
  defp note(id), do: Entry.custom("note", id)

  defp put_off(context), do: :queue.len(:sys.get_state(branch(context)).put_off)
  defp stops(context), do: length(:sys.get_state(branch(context)).runtime.stops)

  defp new_writer(context, old),
    do: await(fn -> writer(context) not in [nil, old] && writer(context) end, 2_000)

  defp ready(context),
    do: await(fn -> match?(%{state: :ready}, Shifu.status(Shifu.thread(context.id))) end, 2_000)

  # Starts a Session with a tool that runs until the test ends it.
  defp running(context, opts \\ []) do
    test = self()

    run = fn _args, _context ->
      send(test, {:running, self()})
      receive(do: ({:return, result} -> result))
    end

    plugins = [{Caller, calls: [{"a", %{}, []}]}]
    session = start(context, [plugins: plugins, toolbox: %{"a" => [run: run]}] ++ opts)
    :ok = send_and_wait(session, "m1", "go")
    assert_receive {:running, tool}, 2_000
    {session, tool}
  end

  describe "a storage that hangs" do
    test "leaves status and stop to work, and the tools end at once", context do
      {session, tool} = running(context, storage_timeout: :infinity)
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

      assert [_input, _call, %{type: :custom}, %{type: :stop_requested}, finished, _end] =
               entries(context)

      assert %{outcome: :cancelled, value: nil} = finished.data
    end

    test "for too long has the writer replaced, and the sender try again", context do
      session = start(context, storage_timeout: 100)
      agent_pid = pid(context)
      writer = writer(context)
      hang(context)

      assert send_and_wait(session, "m1", "hi") == {:error, :storage_timeout}
      new_writer(context, writer)
      assert pid(context) == agent_pid

      ready(context)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert [%{data: %{input_id: "m1"}}] = entries(context)
    end

    test "may write after all, and nothing is written twice", context do
      session = start(context, storage_timeout: 100)
      test = self()
      {_adapter, opts} = context.storage

      # The write goes on somewhere else, past the end of the writer.
      late = fn id, expected, entries, _opts ->
        {other, monitor} =
          spawn_monitor(fn ->
            receive(do: (:go_on -> :ok = Tape.Memory.append(id, expected, entries, opts)))
          end)

        send(test, {:late, other, monitor})
        receive(do: (:never -> :ok))
      end

      FaultyTape.break(context.faults, :append, late)
      assert send_and_wait(session, "m1", "hi") == {:error, :storage_timeout}
      assert_receive {:late, other, _monitor}
      ready(context)

      reference = Process.monitor(other)
      send(other, :go_on)
      assert_receive {:DOWN, ^reference, :process, ^other, :normal}

      # The Session hasn't seen it.
      assert send_and_wait(session, "m1", "hi") == {:error, :conflict}
      ready(context)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert send_and_wait(session, "m2", "hi") == :ok

      assert [%{position: 2, data: %{input_id: "m1"}}, %{position: 3}] = entries(context)
      before = Shifu.status(session)
      crash(context)
      ready(context)
      assert Shifu.status(session) == before
    end

    test "has a time limit also for an agent that started again", context do
      session = start(context, storage_timeout: 100)
      writer = writer(context)
      hang(context)
      spawn(fn -> send_and_wait(session, "m1", "hi") end)
      held()
      crash(context)

      new_writer(context, writer)
      ready(context)
      assert send_and_wait(session, "m1", "hi") == :ok
    end

    test "on a snapshot holds up nobody, until it is over", context do
      session = start(context, storage_timeout: 200, snapshot_every: 1)
      writer = writer(context)
      hang_snapshot(context)

      assert send_and_wait(session, "m1", "hi") == :ok
      assert %{state: :ready, position: 2} = Shifu.status(session)
      new_writer(context, writer)
      ready(context)
      assert send_and_wait(session, "m2", "hi") == :ok
    end

    test "on a snapshot, with a group behind it, fails that group", context do
      session = start(context, storage_timeout: 200, snapshot_every: 1)
      hang_snapshot(context)

      assert send_and_wait(session, "m1", "hi") == :ok
      assert send_and_wait(session, "m2", "hi") == {:error, :storage_timeout}
      ready(context)
      assert send_and_wait(session, "m2", "hi") == :ok
    end

    test "on a snapshot ends the round that goes on", context do
      session =
        start(context,
          plugins: [Stuck],
          storage_timeout: 200,
          snapshot_every: 1
        )

      hang_snapshot(context)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert send_and_wait(session, "m2", "hi") == {:error, :rebuilding}
    end

    @tag timeout: 60_000
    test "for a long while doesn't end the Session", context do
      session = start(context, storage_timeout: 100)
      monitor = Process.monitor(Names.whereis({:session, context.id}))
      test = self()

      stuck = fn ->
        send(test, {:kill, System.monotonic_time(:millisecond)})
        receive(do: (:never -> :ok))
      end

      # One write, and then three times reading the Tape: more kills than the
      # supervisor takes if they come close to each other.
      FaultyTape.break(context.faults, :append, fn _id, _at, _entries, _opts -> stuck.() end)

      for _time <- 1..3,
          do: FaultyTape.break(context.faults, :load_snapshot, fn _id, _opts -> stuck.() end)

      assert send_and_wait(session, "m1", "hi") == {:error, :storage_timeout}
      assert_receive {:kill, _first}
      assert_receive {:kill, second}, 2_000

      # A rebuild that is asked for during the pause waits as well.
      await(fn -> Limits.pause(:sys.get_state(pid(context)).limits) > 0 end)
      send(branch(context), :rebuild)

      assert_receive {:kill, third}, 10_000
      assert_receive {:kill, fourth}, 10_000
      assert third - second >= 3_000
      assert fourth - third >= 3_000

      await(fn -> send_and_wait(session, "m1", "hi") == :ok end, 2_000)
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

    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _from, _opts -> held(test) end)
    subscribed = Task.async(fn -> Shifu.subscribe(session) end)
    reader = held()
    # One that has to wait for the plugins, and one that doesn't, behind it.
    input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
    await(fn -> put_off(context) == 1 end)
    another = Task.async(fn -> Shifu.subscribe(session, 3) end)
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
      test = self()
      FaultyTape.break(context.faults, :read, fn _id, _from, _opts -> held(test) end)
      Process.exit(pid(context), :kill)
      reader = held()
      monitor = Process.monitor(tool)
      stop = Task.async(fn -> Shifu.stop(Shifu.thread(context.id), "s1", 3) end)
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
      call = Task.async(fn -> Shifu.stop(session, "s1", 3) end)
      await(fn -> stops(context) == 1 end)
      run = Task.async(fn -> Shifu.stop(session, "s2", :run) end)
      await(fn -> stops(context) == 2 end)
      again = Task.async(fn -> Shifu.stop(session, "s2", :run) end)

      await(fn ->
        match?([_one, {_entry, [_first, _second]}], :sys.get_state(branch(context)).runtime.stops)
      end)

      # Neither has to wait for anything, and no call with that ID is open.
      missing = Task.async(fn -> Shifu.stop(session, "s3", 100) end)
      await(fn -> stops(context) == 3 end)
      # What a round would wait for is put off as well.
      send(branch(context), :resume_round)
      send(pid(context), {:timeout, make_ref(), Limits})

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

  test "a long Tape is read in parts, each with the whole time", context do
    {_adapter, opts} = context.storage
    storage = {Slow, [delay: 40] ++ opts}
    session = start(%{context | storage: storage}, storage_timeout: 250)
    for id <- 1..10, do: :ok = send_and_wait(session, id, "hi")
    crash(context)
    writer = writer(context)
    ready(context)
    assert %{position: 11} = Shifu.status(session)

    assert Shifu.subscribe(session) == :ok
    for position <- 1..10, do: assert_received({:shifu, _id, {:entry, %{position: ^position}}})
    assert writer(context) == writer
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

  test "a call that is lost is written again if that fails", context do
    {_session, _tool} = running(context)
    :ok = Shifu.close_session(context.id)
    # The new list of plugins comes first.
    FaultyTape.break(context.faults, :append, fn _id, _at, _entries, _opts -> :ok end)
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

  test "the time limit has to be a number of milliseconds or :infinity", context do
    for wrong <- [0, -1, "1000", nil] do
      options = [id: context.id, tape: context.storage, storage_timeout: wrong]

      assert Shifu.start_session(options) ==
               {:error, {:invalid_option, {:storage_timeout, wrong}}}
    end
  end
end
