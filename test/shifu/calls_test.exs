defmodule Shifu.CallsTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Subscribers
  alias Shifu.Tape
  alias Shifu.Tool.Context

  defmodule Gate do
    use Shifu.Scripted
  end

  # Starts a Session, sends it an input, and has it make the calls.
  defp run(context, calls, toolbox, opts \\ []) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    calls = Enum.map(calls, fn {name, opts} -> {name, %{}, opts} end)

    plugins = Enum.concat(plugins, [{Caller, calls: calls}])
    session = start(context, [plugins: plugins, toolbox: toolbox] ++ opts)

    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "go")
    session
  end

  # A tool that tells the test when it runs, and waits for what to do.
  defp waits(test \\ self()) do
    fn _args, context ->
      send(test, {:running, context.call_id, self()})

      receive do
        {:return, result} -> result
        {:raise, message} -> raise message
      end
    end
  end

  defp running(id) do
    assert_receive {:running, ^id, pid}, 2_000
    pid
  end

  defp entry(position) do
    assert_receive {:shifu, _id, {:entry, %Entry{position: ^position} = entry}}, 2_000
    entry
  end

  defp notice(kind) do
    assert_receive {:shifu, _id, {:notice, notice}} when elem(notice, 0) == kind, 2_000
    notice
  end

  defp outcome(position) do
    assert %Entry{type: :call_finished, data: data} = entry(position)
    {data.call_id, data.outcome, data.value}
  end

  describe "a call" do
    test "runs outside of the agent, and its result is written", context do
      run(context, [{"lint", []}], %{"lint" => [run: waits()]})

      worker = running(3)
      assert worker != pid(context)
      send(worker, {:return, {:ok, ["unused variable"]}})

      assert outcome(4) == {3, :ok, ["unused variable"]}
      assert %{type: :run_finished} = entry(5)
      await(fn -> not Process.alive?(worker) end)
    end

    test "gets the arguments, and the Session as of the request", context do
      test = self()

      run = fn args, context ->
        send(test, {:context, args, context})
        :ok = context.emit.("half")
        {:error, :no_disk}
      end

      run(context, [{"a", []}, {"b", []}], %{
        "a" => [run: run],
        "b" => [run: waits()]
      })

      thread = Shifu.thread(context.id)
      assert_receive {:context, %{}, %Context{} = seen}
      assert %Context{session_id: id, call_id: 3, thread: ^thread} = seen
      assert id == context.id
      assert %{position: 3, private: private} = seen.session
      assert private == %{}
      assert notice(:output) == {:output, 3, "half"}
      assert outcome(5) == {3, :error, :no_disk}
    end

    test "shows no more output once it is over", context do
      test = self()

      emits = fn _args, context ->
        send(test, {:running, context.call_id, context.emit})
        receive(do: ({:return, result} -> result))
      end

      session =
        run(context, [{"a", []}, {"b", []}], %{"a" => [run: emits], "b" => [run: waits()]})

      assert_receive {:running, 3, emit}
      :ok = emit.("one")
      assert notice(:output) == {:output, 3, "one"}

      # What is on its way when the call ends, or comes from a process it started.
      assert Shifu.stop(session, "s1", 3) == :ok
      assert outcome(6) == {3, :cancelled, nil}
      :ok = emit.("two")
      :ok = GenServer.call(Shifu.thread(session), {:output, 100, "of no call"})
      # Not the status: that is answered before what came earlier.
      _state = rest(context)
      refute_received {:shifu, _id, {:notice, {:output, _call_id, _piece}}}
    end

    test "shows none either while its result waits for a plugin", context do
      test = self()

      break = fn _session, entry ->
        if entry.type == :call_finished, do: raise("oops"), else: :ok
      end

      run = fn _args, context ->
        send(test, {:emit, context.emit})
        {:ok, 1}
      end

      run(context, [{"a", []}], %{"a" => [run: run]}, plugins: [{Gate, check_entry: break}])
      assert_receive {:emit, emit}
      notice(:plugin_crashed)
      :ok = emit.("late")
      _state = rest(context)
      refute_received {:shifu, _id, {:notice, {:output, _call_id, _piece}}}
    end

    test "shows its output at the pace of the agent, so a stop needn't wait", context do
      flood = fn _args, %{call_id: id, emit: emit} ->
        for n <- Stream.iterate(1, &(&1 + 1)), do: emit.({id, n})
      end

      session = run(context, [{"a", []}], %{"a" => [run: flood]})
      assert notice(:output) == {:output, 3, {3, 1}}

      for _look <- 1..50 do
        assert {:message_queue_len, left} = Process.info(pid(context), :message_queue_len)
        assert left <= 3
      end

      assert Shifu.stop(session, "s1", :run) == :ok
      assert outcome(5) == {3, :cancelled, nil}
    end

    test "shows its output while plugins are being asked", context do
      test = self()

      slow = fn _session, entry ->
        if entry.type == :custom do
          send(test, {:asked, self()})
          receive(do: (:go_on -> :ok))
        else
          :ok
        end
      end

      emits = fn _args, context ->
        receive(do: ({:emit, piece} -> :ok = context.emit.(piece)))
        {:ok, 1}
      end

      session =
        run(context, [{"a", []}], %{"a" => [run: emits]}, plugins: [{Gate, check_entry: slow}])

      await(fn -> Names.whereis({:call, context.id, 3}) end)
      sent = Task.async(fn -> Shifu.append(session, "c1", Shifu.Plugin.custom("note", nil)) end)
      assert_receive {:asked, asked}
      send(Names.whereis({:call, context.id, 3}), {:emit, "half"})
      assert notice(:output) == {:output, 3, "half"}

      send(asked, :go_on)
      assert Task.await(sent) == :ok
      assert outcome(5) == {3, :ok, 1}
    end

    test "goes on if nobody is there for its output", context do
      test = self()

      emits = fn _args, context ->
        send(test, {:emit, context.emit})
        receive(do: ({:return, result} -> result))
      end

      run(context, [{"a", []}], %{"a" => [run: emits]})
      assert_receive {:emit, emit}
      :ok = Shifu.close_session(context.id)
      assert emit.("lost") == :ok
    end

    test "is known to the agent as long as it has no outcome", context do
      run(context, [{"lint", []}, {"none", []}], %{"lint" => [run: waits()]})
      worker = running(3)
      assert outcome(5) == {4, :denied, :not_registered}

      assert %Shifu.Kernel.Branch{runtime: %Runtime{calls: %Calls{open: open}}} =
               :sys.get_state(branch(context))

      assert %Shifu.Kernel.Agent{subscribers: followers} = :sys.get_state(pid(context))

      assert %{3 => %OpenCall{status: :running, worker: {^worker, _monitor}}} = open
      assert map_size(open) == 1
      assert %Subscribers{next: next} = followers
      assert next == %{self() => 6}
    end

    test "that returns something else has failed, and what it was is kept", context do
      for {returned, index} <- Enum.with_index([:oops, {:done, 1}, {:ok, 1, 2}, {:ok, 1, a: 1}]) do
        context = %{context | id: "#{context.id} #{index}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        run(context, [{"lint", []}], %{"lint" => [run: fn _args, _context -> returned end]})
        assert {3, :error, {:invalid_output, [message], ^returned}} = outcome(4)
        assert message =~ "{:ok, value}"
        entry(5)
      end
    end

    test "that just says ok is done", context do
      run(context, [{"save", []}], %{"save" => [run: fn _args, _context -> :ok end]})
      assert outcome(4) == {3, :ok, nil}
    end

    test "may not know what it did, and is not run again", context do
      run(context, [{"post", []}], %{"post" => [run: waits()]})
      send(running(3), {:return, {:unknown, :no_answer}})
      assert outcome(4) == {3, :unknown, :no_answer}
      assert %{type: :run_finished} = entry(5)
      refute_received {:running, _id, _pid}
    end

    test "is checked against the schema of the output, in the form of JSON", context do
      schema = %{type: "object", required: ["port"], properties: %{port: %{type: "integer"}}}

      for {value, index} <- Enum.with_index([%{port: 1, by: :me}, %{port: "1"}, %{}, {:port, 1}]) do
        context = %{context | id: "#{context.id} #{index}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        tool = [output_schema: schema, run: fn _args, _context -> {:ok, value} end]
        run(context, [{"serve", []}], %{"serve" => tool})

        # What is written is what the tool returned, also if it doesn't match.
        case outcome(4) do
          {3, :ok, ^value} -> assert index == 0
          {3, :error, {:invalid_output, [message], ^value}} -> assert message =~ problem(index)
        end

        entry(5)
      end
    end

    @tag :tmp_dir
    test "can be kept in a file, whatever it returns", %{tmp_dir: dir} = context do
      storage = {Tape.Jsonl, dir: dir}
      context = %{context | storage: storage, tape: Tape.new(context.id, storage)}
      returned = {:started, self(), make_ref(), &is_atom/1}
      tool = [output_schema: %{type: "string"}, run: fn _args, _context -> {:ok, returned} end]

      run(context, [{"serve", []}], %{"serve" => tool})
      entry(5)
      assert {:ok, [%{data: %{value: value}}, _run_finished]} = Tape.read(context.tape, 4)
      assert {:invalid_output, [_not_json], ^returned} = value
    end

    defp problem(1), do: "#/port: value is not of type integer"
    defp problem(2), do: "'port'"
    defp problem(3), do: "not JSON"

    test "waits for a stop that has already arrived", context do
      session =
        start(context,
          plugins: [{Caller, calls: [{"lint", %{}, []}]}],
          toolbox: %{"lint" => [run: waits()]}
        )

      :ok = Shifu.subscribe(session)

      # The stop arrives while the request is being written.
      stop = fn _id, _expected, _entries, _opts ->
        Task.start(fn -> Shifu.stop(session, "s1", :run) end)
        await(fn -> :sys.get_state(branch(context)).runtime.stops != [] end)
      end

      FaultyTape.break(context.faults, :append, fn _id, _position, _entries, _opts -> :ok end)
      FaultyTape.break(context.faults, :append, stop)
      :ok = send_and_wait(session, "m1", "go")

      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :cancelled, nil}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(6)
      refute_received {:running, _id, _pid}
    end
  end

  describe "a call that breaks" do
    test "has failed, with the reason and without a second try", context do
      breaks = [
        fn -> raise "oops" end,
        fn -> throw(:oops) end,
        fn -> exit(:oops) end,
        fn -> Process.exit(self(), :kill) end,
        fn -> Task.await(Task.async(fn -> exit(:oops) end)) end
      ]

      texts = ["oops", ":oops", ":oops", "killed", ":oops"]

      for {{break, text}, index} <- Enum.with_index(Enum.zip(breaks, texts)) do
        context = %{context | id: "#{context.id} #{index}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        run(context, [{"lint", []}], %{"lint" => [run: fn _args, _context -> break.() end]})
        assert {3, :error, {:exit, message}} = outcome(4)
        assert message =~ text
        assert %{type: :run_finished} = entry(5)
      end
    end

    test "says so to the next agent as well", context do
      session = run(context, [{"lint", []}], %{"lint" => [run: waits()]})
      worker = running(3)
      old = suspend(context)
      send(worker, {:raise, "oops"})
      await(fn -> Process.info(old, :message_queue_len) == {:message_queue_len, 1} end)
      crash_branch(context)
      :ok = Shifu.subscribe(session, 4)
      assert outcome(4) == {3, :error, {:exit, "** (RuntimeError) oops"}}
    end
  end

  describe "a tool with a time limit" do
    test "is killed when it is over, and has failed", context do
      run(context, [{"deploy", []}], %{"deploy" => [run: waits(), timeout: 30]})
      worker = running(3)
      assert outcome(4) == {3, :error, :timeout}
      refute Process.alive?(worker)
      # As if it had been on its way.
      send(branch(context), {:run_timeout, worker})
      assert %{type: :run_finished} = entry(5)
    end

    test "keeps a result that was there just before", context do
      session = run(context, [{"deploy", []}], %{"deploy" => [run: waits(), timeout: 60_000]})
      worker = running(3)
      suspend(context)
      send(branch(context), {:run_timeout, worker})
      send(worker, {:return, {:ok, "it is up"}})

      await(fn ->
        Process.info(branch(context), :message_queue_len) == {:message_queue_len, 2}
      end)

      :sys.resume(branch(context))
      assert outcome(4) == {3, :ok, "it is up"}
      assert Shifu.status(session).calls == %{}
    end

    test "doesn't get the time again after a restart of the agent", context do
      session = run(context, [{"lint", []}], %{"lint" => [run: waits(), timeout: 600]})
      worker = running(3)
      started = System.monotonic_time(:millisecond)
      Process.sleep(300)
      crash(context)
      :ok = Shifu.subscribe(session, 4)
      assert outcome(4) == {3, :error, :timeout}
      assert System.monotonic_time(:millisecond) - started < 900
      refute Process.alive?(worker)
    end
  end

  describe "a call in the background" do
    test "belongs there from the start if the tool says so", context do
      tool = [run: waits(), background: true]
      session = run(context, [{"tests", [wake: false]}], %{"tests" => tool})
      assert %{type: :call_requested} = entry(3)
      assert %{type: :call_deferred, data: %{call_id: 3, meta: %{}}} = entry(4)
      assert %{type: :run_finished} = entry(5)
      worker = running(3)
      assert %{run: nil, calls: %{3 => call}} = Shifu.status(session)
      assert %{mode: :background, meta: %{wake: false}} = call

      crash(context)
      :ok = Shifu.subscribe(session, 6)
      send(worker, {:return, {:ok, "green"}})
      assert outcome(6) == {3, :ok, "green"}
    end

    test "is not started if the request is denied", context do
      deny = fn _session, entry ->
        if entry.type == :call_requested, do: {:deny, :no}, else: :ok
      end

      run(context, [{"tests", []}], %{"tests" => [run: waits(), background: true]},
        plugins: [{Gate, check_entry: deny}]
      )

      assert outcome(4) == {3, :denied, :no}
      assert %{type: :run_finished} = entry(5)
    end

    test "that the application moved keeps running, and outlives a stop", context do
      session =
        run(context, [{"tests", []}, {"lint", []}], %{
          "tests" => [run: waits()],
          "lint" => [run: waits()]
        })

      tests = running(3)
      running(4)

      assert Shifu.background(session, 3, %{note: "later"}) == :ok
      assert Shifu.background(session, 3) == :ok
      assert Shifu.background(session, 10) == {:rejected, :not_open}

      assert Shifu.stop(session, "s1", :run) == :ok
      assert outcome(7) == {4, :cancelled, nil}
      assert %{type: :run_finished} = entry(8)

      send(tests, {:return, {:ok, "green"}})
      assert outcome(9) == {3, :ok, "green"}
    end

    test "stays in the foreground if a plugin wants it there", context do
      deny = fn _session, entry ->
        if entry.type == :call_deferred, do: {:deny, :needed}, else: :ok
      end

      session =
        run(context, [{"model", []}], %{"model" => [run: waits()]},
          plugins: [{Gate, check_entry: deny}]
        )

      worker = running(3)
      assert Shifu.background(session, 3) == {:rejected, :needed}
      send(worker, {:return, {:ok, "answer"}})
      assert outcome(4) == {3, :ok, "answer"}
    end
  end

  describe "a result that breaks a plugin" do
    test "is kept until the plugin works again", context do
      broken = start_supervised!({Agent, fn -> true end})

      look = fn _session, entry ->
        if entry.type == :call_finished and Agent.get(broken, & &1), do: raise("oops"), else: :ok
      end

      session =
        run(
          context,
          [{"lint", []}, {"build", []}],
          %{
            "lint" => [run: fn _args, _context -> {:ok, 1} end],
            "build" => [run: waits(), timeout: 30]
          },
          plugins: [{Gate, check_entry: look}]
        )

      notice(:plugin_crashed)
      notice(:plugin_crashed)
      assert length(types(context)) == 3

      # Both results are here, and survive it if the storage breaks and the Session
      # is computed again.
      worker = await(fn -> Names.whereis({:call, context.id, 3}) end)
      assert Names.whereis({:call, context.id, 4}) == nil
      Process.exit(worker, :kill)
      await(fn -> :sys.get_state(branch(context)).runtime.calls.open[3].worker == nil end)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, _reason} = Shifu.append(session, "a1", Entry.custom("note", nil))

      Agent.update(broken, &not/1)
      await(fn -> Shifu.ask_again(session) == :ok end)
      await(fn -> List.last(types(context)) == :run_finished end)
      finished = for %{type: :call_finished, data: data} <- entries(context), do: data
      outcomes = Map.new(finished, &{&1.call_id, {&1.outcome, &1.value}})
      assert outcomes == %{3 => {:ok, 1}, 4 => {:error, :timeout}}
    end

    test "shows in the status as long as it waits, whatever else goes on", context do
      broken = start_supervised!({Agent, fn -> true end})

      look = fn _session, entry ->
        if entry.type == :call_finished and Agent.get(broken, & &1), do: raise("oops"), else: :ok
      end

      done = [run: fn _args, _context -> {:ok, 1} end]
      calls = [{"a", []}, {"b", []}]

      session =
        run(context, calls, %{"a" => done, "b" => done}, plugins: [{Gate, check_entry: look}])

      notice(:plugin_crashed)
      notice(:plugin_crashed)

      # Rounds that work in between: the loop is asked, and somebody writes a note.
      for number <- 1..5 do
        :ok = Shifu.append(session, "a#{number}", Entry.custom("note", nil))
        _state = rest(context)
        assert %{broken: [crash], wait: :calls} = Shifu.status(session)
        assert %{plugin: Gate, callback: :check_entry} = crash
      end

      Agent.update(broken, &not/1)
      :ok = Shifu.ask_again(session)
      await(fn -> List.last(types(context)) == :run_finished end)
      assert Shifu.status(session).broken == []
    end

    # The agent has the result, and the storage breaks before it hears that nobody
    # else does any more.
    test "is kept as well if its worker is gone at the same time", context do
      broken = start_supervised!({Agent, fn -> true end})

      look = fn _session, entry ->
        if entry.type == :call_finished and Agent.get(broken, & &1), do: raise("oops"), else: :ok
      end

      lint = %{"lint" => [run: fn _args, _context -> {:ok, 1} end]}
      session = run(context, [{"lint", []}], lint, plugins: [{Gate, check_entry: look}])
      notice(:plugin_crashed)
      worker = Names.whereis({:call, context.id, 3})

      suspend(context)
      FaultyTape.break(context.faults, :append, :error)
      note = Task.async(fn -> Shifu.append(session, "a1", Entry.custom("note", nil)) end)

      await(fn ->
        Process.info(branch(context), :message_queue_len) == {:message_queue_len, 1}
      end)

      Process.exit(worker, :kill)

      await(fn ->
        Process.info(branch(context), :message_queue_len) == {:message_queue_len, 2}
      end)

      :ok = :sys.resume(branch(context))
      assert {:error, _reason} = Task.await(note)

      Agent.update(broken, &not/1)
      await(fn -> Shifu.ask_again(session) == :ok end)
      await(fn -> List.last(types(context)) == :run_finished end)
      finished = Enum.find(entries(context), &(&1.type == :call_finished))
      assert %{call_id: 3, outcome: :ok, value: 1} = finished.data
    end

    # However the call ends, what a plugin refuses isn't on the Tape.
    test "is kept from everybody, whatever became of the call", context do
      deny = fn _session, entry ->
        secret? = entry.type == :call_finished and inspect(entry.data.value) =~ "secret"
        if secret?, do: {:deny, :password}, else: :ok
      end

      leave = fn ->
        spawn_link(fn -> raise "secret" end)
        Process.sleep(:infinity)
      end

      ends = [
        ok: fn -> {:ok, "secret"} end,
        error: fn -> {:error, "secret"} end,
        unknown: fn -> {:unknown, "secret"} end,
        raises: fn -> raise "secret" end,
        exits: fn -> exit({:oops, {A, :b, ["secret"]}}) end,
        linked: leave
      ]

      calls = for {name, _run} <- ends, do: {to_string(name), []}

      toolbox =
        for {name, run} <- ends,
            into: %{},
            do: {to_string(name), [run: fn _args, _context -> run.() end]}

      session = run(context, calls, toolbox, plugins: [{Gate, check_entry: deny}])
      await(fn -> List.last(types(context)) == :run_finished end)
      refute inspect(entries(context), limit: :infinity) =~ "secret"

      values = for %{type: :call_finished, data: d} <- entries(context), do: {d.outcome, d.value}
      failed = {:result_denied, %{was: :error, reason: :password}}
      assert Enum.count(values, &(&1 == failed)) == 3
      assert {:result_denied, %{was: :ok, reason: :password}} in values
      assert {:unknown, {:denied, :password}} in values
      # Arguments are left out before anybody looks.
      assert {:error, {:exit, "exited in A.b/1: :oops"}} in values
      assert Shifu.status(session).calls == %{}
    end

    test "says so in the log without the content", context do
      break = fn _session, entry ->
        if entry.type == :call_finished, do: raise("oops"), else: :ok
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          run = fn _args, _context -> {:ok, "hunter2"} end

          session =
            run(context, [{"a", []}], %{"a" => [run: run]}, plugins: [{Gate, check_entry: break}])

          notice(:plugin_crashed)
          assert Shifu.stop(session, "s1", :run) == :ok
          assert notice(:unchecked_result) == {:unchecked_result, 3, {:ok, "hunter2"}}
        end)

      assert log =~ "unchecked_result"
      # The log has what other tests do at the same time as well.
      refute log =~ "hunter2"
    end

    test "doesn't keep a stop from ending the call", context do
      break = fn _session, entry ->
        if entry.type == :call_finished, do: raise("oops"), else: :ok
      end

      session =
        run(context, [{"lint", []}], %{"lint" => [run: fn _args, _context -> {:ok, 1} end]},
          plugins: [{Gate, check_entry: break}]
        )

      notice(:plugin_crashed)
      assert Shifu.stop(session, "s1", :run) == :ok

      # What it was is known, but nobody could check it.
      assert outcome(5) == {3, :result_denied, %{was: :ok, reason: {:plugin_crashed, Gate}}}
      assert notice(:unchecked_result) == {:unchecked_result, 3, {:ok, 1}}
      assert %{type: :run_finished} = entry(6)
    end

    test "that says nothing is just written after a stop", context do
      break = fn _session, entry ->
        if entry.type == :call_finished, do: raise("oops"), else: :ok
      end

      session =
        run(
          context,
          [{"post", []}],
          %{"post" => [run: fn _args, _context -> {:unknown, :no_answer} end]},
          plugins: [{Gate, check_entry: break}]
        )

      notice(:plugin_crashed)
      assert Shifu.stop(session, "s1", :run) == :ok
      assert outcome(5) == {3, :unknown, {:plugin_crashed, Gate}}
      assert %{type: :run_finished} = entry(6)
    end
  end

  describe "a stop" do
    test "of the Run kills the workers", context do
      session =
        run(context, [{"a", []}, {"b", []}], %{"a" => [run: waits()], "b" => [run: waits()]})

      workers = for id <- 3..4, do: running(id)
      assert Shifu.stop(session, "s1", :run) == :ok
      assert send_and_wait(session, "m2", "and then this") == :ok

      finished = fn -> Enum.filter(entries(context), &(&1.type == :call_finished)) end
      await(fn -> length(finished.()) == 2 end)
      outcomes = Map.new(finished.(), &{&1.data.call_id, {&1.data.outcome, &1.data.value}})
      assert outcomes == %{3 => {:cancelled, nil}, 4 => {:cancelled, nil}}
      refute Enum.any?(workers, &Process.alive?/1)
    end

    test "of a call lets the Run go on", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      running(3)
      assert Shifu.stop(session, "s1", 3) == :ok
      assert Shifu.stop(session, "s1", 3) == :ok
      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :cancelled, nil}
      assert %{type: :run_finished, data: %{reason: :done}} = entry(6)
      assert Shifu.stop(session, "s2", 3) == {:rejected, :not_open}
      assert Shifu.background(session, 3) == {:rejected, :not_open}
    end

    test "that comes twice counts once", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      running(3)
      old = suspend(context)
      stops = for id <- 1..2, do: Task.async(fn -> Shifu.stop(session, id, 3) end)
      await(fn -> Process.info(old, :message_queue_len) == {:message_queue_len, 2} end)
      :sys.resume(old)
      assert Task.await_many(stops) == [:ok, :ok]
      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :cancelled, nil}
    end

    # The result is there first, but its turn comes after the stop.
    defp stop_then_result(context, session, target, worker, result) do
      old = suspend(context)
      stop = Task.async(fn -> Shifu.stop(session, "s1", target) end)
      queued = &(Process.info(old, :message_queue_len) == {:message_queue_len, &1})
      await(fn -> queued.(1) end)
      send(worker, result)
      await(fn -> queued.(2) end)
      :sys.resume(old)
      assert Task.await(stop) == :ok
    end

    test "takes a result that is there already as it is", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      worker = running(3)
      stop_then_result(context, session, :run, worker, {:return, {:ok, "T-7"}})
      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :ok, "T-7"}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(6)
      await(fn -> not Process.alive?(worker) end)
    end

    test "takes such a result even if its worker is gone since then", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      worker = running(3)
      old = suspend(context)
      stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
      queued = &(Process.info(old, :message_queue_len) == {:message_queue_len, &1})
      await(fn -> queued.(1) end)
      send(worker, {:return, {:ok, "T-7"}})
      await(fn -> queued.(2) end)
      Process.exit(worker, :kill)
      await(fn -> queued.(3) end)
      :sys.resume(old)
      assert Task.await(stop) == :ok
      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :ok, "T-7"}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(6)
    end

    # The agent looks for the worker of a call before it hears that it is gone.
    test "waits for the last word of a worker that is gone", context do
      tools = %{"ticket" => [run: waits(), timeout: 60_000]}
      session = run(context, [{"ticket", []}], tools)
      worker = running(3)
      _state = rest(context)
      test = self()

      :sys.replace_state(branch(context), fn %{runtime: %{calls: %{open: %{3 => open}}}} = state ->
        Process.demonitor(elem(open.worker, 1))
        send(test, {:monitor, elem(open.worker, 1)})
        state
      end)

      assert_receive {:monitor, monitor}
      Process.exit(worker, :kill)
      await(fn -> not Process.alive?(worker) end)
      send(branch(context), {:run_timeout, worker})
      assert Shifu.stop(session, "s1", :run) == :ok
      _state = rest(context)
      assert List.last(types(context)) == :stop_requested

      send(branch(context), {:DOWN, monitor, :process, worker, :killed})
      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :error, {:exit, "killed"}}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(6)
    end

    test "tells how a worker ended that broke before the stop, and ends the Run", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      worker = running(3)
      old = suspend(context)
      stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
      queued = &(Process.info(old, :message_queue_len) == {:message_queue_len, &1})
      await(fn -> queued.(1) end)
      Process.exit(worker, :kill)
      await(fn -> queued.(2) end)
      :sys.resume(old)
      assert Task.await(stop) == :ok
      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :error, {:exit, "killed"}}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(6)
    end

    test "still has plugins check such a result", context do
      deny = fn _session, entry ->
        if entry.type == :call_finished, do: {:deny, :secret}, else: :ok
      end

      session =
        run(context, [{"ticket", []}], %{"ticket" => [run: waits()]},
          plugins: [{Gate, check_entry: deny}]
        )

      stop_then_result(context, session, 3, running(3), {:return, {:ok, "T-7"}})
      assert %{type: :stop_requested} = entry(4)
      assert outcome(5) == {3, :result_denied, %{was: :ok, reason: :secret}}
    end

    test "is carried on after the agent broke right after it", context do
      session = run(context, [{"model", []}], %{"model" => [run: waits()]})
      worker = running(3)
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/4)
      assert {:error, {:no_reply, _reason}} = Shifu.stop(session, "s1", :run)

      await(fn -> List.last(types(context)) == :run_finished end)
      assert [_input, _model, _stop, %{data: %{outcome: :cancelled}}, _end] = entries(context)
      await(fn -> not Process.alive?(worker) end)
    end
  end

  describe "after a restart of the agent" do
    test "a worker goes on, and there is only one", context do
      session =
        run(context, [{"tests", []}], %{"tests" => [run: waits()]})

      worker = running(3)
      crash(context)
      :ok = Shifu.subscribe(session, 4)
      # The tool may receive messages itself, and none of them is from Shifu.
      assert %{calls: %{3 => _call}} = Shifu.status(session)
      assert Process.info(worker, :message_queue_len) == {:message_queue_len, 0}

      send(worker, {:return, {:ok, "green"}})
      assert outcome(4) == {3, :ok, "green"}
      refute_received {:running, _id, _pid}
    end

    test "a result that was reported to the one before is not lost", context do
      session = run(context, [{"tests", []}], %{"tests" => [run: waits()]})
      worker = running(3)
      old = suspend(context)
      send(worker, {:return, {:ok, "green"}})

      await(fn ->
        match?({:message_queue_len, n} when n > 0, Process.info(old, :message_queue_len))
      end)

      crash_branch(context)
      :ok = Shifu.subscribe(session, 4)

      assert outcome(4) == {3, :ok, "green"}
      assert %{type: :run_finished} = entry(5)
      await(fn -> not Process.alive?(worker) end)

      # As if it had been reported to both.
      GenServer.cast(branch(context), {:result, worker, {:ok, "green"}})
      assert %{position: 5} = Shifu.status(session)
    end

    test "and of the storage alike", context do
      session = run(context, [{"tests", []}], %{"tests" => [run: waits()]})
      worker = running(3)
      FaultyTape.break(context.faults, :append, :error)
      send(worker, {:return, {:ok, "green"}})

      assert outcome(4) == {3, :ok, "green"}
      assert %{type: :run_finished} = entry(5)
      assert %{calls: calls} = Shifu.status(session)
      assert calls == %{}
    end

    test "a worker whose result is written is let go", context do
      run(context, [{"a", []}], %{"a" => [run: waits()]})
      worker = running(3)

      # Written, but the worker isn't told.
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/4)
      send(worker, {:return, {:ok, "a"}})
      await(fn -> List.last(types(context)) == :run_finished end)
      await(fn -> not Process.alive?(worker) end)
      assert [_input, _a, %{data: %{outcome: :ok}}, _end] = entries(context)
    end

    test "a call that is written but didn't start is lost", context do
      tool = [run: waits()]

      session =
        start(context, plugins: [{Caller, calls: [{"a", %{}, []}]}], toolbox: %{"a" => tool})

      FaultyTape.break(context.faults, :append, fn _id, _position, _entries, _opts -> :ok end)
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/4)
      :ok = send_and_wait(session, "m1", "go")
      await(fn -> List.last(types(context)) == :run_finished end)
      # Nobody can tell this from one that ran and was killed.
      assert [_input, _a, %{data: %{outcome: :unknown, value: :lost}}, _end] = entries(context)
      refute_received {:running, _id, _pid}
    end
  end

  describe "after a restart of the whole Session" do
    defp restart(context, toolbox, opts \\ []) do
      :ok = Shifu.close_session(context.id)
      # Without an input: whatever happens now comes from the Tape.
      session =
        start(context,
          plugins: opts[:plugins] || [{Caller, calls: [{"tool", %{}, []}]}],
          toolbox: toolbox
        )

      :ok = Shifu.subscribe(session, opts[:from] || 4)
      session
    end

    test "nobody knows what became of a call, and it doesn't run again", context do
      run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      running(3)
      session = restart(context, %{"tool" => [run: waits()]})
      assert outcome(4) == {3, :unknown, :lost}
      assert %{type: :run_finished, data: %{reason: :done}} = entry(5)
      refute_received {:running, _id, _pid}
      assert %{calls: calls, run: nil} = Shifu.status(session)
      assert calls == %{}
    end

    test "that goes for the background too, and for a tool that is gone", context do
      tools = [{"tool", []}, {"other", []}]
      waits = [run: waits(), background: true]
      run(context, tools, %{"tool" => waits, "other" => waits})
      for id <- [3, 5], do: running(id)
      await(fn -> List.last(types(context)) == :run_finished end)
      # The tool is gone from the toolbox, so the list is new and written at 8.
      restart(context, %{}, from: 8)
      assert outcome(9) == {3, :unknown, :lost}
      assert outcome(10) == {5, :unknown, :lost}
    end

    test "a call whose worker went down with it is taken for lost, not for crashed", context do
      session = run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      worker = running(3)

      # As if the agent had found the name of a worker that is gone.
      send(branch(context), {:DOWN, make_ref(), :process, spawn(fn -> :ok end), :noproc})
      send(branch(context), {:DOWN, make_ref(), :process, worker, :noproc})
      assert outcome(4) == {3, :unknown, :lost}
      await(fn -> Shifu.status(session).run == nil end)
    end

    test "a stop is carried on", context do
      session = run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      running(3)

      FaultyTape.break(context.faults, :append, fn id, expected, entries, opts ->
        :ok = FaultyTape.append(id, expected, entries, opts)
        die(:session)
      end)

      assert {:error, _reason} = Shifu.stop(session, "s1", :run)
      await(fn -> Names.whereis({:session, context.id}) == nil end)
      start_again(context, plugins: [{Caller, calls: []}], toolbox: %{"tool" => [run: waits()]})
      await(fn -> List.last(types(context)) == :run_finished end)
      assert [_input, _call, %{type: :stop_requested}, finished, ended] = entries(context)
      assert %{outcome: :cancelled, value: nil} = finished.data
      assert %{reason: :stopped} = ended.data
    end
  end

  # Runs one Run and has something happen around each group that is written.
  describe "whatever breaks, and whenever" do
    @breaks [
      agent_before: &__MODULE__.kill/4,
      agent_after: &__MODULE__.write_and_kill/4,
      storage: :error,
      storage_answer: :lost_answer
    ]

    def kill(_id, _expected, _entries, _opts) do
      die(:agent)
      exit(:gone)
    end

    def write_and_kill(id, expected, entries, opts) do
      :ok = FaultyTape.append(id, expected, entries, opts)
      die(:agent)
      exit(:gone)
    end

    # Six groups: the list of plugins, the input, two requests, two results, the end of the Run.
    for {name, _break} <- @breaks, group <- 1..6 do
      test "every call runs once and ends once: #{name}, group #{group}", context do
        runs = start_supervised!({Agent, fn -> [] end})

        run = fn _args, context ->
          Agent.update(runs, &[context.call_id | &1])
          {:ok, context.call_id}
        end

        calls = [{"a", %{}, []}, {"b", %{}, []}]
        toolbox = %{"a" => [run: run], "b" => [run: run]}

        for _time <- 2..unquote(group)//1,
            do:
              FaultyTape.break(context.faults, :append, fn _id, _position, _entries, _opts ->
                :ok
              end)

        FaultyTape.break(context.faults, :append, @breaks[unquote(name)])
        session = start(context, plugins: [{Caller, calls: calls}], toolbox: toolbox)

        await(fn -> send_and_wait(session, "m1", "go") == :ok end)

        await(fn -> List.last(types(context)) == :run_finished end)

        assert Enum.sort(types(context)) ==
                 Enum.sort([
                   :input_received,
                   :call_requested,
                   :call_requested,
                   :call_finished,
                   :call_finished,
                   :run_finished
                 ])

        # A request that is on the Tape without the agent knowing may have been
        # started, so nobody starts it again.
        finished = for %{type: :call_finished, data: data} <- entries(context), do: data
        lost = for %{outcome: :unknown, value: :lost, call_id: id} <- finished, do: id
        assert runs |> Agent.get(& &1) |> Enum.sort() == [3, 4] -- lost
        assert lost == [] or unquote(group) in 3..4
      end
    end
  end

  test "a stop while a result before it is written keeps a cancelled call from starting",
       context do
    test = self()
    session = start(context, toolbox: %{"a" => [run: waits()], "b" => [run: waits()]})
    :ok = Shifu.call(session, "a", %{}, id: "1")
    assert_receive {:running, _first, a}
    :ok = Shifu.call(session, "b", %{}, id: "2")
    assert_receive {:running, second, _b}
    branch = branch(context)

    held = fn _id, _at, _entries, _opts ->
      send(test, {:held, self()})
      receive(do: (:go_on -> :ok))
    end

    # The first result can't be written. So it waits, and is seen to with the other
    # call once the Session is computed again.
    FaultyTape.break(context.faults, :append, :error)
    FaultyTape.break(context.faults, :append, held)
    send(a, {:return, :ok})

    # The stop comes while that result is written, with the other call still to see to.
    assert_receive {:held, writer}
    stopping = Task.async(fn -> Shifu.stop(session, "s1", second) end)
    await(fn -> :sys.get_state(branch).runtime.stops != [] end)
    send(writer, :go_on)

    assert Task.await(stopping) == :ok
    await(fn -> match?(%{calls: calls} when calls == %{}, Shifu.status(session)) end)
    assert branch(context) == branch
  end
end
