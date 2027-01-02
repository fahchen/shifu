defmodule Shifu.CallsTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Execution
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
    assert_receive {:running, ^id, pid}
    pid
  end

  defp entry({line, number}, timeout \\ 300) do
    assert_receive {:shifu, _id, {:entry, %Entry{line: ^line, number: ^number} = entry}}, timeout
    entry
  end

  defp notice(kind) do
    assert_receive {:shifu, _id, {:notice, notice}} when elem(notice, 0) == kind
    notice
  end

  defp outcome(position, timeout \\ 300) do
    assert %Entry{type: :call_finished, data: data} = entry(position, timeout)
    {data.call_id, data.outcome, data.value}
  end

  # Where the Run goes on, and what doesn't run again then is lost.
  defp restarted(position) do
    assert %Entry{type: :run_restarted, data: data} = entry(position)
    {data.reason, data.kept}
  end

  describe "a call" do
    test "runs outside of the thread, and its result is written", context do
      run(context, [{"lint", []}], %{"lint" => [run: waits()]})

      worker = running({"main", 4})
      assert worker != thread(context)
      send(worker, {:return, {:ok, ["unused variable"]}})

      assert outcome({"main", 5}) == {{"main", 4}, :ok, ["unused variable"]}
      assert %{type: :run_finished} = entry({"main", 6})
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
      assert %Context{session_id: id, call_id: {"main", 4}, thread: ^thread} = seen
      assert id == context.id
      assert %{line: "main", number: 4, private: private} = seen.session
      assert private == %{}
      assert notice(:output) == {:output, {"main", 4}, "half"}
      assert outcome({"main", 6}) == {{"main", 4}, :error, :no_disk}
    end

    test "shows no more output once it is over", context do
      test = self()

      emits = fn _args, context ->
        send(test, {:running, context.call_id, context.emit})
        receive(do: ({:return, result} -> result))
      end

      session =
        run(context, [{"a", []}, {"b", []}], %{"a" => [run: emits], "b" => [run: waits()]})

      assert_receive {:running, {"main", 4}, emit}
      :ok = emit.("one")
      assert notice(:output) == {:output, {"main", 4}, "one"}

      # What is on its way when the call ends, or comes from a process it started.
      assert Shifu.stop(session, "s1", {"main", 4}) == :ok
      assert outcome({"main", 7}) == {{"main", 4}, :cancelled, nil}
      :ok = emit.("two")
      :ok = GenServer.call(Shifu.thread(session), {:output, {"main", 101}, 1, "of no call"})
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

    test "shows its output at the pace of the thread, so a stop needn't wait", context do
      flood = fn _args, %{call_id: id, emit: emit} ->
        for n <- Stream.iterate(1, &(&1 + 1)), do: emit.({id, n})
      end

      session = run(context, [{"a", []}], %{"a" => [run: flood]})
      assert notice(:output) == {:output, {"main", 4}, {{"main", 4}, 1}}

      for _look <- 1..50 do
        assert {:message_queue_len, left} = Process.info(thread(context), :message_queue_len)
        assert left <= 3
      end

      assert Shifu.stop(session, "s1", :run) == :ok
      assert outcome({"main", 6}) == {{"main", 4}, :cancelled, nil}
    end

    test "shows its output while plugins are being asked", context do
      test = self()

      slow = fn _session, entry ->
        if entry.type == :custom_recorded do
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

      await(fn -> worker(context, {"main", 4}) end)
      sent = Task.async(fn -> Shifu.append(session, "c1", Shifu.Plugin.custom("note", nil)) end)
      assert_receive {:asked, asked}
      send(worker(context, {"main", 4}), {:emit, "half"})
      assert notice(:output) == {:output, {"main", 4}, "half"}

      send(asked, :go_on)
      assert Task.await(sent) == :ok
      assert outcome({"main", 6}) == {{"main", 4}, :ok, 1}
    end

    test "shows only the output of its last try, and none once it is over", context do
      test = self()

      run = fn _args, context ->
        send(test, {:emit, self(), context.emit})
        receive(do: ({:return, result} -> result))
      end

      tool = [run: run, max_retries: 1, retry_delay: 1]
      run(context, [{"a", []}], %{"a" => tool})
      assert_receive {:emit, first, late}
      send(first, {:return, {:error, :down}})
      notice(:retrying)
      assert_receive {:emit, second, emit}
      :ok = late.("one")
      :ok = emit.("two")
      assert notice(:output) == {:output, {"main", 4}, "two"}

      send(second, {:return, {:ok, 1}})
      assert outcome({"main", 5}) == {{"main", 4}, :ok, 1}
      :ok = emit.("three")
      refute_received {:shifu, _id, {:notice, {:output, _call, _piece}}}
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

    test "is known to the thread as long as it has no outcome", context do
      run(context, [{"lint", []}, {"none", []}], %{"lint" => [run: waits()]})
      running({"main", 4})
      assert outcome({"main", 6}) == {{"main", 5}, :denied, :not_registered}
      plugin = plugin(context, Shifu.Toolbox)

      assert %Shifu.Kernel.Thread{runtime: %Runtime{calls: %Calls{open: open}, news: news}} =
               :sys.get_state(thread(context))

      assert %{{"main", 4} => %OpenCall{status: :running, plugin: {^plugin, Shifu.Toolbox}}} =
               open

      assert map_size(open) == 1
      assert %Subscribers{seen: seen} = news.subscribers
      assert seen == %{self() => %{"main" => 6}}
    end

    test "that returns something else has failed, and what it was is kept", context do
      for {returned, index} <- Enum.with_index([:oops, {:done, 1}, {:ok, 1, 2}, {:ok, 1, a: 1}]) do
        context = %{context | id: "#{context.id} #{index}"}
        run(context, [{"lint", []}], %{"lint" => [run: fn _args, _context -> returned end]})

        assert {{"main", 4}, :error, {:invalid_output, [message], ^returned}} =
                 outcome({"main", 5})

        assert message =~ "{:ok, value}"
        entry({"main", 6})
      end
    end

    test "that just says ok is done", context do
      run(context, [{"save", []}], %{"save" => [run: fn _args, _context -> :ok end]})
      assert outcome({"main", 5}) == {{"main", 4}, :ok, nil}
    end

    test "may not know what it did, and is not run again", context do
      run(context, [{"post", []}], %{"post" => [run: waits()]})
      send(running({"main", 4}), {:return, {:unknown, :no_answer}})
      assert outcome({"main", 5}) == {{"main", 4}, :unknown, :no_answer}
      assert %{type: :run_finished} = entry({"main", 6})
      refute_received {:running, _id, _pid}
    end

    test "is checked against the schema of the output, in the form of JSON", context do
      schema = %{type: "object", required: ["port"], properties: %{port: %{type: "integer"}}}

      for {value, index} <- Enum.with_index([%{port: 1, by: :me}, %{port: "1"}, %{}, {:port, 1}]) do
        context = %{context | id: "#{context.id} #{index}"}
        tool = [output_schema: schema, run: fn _args, _context -> {:ok, value} end]
        run(context, [{"serve", []}], %{"serve" => tool})

        # What is written is what the tool returned, also if it doesn't match.
        case outcome({"main", 5}) do
          {{"main", 4}, :ok, ^value} ->
            assert index == 0

          {{"main", 4}, :error, {:invalid_output, [message], ^value}} ->
            assert message =~ problem(index)
        end

        entry({"main", 6})
      end
    end

    @tag :tmp_dir
    test "can be kept in a file, whatever it returns", %{tmp_dir: dir} = context do
      storage = {Tape.Jsonl, dir: dir}
      context = %{context | storage: storage, tape: Tape.new(context.id, storage)}
      returned = {:started, self(), make_ref(), &is_atom/1}
      tool = [output_schema: %{type: "string"}, run: fn _args, _context -> {:ok, returned} end]

      run(context, [{"serve", []}], %{"serve" => tool})
      # Each entry is written to the disk, which takes longer on a busy machine.
      await(fn -> length(written(context)) == 2 end)
      assert [%{data: %{value: value}}, _run_finished] = written(context)
      assert {:invalid_output, [_not_json], ^returned} = value
    end

    # After the request of the call.
    defp written(context) do
      {:ok, lines} = Tape.read(context.tape, %{"main" => 4})
      Map.get(lines, "main", [])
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
      stop = fn _id, _line, _expected, _entries, _opts ->
        meanwhile(fn -> Shifu.stop(session, "s1", :run) end)
      end

      FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
        :ok
      end)

      FaultyTape.break(context.faults, :append, stop)
      :ok = send_and_wait(session, "m1", "go")

      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :cancelled, nil}
      assert %{type: :run_finished, data: %{status: :cancelled}} = entry({"main", 7})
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
        run(context, [{"lint", []}], %{"lint" => [run: fn _args, _context -> break.() end]})
        assert {{"main", 4}, :error, {:exit, message}} = outcome({"main", 5})
        assert message =~ text
        assert %{type: :run_finished} = entry({"main", 6})
      end
    end

    test "says so also if the Tape is read again first", context do
      session = run(context, [{"lint", []}], %{"lint" => [run: waits()]})
      worker = running({"main", 4})
      old = suspend(context)
      :ok = outdate(context)
      send(worker, {:raise, "oops"})
      await(fn -> Process.info(old, :message_queue_len) == {:message_queue_len, 2} end)
      :ok = :sys.resume(old)
      :ok = Shifu.subscribe(session, %{"main" => 3})
      assert outcome({"main", 5}) == {{"main", 4}, :error, {:exit, "** (RuntimeError) oops"}}
    end
  end

  describe "a tool with a time limit" do
    test "is killed when it is over, and has failed", context do
      run(context, [{"deploy", []}], %{"deploy" => [run: waits(), timeout: 30]})
      worker = running({"main", 4})
      assert outcome({"main", 5}) == {{"main", 4}, :error, :timeout}
      refute Process.alive?(worker)
      # As if they had been on their way.
      send(plugin(context, Shifu.Toolbox), {:timeout, make_ref(), Execution})
      GenServer.cast(plugin(context, Shifu.Toolbox), {:cancel, {"main", 4}})
      assert %{type: :run_finished} = entry({"main", 6})
    end

    test "keeps a result that was there just before", context do
      session = run(context, [{"deploy", []}], %{"deploy" => [run: waits(), timeout: 60_000]})
      worker = running({"main", 4})
      plugin = plugin(context, Shifu.Toolbox)
      %{executions: %{{"main", 4} => %{timer: timer}}} = :sys.get_state(plugin)
      :ok = :sys.suspend(plugin)
      send(plugin, {:timeout, timer, Execution})
      send(worker, {:return, {:ok, "it is up"}})
      queue = fn -> plugin |> Process.info(:message_queue_len) |> elem(1) end
      # The result, and the end of the task.
      await(fn -> queue.() == 3 end)
      :ok = :sys.resume(plugin)
      assert outcome({"main", 5}) == {{"main", 4}, :ok, "it is up"}
      assert Shifu.status(session).calls == %{}
    end

    test "doesn't get the time again when the Tape is read again", context do
      session = run(context, [{"lint", []}], %{"lint" => [run: waits(), timeout: 600]})
      worker = running({"main", 4})
      started = System.monotonic_time(:millisecond)
      Process.sleep(300)
      reread(context)
      :ok = Shifu.subscribe(session, %{"main" => 3})
      assert outcome({"main", 5}, 400) == {{"main", 4}, :error, :timeout}
      assert System.monotonic_time(:millisecond) - started < 900
      refute Process.alive?(worker)
    end
  end

  describe "a call that fails" do
    # Fails that often, and tells the test of each try.
    defp fails(times, reason \\ :down) do
      test = self()
      tries = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

      fn _args, context ->
        try = Agent.get_and_update(tries, &{&1 + 1, &1 + 1})
        send(test, {:try, try, context})
        if try <= times, do: {:error, reason}, else: {:ok, try}
      end
    end

    test "runs once if its tool doesn't say otherwise", context do
      run(context, [{"read", []}], %{"read" => [run: fails(1)]})
      assert outcome({"main", 5}) == {{"main", 4}, :error, :down}
      assert %{type: :run_finished} = entry({"main", 6})
      assert_received {:try, 1, _context}
      refute_received {:try, 2, _context}
      refute_received {:shifu, _id, {:notice, {:retrying, _call_id, _reason}}}
    end

    test "is tried again, and stays one call with one outcome", context do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          tool = [run: fails(2, "hunter2"), max_retries: 3, retry_delay: 1]
          session = run(context, [{"read", []}], %{"read" => tool})
          for _time <- 1..2, do: assert(notice(:retrying) == {:retrying, {"main", 4}, "hunter2"})
          assert outcome({"main", 5}) == {{"main", 4}, :ok, 3}
          assert %{type: :run_finished} = entry({"main", 6})
          assert Shifu.status(session).calls == %{}
        end)

      assert [:run_started, :input_received, :call_requested, :call_finished, :run_finished] ==
               types(context)

      refute_received {:try, 4, _context}
      # No plugin has checked the reason.
      assert log =~ "is tried again"
      refute log =~ "hunter2"

      # To a service it is the same request.
      assert_received {:try, 1, one}
      assert_received {:try, 2, two}
      assert Context.idempotency_key(one) == Context.idempotency_key(two)
    end

    test "has the last failure for its outcome", context do
      tool = [run: waits(), timeout: 30, max_retries: 2, retry_delay: 1]
      run(context, [{"read", []}], %{"read" => tool})
      send(running({"main", 4}), {:raise, "oops"})
      Process.exit(running({"main", 4}), :kill)
      running({"main", 4})
      assert notice(:retrying) == {:retrying, {"main", 4}, {:exit, "** (RuntimeError) oops"}}
      assert notice(:retrying) == {:retrying, {"main", 4}, {:exit, "killed"}}
      assert outcome({"main", 5}) == {{"main", 4}, :error, :timeout}
    end

    test "shows no more output of a try once that is over", context do
      test = self()

      run = fn _args, context ->
        send(test, {:emit, self(), context.emit})
        receive(do: ({:return, result} -> result))
      end

      tool = [run: run, max_retries: 1, retry_delay: 1]
      run(context, [{"read", []}], %{"read" => tool})
      assert_receive {:emit, one, emit}
      :ok = emit.("one")
      assert notice(:output) == {:output, {"main", 4}, "one"}
      send(one, {:return, {:error, :down}})
      notice(:retrying)

      assert_receive {:emit, two, emit_again}
      # From a process that the first one has left.
      :ok = emit.("late")
      :ok = emit_again.("two")
      assert notice(:output) == {:output, {"main", 4}, "two"}
      send(two, {:return, :ok})
      assert outcome({"main", 5}) == {{"main", 4}, :ok, nil}
    end

    test "is stopped at once while it waits for the next try", context do
      tool = [run: fails(1), max_retries: 1, retry_delay: 60_000]
      session = run(context, [{"read", []}], %{"read" => tool})
      notice(:retrying)
      # The tool may be that fast that the plugins are still asked what comes next.
      await(fn -> match?(%{wait: :calls}, Shifu.status(session)) end)
      assert %{calls: %{{"main", 4} => %{outcome: nil}}} = Shifu.status(session)
      assert Shifu.stop(session, "s1", :run) == :ok
      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :cancelled, nil}
      assert %{type: :run_finished, data: %{status: :cancelled}} = entry({"main", 7})
      refute_received {:try, 2, _context}
    end

    test "is tried again as well after a crash of the supervisor of its tasks", context do
      tool = [run: waits(), max_retries: 1, retry_delay: 1]
      run(context, [{"read", []}], %{"read" => tool})
      one = running({"main", 4})
      workers = Names.whereis({:workers, context.id})
      Process.exit(workers, :kill)
      two = running({"main", 4})
      assert two != one
      await(fn -> not Process.alive?(one) end)
      send(two, {:return, {:ok, 2}})
      assert restarted({"main", 5}) == {:run_crashed, []}
      assert outcome({"main", 6}) == {{"main", 4}, :ok, 2}
    end
  end

  describe "if the process of a plugin breaks" do
    defp brings(name, run) do
      tool = %Shifu.Tool{name: name, input_schema: %{}, run: run, background: true}
      {Gate, init: fn _thread -> %{tools: [tool]} end}
    end

    test "the calls of its tools have failed, and those of others go on", context do
      calls = [{"tests", []}, {"lint", []}, {"build", []}]
      tools = %{"lint" => [run: waits(), max_retries: 5], "build" => [run: waits()]}
      session = run(context, calls, tools, plugins: [brings("tests", waits())])
      tests = running({"main", 4})
      lint = running({"main", 6})
      build = running({"main", 7})
      crash_plugin(context, Shifu.Toolbox)

      crashed = {:plugin_crashed, Shifu.Toolbox}
      assert outcome({"main", 8}) == {{"main", 6}, :error, crashed}
      assert outcome({"main", 9}) == {{"main", 7}, :error, crashed}
      for worker <- [lint, build], do: await(fn -> not Process.alive?(worker) end)
      assert %{type: :run_finished} = entry({"main", 10})

      send(tests, {:return, {:ok, "green"}})
      assert outcome({"main", 11}) == {{"main", 4}, :ok, "green"}
      assert Shifu.status(session).calls == %{}
      # Not even with retries.
      refute_received {:running, _id, _pid}
    end

    test "a call of it that was to be stopped is cancelled", context do
      session = run(context, [{"lint", []}], %{"lint" => [run: waits()]})
      running({"main", 4})
      plugin = plugin(context, Shifu.Toolbox)
      :ok = :sys.suspend(plugin)
      assert Shifu.stop(session, "s1", :run) == :ok
      Process.exit(plugin, :kill)
      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :cancelled, nil}
      assert %{type: :run_finished, data: %{status: :cancelled}} = entry({"main", 7})
    end

    test "a call that is asked for meanwhile starts once it is back", context do
      session = start(context, run: :stays_open, toolbox: %{"lint" => [run: waits()]})
      _state = rest(context)
      plugin = plugin(context, Shifu.Toolbox)
      Process.exit(plugin, :kill)
      assert push_and_wait(session, {:call, "lint", %{}}, id: "1") == :ok
      send(running({"main", 3}), {:return, {:ok, 1}})
      await(fn -> types(context) == [:run_started, :call_requested, :call_finished] end)
      assert %{data: %{outcome: :ok}} = List.last(entries(context))
    end
  end

  describe "the time limit of a call that runs" do
    test "can be shorter from now on, and may be over by that", context do
      ten_minutes = [run: waits(), timeout: 600_000]
      session = run(context, [{"deploy", []}], %{"deploy" => ten_minutes})
      worker = running({"main", 4})
      assert Shifu.set_timeout(session, {"main", 4}, 1) == :ok
      assert outcome({"main", 5}) == {{"main", 4}, :error, :timeout}
      assert %{type: :run_finished} = entry({"main", 6})
      refute Process.alive?(worker)
    end

    test "can be longer, and the tool goes on", context do
      session = run(context, [{"deploy", []}], %{"deploy" => [run: waits(), timeout: 400]})
      worker = running({"main", 4})
      assert Shifu.set_timeout(session, {"main", 4}, :infinity) == :ok
      # That much later its first limit would be over.
      Process.sleep(500)
      send(worker, {:return, {:ok, "it is up"}})
      assert outcome({"main", 5}) == {{"main", 4}, :ok, "it is up"}
      refute_received {:running, _id, _pid}
    end

    test "is for the tries to come as well", context do
      tool = [run: waits(), max_retries: 1, retry_delay: 1]
      session = run(context, [{"deploy", []}], %{"deploy" => tool})
      running({"main", 4})
      assert Shifu.set_timeout(session, {"main", 4}, 20) == :ok
      assert notice(:retrying) == {:retrying, {"main", 4}, :timeout}
      running({"main", 4})
      assert outcome({"main", 5}) == {{"main", 4}, :error, :timeout}
    end

    test "can be changed while the Tape can't be read", context do
      session = run(context, [{"deploy", []}], %{"deploy" => [run: waits(), timeout: 600_000]})
      worker = running({"main", 4})
      FaultyTape.break(context.faults, :append, :error)
      for _time <- 1..2, do: FaultyTape.break(context.faults, :read, :error)
      assert {:error, _reason} = Shifu.append(session, "a1", Entry.custom_recorded("note", nil))
      assert %{state: :storage_down} = Shifu.status(session)
      assert Shifu.set_timeout(session, {"main", 10}, 1) == {:rejected, :not_open}
      assert Shifu.set_timeout(session, {"main", 4}, 1) == :ok
      await(fn -> not Process.alive?(worker) end)
      assert outcome({"main", 5}, 400) == {{"main", 4}, :error, :timeout}
    end

    test "is not to be had for what doesn't run", context do
      session = start(context, toolbox: %{"deploy" => [run: waits()]})
      assert Shifu.set_timeout(session, {"main", 1}, 1) == {:rejected, :not_open}

      :ok = push_and_wait(session, {:call, "deploy", %{}}, id: "1")
      send(running({"main", 3}), {:return, :ok})
      await(fn -> length(entries(context)) == 2 end)
      _state = rest(context)
      assert Shifu.set_timeout(session, {"main", 3}, 1) == {:rejected, :not_open}

      # The plugin has said so already, and the line takes it that way.
      :ok = GenServer.cast(plugin(context, Shifu.Toolbox), {:set_timeout, {"main", 3}, 1})
      assert_raise FunctionClauseError, fn -> Shifu.set_timeout(session, {"main", 3}, 0) end
    end

    test "is the one of the fork for the call of a fork", context do
      session =
        start(context, plugins: Shifu.Forked.plugins(), toolbox: Shifu.Forked.toolbox(self()))

      :ok = fork_and_wait(session, "wait a", id: "f1")
      assert_receive {:waiting, "a", tool, held}
      assert Shifu.set_timeout(session, {"main", 3}, 1) == {:rejected, :fork}
      # What the fork calls has limits of its own.
      assert Shifu.set_timeout(session, held.call_id, 1) == :ok
      await(fn -> not Process.alive?(tool) end)
    end
  end

  describe "a call in the background" do
    test "belongs there from the start if the tool says so", context do
      tool = [run: waits(), background: true]
      session = run(context, [{"tests", [wake: false]}], %{"tests" => tool})
      assert %{type: :call_requested} = entry({"main", 4})

      assert %{type: :call_deferred, data: %{call_id: {"main", 4}, meta: %{}}} =
               entry({"main", 5})

      assert %{type: :run_finished} = entry({"main", 6})
      worker = running({"main", 4})
      assert %{run: nil, calls: %{{"main", 4} => call}} = Shifu.status(session)
      assert %{mode: :background, meta: %{wake: false}} = call

      reread(context)
      :ok = Shifu.subscribe(session, %{"main" => 5})
      send(worker, {:return, {:ok, "green"}})
      assert outcome({"main", 7}) == {{"main", 4}, :ok, "green"}
    end

    test "is not started if the request is denied", context do
      deny = fn _session, entry ->
        if entry.type == :call_requested, do: {:deny, :no}, else: :ok
      end

      run(context, [{"tests", []}], %{"tests" => [run: waits(), background: true]},
        plugins: [{Gate, check_entry: deny}]
      )

      assert outcome({"main", 5}) == {{"main", 4}, :denied, :no}
      assert %{type: :run_finished} = entry({"main", 6})
    end

    test "that the application moved keeps running, and outlives a stop", context do
      session =
        run(context, [{"tests", []}, {"lint", []}], %{
          "tests" => [run: waits()],
          "lint" => [run: waits()]
        })

      tests = running({"main", 4})
      running({"main", 5})

      assert Shifu.background(session, {"main", 4}, %{note: "later"}) == :ok
      assert Shifu.background(session, {"main", 4}) == :ok
      assert Shifu.background(session, {"main", 11}) == {:rejected, :not_open}

      assert Shifu.stop(session, "s1", :run) == :ok
      assert outcome({"main", 8}) == {{"main", 5}, :cancelled, nil}
      assert %{type: :run_finished} = entry({"main", 9})

      send(tests, {:return, {:ok, "green"}})
      assert outcome({"main", 10}) == {{"main", 4}, :ok, "green"}
    end

    test "stays in the foreground if a plugin wants it there", context do
      deny = fn _session, entry ->
        if entry.type == :call_deferred, do: {:deny, :needed}, else: :ok
      end

      session =
        run(context, [{"model", []}], %{"model" => [run: waits()]},
          plugins: [{Gate, check_entry: deny}]
        )

      worker = running({"main", 4})
      assert Shifu.background(session, {"main", 4}) == {:rejected, :needed}
      send(worker, {:return, {:ok, "answer"}})
      assert outcome({"main", 5}) == {{"main", 4}, :ok, "answer"}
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
      await(fn -> done?(context, {"main", 5}) end)
      assert length(types(context)) == 4

      Agent.update(broken, &not/1)
      :ok = Shifu.ask_again(session)
      await(fn -> List.last(types(context)) == :run_finished end)
      finished = for %{type: :call_finished, data: data} <- entries(context), do: data
      outcomes = Map.new(finished, &{&1.call_id, {&1.outcome, &1.value}})
      assert outcomes == %{{"main", 4} => {:ok, 1}, {"main", 5} => {:error, :timeout}}
    end

    test "shows in the status as long as it waits, and what is sent waits, too", context do
      broken = start_supervised!({Agent, fn -> true end})

      look = fn _session, entry ->
        if entry.type == :call_finished and Agent.get(broken, & &1), do: raise("oops"), else: :ok
      end

      done = [run: fn _args, _context -> {:ok, 1} end]
      calls = [{"a", []}, {"b", []}]

      session =
        run(context, calls, %{"a" => done, "b" => done}, plugins: [{Gate, check_entry: look}])

      notice(:plugin_crashed)
      note = Task.async(fn -> Shifu.append(session, "a1", Entry.custom_recorded("note", nil)) end)

      for _try <- 1..4 do
        _state = next_try(context)
        assert %{broken: [crash]} = Shifu.status(session)
        assert %{plugin: Gate, callback: :check_entry} = crash
      end

      assert Task.yield(note, 0) == nil
      Agent.update(broken, &not/1)
      :ok = Shifu.ask_again(session)
      assert Task.await(note) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
      assert Shifu.status(session).broken == []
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
          assert notice(:unchecked_result) == {:unchecked_result, {"main", 4}, {:ok, "hunter2"}}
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
      assert outcome({"main", 6}) ==
               {{"main", 4}, :result_denied, %{was: :ok, reason: {:plugin_crashed, Gate}}}

      assert notice(:unchecked_result) == {:unchecked_result, {"main", 4}, {:ok, 1}}
      assert %{type: :run_finished} = entry({"main", 7})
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
      assert outcome({"main", 6}) == {{"main", 4}, :unknown, {:plugin_crashed, Gate}}
      assert %{type: :run_finished} = entry({"main", 7})
    end
  end

  describe "a stop" do
    test "of the Run kills the workers", context do
      session =
        run(context, [{"a", []}, {"b", []}], %{"a" => [run: waits()], "b" => [run: waits()]})

      workers = for number <- 4..5, do: running({"main", number})
      assert Shifu.stop(session, "s1", :run) == :ok
      assert send_and_wait(session, "m2", "and then this") == :ok

      finished = fn -> Enum.filter(entries(context), &(&1.type == :call_finished)) end
      await(fn -> length(finished.()) == 2 end)
      outcomes = Map.new(finished.(), &{&1.data.call_id, {&1.data.outcome, &1.data.value}})
      assert outcomes == %{{"main", 4} => {:cancelled, nil}, {"main", 5} => {:cancelled, nil}}
      refute Enum.any?(workers, &Process.alive?/1)
    end

    test "of a call lets the Run go on", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      running({"main", 4})
      assert Shifu.stop(session, "s1", {"main", 4}) == :ok
      assert Shifu.stop(session, "s1", {"main", 4}) == :ok
      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :cancelled, nil}
      assert %{type: :run_finished, data: %{status: :completed}} = entry({"main", 7})
      assert Shifu.stop(session, "s2", {"main", 4}) == {:rejected, :not_open}
      assert Shifu.background(session, {"main", 4}) == {:rejected, :not_open}
    end

    test "that comes twice counts once", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      running({"main", 4})
      old = suspend(context)
      stops = for id <- 1..2, do: Task.async(fn -> Shifu.stop(session, id, {"main", 4}) end)
      await(fn -> Process.info(old, :message_queue_len) == {:message_queue_len, 2} end)
      :sys.resume(old)
      assert Task.await_many(stops) == [:ok, :ok]
      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :cancelled, nil}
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
      worker = running({"main", 4})
      stop_then_result(context, session, :run, worker, {:return, {:ok, "T-7"}})
      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :ok, "T-7"}
      assert %{type: :run_finished, data: %{status: :cancelled}} = entry({"main", 7})
      await(fn -> not Process.alive?(worker) end)
    end

    test "is written at once, and the outcome once the call has ended", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      worker = running({"main", 4})
      plugin = plugin(context, Shifu.Toolbox)
      :ok = :sys.suspend(plugin)
      assert Shifu.stop(session, "s1", :run) == :ok
      _state = rest(context)
      assert List.last(types(context)) == :stop_requested
      assert Process.alive?(worker)

      :ok = :sys.resume(plugin)
      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :cancelled, nil}
      assert %{type: :run_finished, data: %{status: :cancelled}} = entry({"main", 7})
      refute Process.alive?(worker)
    end

    test "tells how a worker ended that broke before the stop, and ends the Run", context do
      session = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      worker = running({"main", 4})
      old = suspend(context)
      stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
      queued = &(Process.info(old, :message_queue_len) == {:message_queue_len, &1})
      await(fn -> queued.(1) end)
      Process.exit(worker, :kill)
      await(fn -> queued.(2) end)
      :sys.resume(old)
      assert Task.await(stop) == :ok
      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :error, {:exit, "killed"}}
      assert %{type: :run_finished, data: %{status: :cancelled}} = entry({"main", 7})
    end

    test "still has plugins check such a result", context do
      deny = fn _session, entry ->
        if entry.type == :call_finished, do: {:deny, :secret}, else: :ok
      end

      session =
        run(context, [{"ticket", []}], %{"ticket" => [run: waits()]},
          plugins: [{Gate, check_entry: deny}]
        )

      stop_then_result(
        context,
        session,
        {"main", 4},
        running({"main", 4}),
        {:return, {:ok, "T-7"}}
      )

      assert %{type: :stop_requested} = entry({"main", 5})
      assert outcome({"main", 6}) == {{"main", 4}, :result_denied, %{was: :ok, reason: :secret}}
    end

    test "is carried on after the thread broke right after it", context do
      session = run(context, [{"model", []}], %{"model" => [run: waits()]})
      worker = running({"main", 4})
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/5)
      assert {:error, {:no_reply, _reason}} = Shifu.stop(session, "s1", :run)

      await(fn -> List.last(types(context)) == :run_finished end)

      assert outcomes(context) == [{{"main", 4}, :cancelled, nil}]

      await(fn -> not Process.alive?(worker) end)
    end
  end

  describe "a call that runs" do
    test "goes on while the Tape is read again, and only once", context do
      session =
        run(context, [{"tests", []}], %{"tests" => [run: waits()]})

      worker = running({"main", 4})
      reread(context)
      :ok = Shifu.subscribe(session, %{"main" => 3})
      # The tool may receive messages itself, and none of them is from Shifu.
      assert %{calls: %{{"main", 4} => _call}} = Shifu.status(session)
      assert Process.info(worker, :message_queue_len) == {:message_queue_len, 0}

      send(worker, {:return, {:ok, "green"}})
      assert outcome({"main", 5}) == {{"main", 4}, :ok, "green"}
      refute_received {:running, _id, _pid}
    end

    test "a result that only the thread that is gone had heard of is lost", context do
      session = run(context, [{"tests", []}], %{"tests" => [run: waits()]})
      worker = running({"main", 4})
      old = suspend(context)
      send(worker, {:return, {:ok, "green"}})

      await(fn ->
        match?({:message_queue_len, n} when n > 0, Process.info(old, :message_queue_len))
      end)

      crash(context)
      :ok = Shifu.subscribe(session, %{"main" => 3})

      assert restarted({"main", 5}) == {:thread_restarted, []}
      assert %{type: :run_finished} = entry({"main", 6})
      refute Process.alive?(worker)
      refute_received {:running, _id, _pid}
    end

    test "and of the storage alike", context do
      session = run(context, [{"tests", []}], %{"tests" => [run: waits()]})
      worker = running({"main", 4})
      FaultyTape.break(context.faults, :append, :error)
      send(worker, {:return, {:ok, "green"}})

      assert outcome({"main", 5}) == {{"main", 4}, :ok, "green"}
      assert %{type: :run_finished} = entry({"main", 6})
      assert %{calls: calls} = Shifu.status(session)
      assert calls == %{}
    end

    test "a result that is written isn't written again", context do
      run(context, [{"a", []}], %{"a" => [run: waits()]})
      worker = running({"main", 4})

      # Written, but the thread doesn't hear so.
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/5)
      send(worker, {:return, {:ok, "a"}})
      await(fn -> List.last(types(context)) == :run_finished end)
      await(fn -> not Process.alive?(worker) end)
      assert [_run, _input, _a, %{data: %{outcome: :ok}}, _again, _end] = entries(context)
    end

    test "a call that is written but didn't start is lost", context do
      tool = [run: waits()]

      session =
        start(context, plugins: [{Caller, calls: [{"a", %{}, []}]}], toolbox: %{"a" => tool})

      FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
        :ok
      end)

      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/5)
      :ok = send_and_wait(session, "m1", "go")
      await(fn -> List.last(types(context)) == :run_finished end)
      # Nobody can tell this from one that ran and was killed.
      assert outcomes(context) == [{{"main", 4}, :unknown, :lost}]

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

      :ok = Shifu.subscribe(session, %{"main" => opts[:seen] || 3})
      session
    end

    test "nobody knows what became of a call, and it doesn't run again", context do
      run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      running({"main", 4})
      session = restart(context, %{"tool" => [run: waits()]})
      assert outcome({"main", 5}) == {{"main", 4}, :unknown, :lost}
      assert %{type: :session_closed} = entry({"main", 6})
      assert restarted({"main", 7}) == {:session_closed, []}
      assert %{type: :run_finished, data: %{status: :completed}} = entry({"main", 8})
      refute_received {:running, _id, _pid}
      assert %{calls: calls, run: nil} = Shifu.status(session)
      assert calls == %{}
    end

    test "that goes for the background too, and for a tool that is gone", context do
      tools = [{"tool", []}, {"other", []}]
      waits = [run: waits(), background: true]
      run(context, tools, %{"tool" => waits, "other" => waits})
      for number <- [4, 6], do: running({"main", number})
      await(fn -> List.last(types(context)) == :run_finished end)
      restart(context, %{}, seen: 8)
      assert outcome({"main", 9}) == {{"main", 4}, :unknown, :restarted}
      assert outcome({"main", 10}) == {{"main", 6}, :unknown, :restarted}
      assert %{type: :session_closed} = entry({"main", 11})
    end

    test "a stop is carried on", context do
      session = run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      running({"main", 4})

      FaultyTape.break(context.faults, :append, fn id, line, expected, entries, opts ->
        :ok = FaultyTape.append(id, line, expected, entries, opts)
        die(:session)
      end)

      assert {:error, _reason} = Shifu.stop(session, "s1", :run)
      await(fn -> Names.whereis({:session, context.id}) == nil end)
      start_again(context, plugins: [{Caller, calls: []}], toolbox: %{"tool" => [run: waits()]})
      await(fn -> List.last(types(context)) == :run_finished end)
      assert outcomes(context) == [{{"main", 4}, :cancelled, nil}]
      assert %{reason: :stopped} = List.last(entries(context)).data
    end
  end

  describe "a call that is to be sent again if it is cut off" do
    # Counts the entries, which the calls see.
    defp counts(opts \\ []) do
      count = fn session, _entry ->
        if opts[:break], do: opts[:break].()
        Shifu.Plugin.assign(session, :count, (session.assigns[:count] || 0) + 1)
      end

      {Gate, apply_entry: count}
    end

    # It tells what it is given, too.
    defp sees(test) do
      waits = waits(test)

      fn args, context ->
        send(test, {:sees, args, context})
        waits.(args, context)
      end
    end

    defp seen do
      assert_receive {:sees, args, context}
      {args, Map.drop(context, [:emit])}
    end

    defp again(context, opts \\ []) do
      tools = %{"ask" => [run: sees(self()), resend: true]}
      calls = [{"ask", %{a: 1}, []}]
      # A snapshot after the request would have nothing of what the call is to see.
      options = [plugins: [counts(opts), {Caller, calls: calls}], toolbox: tools]
      session = start(context, [snapshot_every: 1] ++ options)
      :ok = Shifu.subscribe(session, %{"main" => opts[:seen] || 0})
      session
    end

    for {what, break} <- [
          {"the line", :crash_thread},
          {"the thread", :crash},
          {"the Session", :close}
        ] do
      test "runs again after a restart of #{what}, as the same one", context do
        session = again(context)
        :ok = send_and_wait(session, "m1", "go")
        running({"main", 4})
        seen = seen()
        assert {%{a: 1}, %{call_id: {"main", 4}, session: %{assigns: %{count: 4}}}} = seen
        # What comes after the request is none of its business.
        :ok = Shifu.append(session, "a1", Entry.custom_recorded("note", nil))
        _state = rest(context)

        worker =
          case unquote(break) do
            :crash ->
              crash(context)
              assert seen() == seen
              running({"main", 4})

            :crash_thread ->
              crash(context)
              assert seen() == seen
              running({"main", 4})

            :close ->
              :ok = Shifu.close_session(context.id)
              again(context, seen: 5)
              assert seen() == seen
              running({"main", 4})
          end

        send(worker, {:return, {:ok, 1}})
        await(fn -> List.last(types(context)) == :run_finished end)

        assert %{type: :call_finished, data: data} =
                 Enum.find(entries(context), &(&1.type == :call_finished))

        assert %{call_id: {"main", 4}, outcome: :ok, value: 1} = data
        refute_received {:running, _id, _pid}

        await(fn ->
          match?({:ok, %{number: n}} when n >= 7, Tape.load_snapshot(context.tape, "main"))
        end)
      end
    end

    test "shows its output again from the first try on", context do
      test = self()

      run = fn _args, context ->
        send(test, {:emit, self(), context.emit})
        receive(do: ({:return, result} -> result))
      end

      # The result of the second try breaks a plugin, which hangs with it.
      check = fn _session, entry ->
        if entry.type == :call_finished and entry.data.value == "held" do
          send(test, :held)
          Process.sleep(:infinity)
        end

        :ok
      end

      tool = [run: run, resend: true, max_retries: 1, retry_delay: 1]
      run(context, [{"ask", []}], %{"ask" => tool}, plugins: [{Gate, check_entry: check}])

      second = fn ->
        assert_receive {:emit, first, _emit}
        send(first, {:return, {:error, :down}})
        notice(:retrying)
        assert_receive {:emit, second, emit}
        :ok = emit.("two")
        assert notice(:output) == {:output, {"main", 4}, "two"}
        second
      end

      # Whoever follows hears nothing of the next thread until it does so again.
      crash = fn ->
        crash(context)
        :ok = Shifu.subscribe(context.id, %{"main" => 3})
      end

      second.()
      crash.()

      # That one is known to be over when the line breaks.
      send(second.(), {:return, {:ok, "held"}})
      assert_receive :held
      crash.()

      assert_receive {:emit, first, emit}
      :ok = emit.("one")
      assert notice(:output) == {:output, {"main", 4}, "one"}
      send(first, {:return, {:ok, 1}})
      for number <- [5, 6], do: restarted({"main", number})
      assert outcome({"main", 7}) == {{"main", 4}, :ok, 1}
    end

    test "waits for a plugin that breaks as it catches up", context do
      session = again(context)
      :ok = send_and_wait(session, "m1", "go")
      running({"main", 4})
      seen = seen()
      :ok = Shifu.close_session(context.id)

      broken = start_supervised!({Agent, fn -> true end})
      session = again(context, break: fn -> if Agent.get(broken, & &1), do: raise("oops") end)
      notice(:plugin_crashed)
      _state = rest(context)
      refute_received {:running, _id, _pid}
      assert Shifu.set_timeout(session, {"main", 4}, 1) == {:error, :not_running}
      Agent.update(broken, &not/1)
      :ok = Shifu.ask_again(session)
      assert seen() == seen
      send(running({"main", 4}), {:return, :ok})
      await(fn -> List.last(types(context)) == :run_finished end)
    end

    test "is only cancelled if a stop has come before", context do
      session = again(context)
      :ok = send_and_wait(session, "m1", "go")
      running({"main", 4})

      FaultyTape.break(context.faults, :append, fn id, line, expected, entries, opts ->
        :ok = FaultyTape.append(id, line, expected, entries, opts)
        die(:session)
      end)

      assert {:error, _reason} = Shifu.stop(session, "s1", :run)
      await(fn -> Names.whereis({:session, context.id}) == nil end)
      tools = %{"ask" => [run: waits(), resend: true]}
      start_again(context, plugins: [counts(), {Caller, calls: []}], toolbox: tools)
      await(fn -> List.last(types(context)) == :run_finished end)

      assert outcomes(context) == [{{"main", 4}, :cancelled, nil}]

      refute_received {:running, _id, _pid}
    end

    test "is lost if what it is to see can't be found any more", context do
      test = self()
      sent_again = start_supervised!({Agent, fn -> false end})

      brings = fn _thread ->
        resend = Agent.get(sent_again, & &1)
        run = waits(test)
        %{tools: [%Shifu.Tool{name: "ask", input_schema: %{}, run: run, resend: resend}]}
      end

      # The options are the same, so the snapshot counts, and that is from after the request.
      plugins = Shifu.Held.name([{Gate, init: brings}, {Caller, calls: [{"ask", %{}, []}]}])
      session = start(context, plugins: plugins, snapshot_every: 1)
      :ok = send_and_wait(session, "m1", "go")
      running({"main", 4})
      await(fn -> match?({:ok, %{number: 4}}, Tape.load_snapshot(context.tape, "main")) end)
      :ok = Shifu.close_session(context.id)

      Agent.update(sent_again, &not/1)
      start(context, plugins: plugins, snapshot_every: 1)
      await(fn -> List.last(types(context)) == :run_finished end)
      assert outcomes(context) == [{{"main", 4}, :unknown, :lost}]
      refute_received {:running, _id, _pid}
    end
  end

  # Runs one Run and has something happen around each group that is written.
  describe "whatever breaks, and whenever" do
    @breaks [
      agent_before: &__MODULE__.kill/5,
      agent_after: &__MODULE__.write_and_kill/5,
      storage: :error,
      storage_answer: :lost_answer
    ]

    def kill(_id, _line, _expected, _entries, _opts) do
      die(:thread)
      exit(:gone)
    end

    def write_and_kill(id, line, expected, entries, opts) do
      :ok = FaultyTape.append(id, line, expected, entries, opts)
      die(:thread)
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
              FaultyTape.break(context.faults, :append, fn _id,
                                                           _line,
                                                           _expected,
                                                           _entries,
                                                           _opts ->
                :ok
              end)

        FaultyTape.break(context.faults, :append, @breaks[unquote(name)])
        session = start(context, plugins: [{Caller, calls: calls}], toolbox: toolbox)

        await(fn -> send_and_wait(session, "m1", "go") == :ok end)

        await(fn -> List.last(types(context)) == :run_finished end)

        written = Enum.uniq(types(context)) -- [:run_restarted]

        assert Enum.sort(written -- [:call_finished]) ==
                 [:call_requested, :input_received, :run_finished, :run_started]

        # One that runs while its line breaks may have done something, so nobody starts it
        # again.
        called =
          for %{type: :call_requested} = entry <- entries(context), do: Entry.position(entry)

        assert [_a, _b] = called
        assert called == for({id, _outcome, _value} <- Enum.sort(outcomes(context)), do: id)
        lost = for {id, :unknown, :lost} <- outcomes(context), do: id
        ran = runs |> Agent.get(& &1) |> Enum.sort()
        assert ran == Enum.uniq(ran)
        assert (called -- lost) -- ran == []
        assert lost == [] or unquote(group) in 3..6
      end
    end
  end

  test "a result that can't be written holds up no other one", context do
    test = self()

    session =
      run(context, [{"a", []}, {"b", []}], %{"a" => [run: waits()], "b" => [run: waits()]})

    workers = for number <- 4..5, do: running({"main", number})

    FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
      send(test, {:held, self()})
      receive(do: (:go_on -> :ok))
    end)

    # Both are there once the note is written, and the first one fails.
    FaultyTape.break(context.faults, :append, :error)
    note = Task.async(fn -> Shifu.append(session, "a1", Entry.custom_recorded("note", nil)) end)
    assert_receive {:held, writer}
    for {worker, number} <- Enum.with_index(workers), do: send(worker, {:return, {:ok, number}})
    await_mail(writer, 2)
    send(writer, :go_on)

    assert Task.await(note) == :ok
    assert outcome({"main", 7}) == {{"main", 4}, :ok, 0}
    assert outcome({"main", 8}) == {{"main", 5}, :ok, 1}
    assert %{type: :run_finished} = entry({"main", 9})
  end

  test "a call that a stop covers doesn't start", context do
    session =
      start(context,
        run: :stays_open,
        toolbox: %{"a" => [run: waits()], "b" => [run: waits()]}
      )

    _state = rest(context)
    :ok = push_and_wait(session, {:call, "a", %{}}, id: "1")
    assert_receive {:running, first, a}

    # Nothing is on its way to the thread any more that would end the holding set up here.
    _state = rest(context)

    # As while processes change: the next call is on the Tape and has yet to start.
    :sys.replace_state(thread(context), &put_in(&1.runtime.holding?, true))
    :ok = push_and_wait(session, {:call, "b", %{}}, id: "2")
    refute_received {:running, _id, _pid}

    second =
      session
      |> Shifu.status()
      |> Map.fetch!(:calls)
      |> Map.keys()
      |> Enum.find(&(&1 != first))

    # The first call is told to stop, and stays running until its plugin hears that.
    plugin = plugin(context, Shifu.Toolbox)
    :ok = :sys.suspend(plugin)
    assert Shifu.stop(session, "s1", :run) == :ok
    assert %{calls: %{^second => %{stopping: true}}} = Shifu.status(session)
    assert Process.alive?(a)

    try do
      :sys.replace_state(thread(context), &put_in(&1.runtime.holding?, false))
      :ok = Shifu.append(session, "n1", Entry.custom_recorded("note", nil))
      await(fn -> :custom_recorded in types(context) end)
      # It has had its turn, and the stop kept it from starting.
      assert %{^second => %{status: :requested}} =
               :sys.get_state(thread(context)).runtime.calls.open
    after
      :ok = :sys.resume(plugin)
    end

    await(fn -> match?(%{calls: calls} when calls == %{}, Shifu.status(session)) end)
    refute_received {:running, ^second, _pid}
    assert {^second, :cancelled, nil} = List.keyfind(outcomes(context), second, 0)
  end
end
