defmodule Shifu.StorageDownTest do
  @moduledoc """
  Storage that hangs holds up the line that writes. One that fails is looked at again, and
  what was running goes on.
  """

  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Queue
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
      result = Memory.append(id, line, expected, entries, memory(opts))
      Agent.update(opts[:log], &[:out | &1])
      result
    end

    @impl Shifu.Tape
    def read(id, seen, opts), do: Memory.read(id, seen, memory(opts))

    @impl Shifu.Tape
    def save_snapshot(id, line, snapshot, opts),
      do: Memory.save_snapshot(id, line, snapshot, memory(opts))

    @impl Shifu.Tape
    def load_snapshot(id, line, at_most, opts),
      do: Memory.load_snapshot(id, line, at_most, memory(opts))

    defp memory(opts), do: Keyword.take(opts, [:server])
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
      :go_on ->
        apply(Tape.Memory, callback, List.update_at(args, -1, &Keyword.take(&1, [:server])))

      :time_out ->
        {:error, :timeout}

      :fail ->
        raise "the Tape is down"
    end
  end

  # What calls the storage: the line if it writes, and a task if it reads.
  defp held do
    assert_receive {:held, caller}
    caller
  end

  defp note(id), do: Entry.custom_recorded("note", id)
  defp runtime(context), do: :sys.get_state(thread(context)).runtime
  defp note_now(session, id), do: Shifu.append(session, id, note(id))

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
    assert_receive {:running, tool}
    {session, tool}
  end

  describe "a storage that hangs" do
    test "holds up status and stop as long, and the tools end then", context do
      {session, tool} = running(context)
      monitor = Process.monitor(tool)
      hang(context)
      append = Task.async(fn -> Shifu.append(session, "a1", note(1)) end)
      line = held()
      assert line == thread(context)

      status = Task.async(fn -> Shifu.status(session) end)
      stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
      assert Task.yield_many([status, stop], 30) == [{status, nil}, {stop, nil}]
      assert Process.alive?(tool)

      send(line, :go_on)
      assert_receive {:DOWN, ^monitor, :process, ^tool, :killed}
      assert Task.await(append) == :ok
      assert %{state: :ready} = Task.await(status)
      assert Task.await(stop) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)

      assert [
               _run,
               _input,
               _call,
               %{type: :custom_recorded},
               %{type: :stop_requested},
               finished,
               _end
             ] =
               entries(context)

      assert %{outcome: :cancelled, value: nil} = finished.data
    end

    test "until the time of the adapter is over is an error, and the sender tries again",
         context do
      %{storage: {FaultyTape, opts}} = context
      context = %{context | storage: {FaultyTape, [timeout: 50] ++ opts}}
      session = start(context)
      line = thread(context)
      _state = rest(context)

      :ok = :sys.suspend(opts[:server])
      assert send_and_wait(session, "m1", "hi") == {:error, :timeout}
      :ok = :sys.resume(opts[:server])

      ready(context)
      assert send_and_wait(session, "m1", "hi") == :ok
      # Also if the storage has got to the first one after all.
      assert [%{data: %{input_id: "m1"}}] = without_runs(entries(context))
      assert thread(context) == line
    end

    test "may write after all, and nothing is written twice", context do
      session = start(context, run: :stays_open)
      test = self()

      # The write goes on somewhere else, past the time of the adapter.
      late = fn id, line, expected, entries, opts ->
        other =
          spawn(fn ->
            receive(
              do: (:go_on ->
                     :ok =
                       Tape.Memory.append(
                         id,
                         line,
                         expected,
                         entries,
                         Keyword.take(opts, [:server])
                       ))
            )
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
      assert say_inside(session, "m2", "hi") == :ok

      assert [_run, %{number: 3, data: %{input_id: "m1"}}, %{number: 4} | _again] =
               entries(context)

      _state = rest(context)
      before = Shifu.status(session)
      crash(context)
      ready(context)
      _state = rest(context)
      assert %{Shifu.status(session) | position: before.position} == before
    end

    for how <- [:go_on, :time_out, :fail] do
      test "on a snapshot holds up what comes after the answer, until: #{how}", context do
        session = start(context, run: :stays_open, snapshot_every: 1)
        _state = rest(context)
        hang(context, :save_snapshot)

        assert send_and_wait(session, "m1", "hi") == :ok
        line = held()
        input = Task.async(fn -> say_inside(session, "m2", "hi") end)
        assert Task.yield(input, 30) == nil
        send(line, unquote(how))
        assert Task.await(input) == :ok
        assert %{position: {"main", 4}} = Shifu.status(session)
      end
    end

    test "again and again doesn't end the Session", context do
      session = start(context)
      monitor = Process.monitor(Names.whereis({:session, context.id}))
      line = thread(context)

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
      assert thread(context) == line
      refute_received {:DOWN, ^monitor, :process, _pid, _reason}
    end
  end

  test "a read for a subscriber that hangs holds up only those that want to follow", context do
    session = start(context, run: :stays_open)
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    hang(context, :read)
    subscribed = Task.async(fn -> Shifu.subscribe(session) end)
    reader = held()

    another =
      Task.async(fn ->
        :ok = Shifu.subscribe(session, %{"main" => 3})
        assert_receive {:shifu, _id, {:entry, %{number: 4}}}
        refute_received {:shifu, _id, {:entry, _another}}
      end)

    await(fn -> :queue.len(:sys.get_state(thread(context)).runtime.news.jobs) == 1 end)
    assert say_inside(session, "m2", "hi") == :ok
    assert %{state: :ready, position: {"main", 4}} = Shifu.status(session)
    send(reader, :go_on)
    assert Task.await(subscribed) == :ok
    refute Task.await(another)
  end

  describe "while the Tape is being read for the line, a stop" do
    setup context do
      {session, tool} = running(context)
      _state = rest(context)
      hang(context, :read)
      :ok = outdate(context)
      reader = held()
      monitor = Process.monitor(tool)
      stop = Task.async(fn -> Shifu.stop(Shifu.thread(context.id), "s1", {"main", 4}) end)
      assert_receive {:DOWN, ^monitor, :process, ^tool, :killed}
      assert Task.yield(stop, 20) == nil
      %{session: session, reader: reader, stop: stop}
    end

    test "is answered once it is written", %{reader: reader, stop: stop} = context do
      send(reader, :go_on)
      assert Task.await(stop) == :ok
      await(fn -> :call_finished in types(context) end)

      assert [_run, _input, _call, %{type: :stop_requested}, %{data: data} | _end] =
               entries(context)

      assert data.outcome == :cancelled
    end

    test "keeps its place among others, and goes before what else has come", context do
      %{session: session, reader: reader} = context
      input = Task.async(fn -> send_and_wait(session, "m2", "more") end)
      await(fn -> :sys.get_state(thread(context)).runtime.queue != %Queue{} end)
      run = Task.async(fn -> Shifu.stop(session, "s2", :run) end)
      await(fn -> length(runtime(context).stops) == 2 end)
      again = Task.async(fn -> Shifu.stop(session, "s2", :run) end)
      await(fn -> match?([_one, {_entry, [_first, _second]}], runtime(context).stops) end)

      # No call with that ID is open.
      missing = Task.async(fn -> Shifu.stop(session, "s3", {"main", 101}) end)
      await(fn -> length(runtime(context).stops) == 3 end)
      # A group that waited would start over after that, too.
      send(thread(context), :resume_group)

      send(reader, :go_on)
      assert Task.await_many([context.stop, run, again, input]) == [:ok, :ok, :ok, :ok]
      assert Task.await(missing) == {:rejected, :not_open}

      await(fn -> :run_finished in types(context) end)
      written = entries(context)

      assert [%{stop_id: "s1"}, %{stop_id: "s2"}] =
               for(%{type: :stop_requested, data: data} <- written, do: data)

      last_stop = Enum.find_index(written, &(&1.data[:stop_id] == "s2"))
      assert last_stop < Enum.find_index(written, &(&1.data[:input_id] == "m2"))
    end

    test "is not written if that fails, and written later", context do
      send(context.reader, :fail)
      assert Task.await(context.stop) == {:error, :storage_down}
      await(fn -> :call_finished in types(context) end)
      assert [_run, _input, _call, %{type: :stop_requested} | _end] = entries(context)
    end
  end

  test "a line writes one group at a time", context do
    log = start_supervised!({Agent, fn -> [] end}, id: :log)
    {_adapter, opts} = context.storage
    session = start(%{context | storage: {Watched, [log: log] ++ opts}}, run: :stays_open)

    1..20
    |> Enum.map(fn id -> Task.async(fn -> note_now(session, id) end) end)
    |> Task.await_many()

    _state = rest(context)
    calls = log |> Agent.get(& &1) |> Enum.reverse()
    # The list of plugins and the twenty notes.
    assert calls == Enum.flat_map(1..21, fn _id -> [:in, :out] end)
  end

  test "a call that is lost is written again if that fails", context do
    {_session, _tool} = running(context)
    :ok = Shifu.close_session(context.id)
    # The new list of plugins comes first.
    FaultyTape.break(context.faults, :append, fn _id, _line, _at, _entries, _opts -> :ok end)
    FaultyTape.break(context.faults, :append, :error)
    start(context)

    await(fn -> List.last(types(context)) == :run_finished end)
    assert {{"main", 4}, :unknown, :lost} in outcomes(context)
  end

  describe "a group whose fate nobody knows" do
    test "is taken over if it is there: a call runs, and followers hear of it once", context do
      test = self()

      run = fn _args, %{call_id: id} ->
        send(test, {:runs, id})
        {:ok, 1}
      end

      session = start(context, toolbox: %{"a" => [run: run]})
      :ok = Shifu.subscribe(session)
      FaultyTape.break(context.faults, :append, :lost_answer)
      # It can't be read at once either.
      for _time <- 1..2, do: FaultyTape.break(context.faults, :read, :error)

      assert {:error, {:exit, :timeout}} = push_and_wait(session, {:call, "a", %{}}, id: "c1")
      assert_receive {:runs, {"main", 3}}, 400

      await(fn ->
        types(context) == [:run_started, :call_requested, :call_finished, :run_finished]
      end)

      for n <- 1..5, do: assert_receive({:shifu, _id, {:entry, %{number: ^n}}})
      refute_received {:shifu, _id, {:entry, _again}}
      refute_received {:runs, _again}
    end

    test "is taken over if it is there: a rewind and the list of plugins", context do
      session = start(context)
      :ok = Shifu.append(session, "a1", note(1))

      FaultyTape.break(context.faults, :append, :lost_answer)
      assert Shifu.rewind(session, "r1", {"main", 1}) == :ok
      FaultyTape.break(context.faults, :append, :lost_answer)
      assert Shifu.add_plugin(session, Caller) == :ok
      ready(context)
      assert %{position: {"main", 4}, plugins: %{Caller => _state}} = Shifu.status(session)
      assert types(context) == [:custom_recorded, :thread_rewound]
    end

    test "doesn't exist if it isn't there, and what it was about is done again", context do
      test = self()

      run = fn _args, _context ->
        send(test, :runs)
        {:ok, 1}
      end

      session = start(context, toolbox: %{"a" => [run: run]})

      # Nobody asks for a rewind again but whoever wants it.
      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.rewind(session, "r1", {"main", 1}) == {:error, :not_written}
      ready(context)
      assert Shifu.rewind(session, "r1", {"main", 1}) == :ok

      # Its request is written, but not how it ended.
      FaultyTape.break(context.faults, :append, fn _id, _line, _at, _entries, _opts -> :ok end)
      for _time <- 1..3, do: FaultyTape.break(context.faults, :append, :error)
      assert push_and_wait(session, {:call, "a", %{}}, id: "c1") == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
      assert without_runs(types(context)) == [:thread_rewound, :call_requested, :call_finished]
      assert_received :runs
      refute_received :runs
    end

    test "gives way to what somebody else has written there", context do
      {session, tool} = running(context)
      other = Entry.put_position(note("other"), {"main", 5}, DateTime.utc_now())

      FaultyTape.break(context.faults, :append, fn id, line, expected, _entries, opts ->
        :ok = Tape.Memory.append(id, line, expected, [other], Keyword.take(opts, [:server]))
      end)

      assert Shifu.append(session, "a1", note(1)) == {:error, :conflict}
      # It hears of the conflict before the Tape is read again.
      await(fn -> match?(%{position: {"main", 5}}, Shifu.status(session)) end)
      send(tool, {:return, {:ok, "done"}})
      await(fn -> List.last(types(context)) == :run_finished end)
      assert [_run, _input, _call, ^other, %{data: %{value: "done"}}, _end] = entries(context)
    end
  end

  describe "as long as the storage is down" do
    # Until the test says that it is up again.
    defp down(context) do
      up = :atomics.new(1, [])
      FaultyTape.break(context.faults, :read, fails(context.faults, up))
      up
    end

    defp fails(faults, up) do
      fn _id, _seen, _opts ->
        if :atomics.get(up, 1) == 0 do
          FaultyTape.break(faults, :read, fails(faults, up))
          raise "the Tape is down"
        end
      end
    end

    test "nothing is taken, what runs goes on, and its result is written after that", context do
      {session, tool} = running(context)
      _state = rest(context)
      up = down(context)
      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.append(session, "a1", note(1)) == {:error, :broken}

      assert %{state: :storage_down, position: {"main", 4}, run: %{}} = Shifu.status(session)
      assert send_and_wait(session, "m2", "hi") == {:error, :storage_down}
      assert push_and_wait(session, {:call, "a", %{}}, id: "c1") == {:error, :storage_down}
      assert Shifu.background(session, {"main", 4}) == {:error, :storage_down}
      assert Shifu.rewind(session, "r1", {"main", 1}) == {:error, :storage_down}
      assert Shifu.add_plugin(session, {Caller, as: :b}) == {:error, :storage_down}
      assert Shifu.set_timeout(session, {"main", 4}, 60_000) == :ok

      # Whoever follows waits no longer than one read takes.
      assert Shifu.subscribe(session) == :ok
      send(tool, {:return, {:ok, "done"}})
      await(fn -> done?(context, {"main", 4}) end)
      assert types(context) == [:run_started, :input_received, :call_requested]

      # As if it had been so for 30 seconds.
      down = fn {since, last} -> {since - 30_000, last} end
      :sys.replace_state(thread(context), &update_in(&1.runtime.news.down, down))

      :atomics.put(up, 1, 1)
      await(fn -> List.last(types(context)) == :run_finished end, 1_200)
      assert [_run, _input, _call, %{data: %{value: "done"}}, _end] = entries(context)
      for n <- 1..5, do: assert_receive({:shifu, _id, {:entry, %{number: ^n}}})
      assert Shifu.add_plugin(session, {Caller, as: :b}) == :ok
    end

    test "a stop is taken also if a rewind may be written or not", context do
      session = start(context)
      :ok = Shifu.append(session, "a1", note(1))
      _state = rest(context)
      up = :atomics.new(1, [])

      # From then on it can't be read, but the rewind has to look at it first.
      FaultyTape.break(context.faults, :append, fn id, line, expected, entries, opts ->
        :ok = Tape.Memory.append(id, line, expected, entries, Keyword.take(opts, [:server]))
        FaultyTape.break(context.faults, :read, fails(context.faults, up))
        exit(:timeout)
      end)

      rewind = Task.async(fn -> Shifu.rewind(session, "r1", {"main", 1}) end)
      await(fn -> match?(%{state: :storage_down}, Shifu.status(session)) end)
      assert Shifu.stop(session, "s1", :run) == {:error, :storage_down}
      assert Task.yield(rewind, 0) == nil
      :atomics.put(up, 1, 1)
      assert Task.await(rewind) == :ok
      assert types(context) == [:custom_recorded, :thread_rewound, :stop_requested]
    end

    test "a line that has never read it only has its plugins to tell of", context do
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
      up = down(context)
      session = start(context)
      assert %{state: :storage_down, plugins: %{}} = status = Shifu.status(session)
      assert map_size(status) == 2
      assert Shifu.set_timeout(session, {"main", 3}, 60_000) == {:error, :not_running}
      assert Shifu.status(session, line: "3") == {:error, :storage_down}
      assert {:error, :storage_down} = Shifu.add_plugin(session, Caller)
      :atomics.put(up, 1, 1)
      ready(context)
    end
  end

  test "shows neither the entries nor the options of the storage", context do
    session = start(context)
    :ok = send_and_wait(session, "m1", "whisper")

    for process <- [thread(context), thread(context)] do
      status = inspect(:sys.get_status(process), limit: :infinity)
      assert status =~ context.id
      refute status =~ "faults"
      refute status =~ "whisper"
    end
  end
end
