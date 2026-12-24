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
  alias Shifu.Tool.Context

  defmodule Gate do
    use Shifu.Scripted
  end

  # Starts a Session, sends it an input, and has it make the calls.
  defp run(context, calls, toolbox, opts \\ []) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    calls = Enum.map(calls, fn {name, opts} -> {name, %{}, opts} end)

    plugins = Enum.concat(plugins, [{Caller, calls: calls}])
    agent = start(context, [plugins: plugins, toolbox: toolbox] ++ opts)

    :ok = Shifu.subscribe(agent)
    :ok = Shifu.send_input(agent, "m1", "go")
    agent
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

      worker = running(2)
      assert worker != pid(context)
      send(worker, {:return, {:ok, ["unused variable"]}})

      assert outcome(3) == {2, :ok, ["unused variable"]}
      assert %{type: :run_finished} = entry(4)
      await(fn -> not Process.alive?(worker) end)
    end

    test "gets the arguments, and the Session as of the request", context do
      test = self()

      run = fn args, context ->
        send(test, {:context, args, context})
        :ok = context.emit.("half")
        {:error, :no_disk}
      end

      agent =
        run(context, [{"a", []}, {"b", []}], %{
          "a" => [run: run],
          "b" => [run: waits()]
        })

      assert_receive {:context, %{}, %Context{} = seen}
      assert %Context{session_id: id, call_id: 2, agent: ^agent} = seen
      assert id == context.id
      assert %{position: 2, private: private} = seen.session
      assert private == %{}
      assert notice(:output) == {:output, 2, "half"}
      assert outcome(4) == {2, :error, :no_disk}
    end

    test "is known to the agent as long as it has no outcome", context do
      agent = run(context, [{"lint", []}, {"none", []}], %{"lint" => [run: waits()]})
      worker = running(2)
      assert outcome(4) == {3, :denied, :not_registered}

      assert %Shifu.Kernel.Agent{
               runtime: %Runtime{calls: %Calls{open: open}, subscribers: followers}
             } = :sys.get_state(agent)

      assert %{2 => %OpenCall{status: :running, worker: {^worker, _monitor}}} = open
      assert map_size(open) == 1
      assert %Subscribers{next: next} = followers
      assert next == %{self() => 5}
    end

    test "that returns something else is unknown, it may have done anything", context do
      run(context, [{"lint", []}], %{"lint" => [run: fn _args, _context -> :oops end]})
      assert notice(:invalid_result) == {:invalid_result, 2, :oops}
      assert notice(:unknown_outcome) == {:unknown_outcome, 2, {:invalid_result, :oops}}
    end

    test "waits for a stop that has already arrived", context do
      agent =
        start(context,
          plugins: [{Caller, calls: [{"lint", %{}, []}]}],
          toolbox: %{"lint" => [run: waits()]}
        )

      :ok = Shifu.subscribe(agent)

      # The stop arrives while the request is being written.
      stop = fn _id, _expected, _entries, _opts ->
        Task.start(fn -> Shifu.stop(agent, "s1", :run) end)
        await(fn -> match?({:messages, [_first | _rest]}, Process.info(self(), :messages)) end)
      end

      FaultyTape.break(context.faults, :append, fn _id, _position, _entries, _opts -> :ok end)
      FaultyTape.break(context.faults, :append, stop)
      :ok = Shifu.send_input(agent, "m1", "go")

      assert %{type: :stop_requested} = entry(3)
      assert outcome(4) == {2, :cancelled, nil}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(5)
      refute_received {:running, _id, _pid}
    end
  end

  describe "a worker that dies" do
    test "is replaced once if the tool says so", context do
      run(context, [{"lint", []}], %{
        "lint" => [run: waits(), recover: fn %{}, nil, %Context{session: nil} -> :retry end]
      })

      first = running(2)
      send(first, {:raise, "oops"})
      second = running(2)
      assert second != first
      send(second, {:raise, "oops again"})

      assert {2, :error, {:crashed, message}} = outcome(3)
      assert message =~ "oops again"
    end

    test "leaves the outcome to the application if nobody can tell", context do
      agent = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
      send(running(2), {:raise, "oops"})

      assert {:unknown_outcome, 2, _reason} = notice(:unknown_outcome)
      assert %{unknown: %{2 => _reason}, calls: %{2 => _call}} = Shifu.status(agent)
      assert Shifu.send_input(agent, "m2", "still there?") == :ok
      assert types(context) == [:input_received, :call_requested, :input_received]

      assert Shifu.finish(agent, 2, {:ok, "T-7"}) == :ok
      assert outcome(4) == {2, :ok, "T-7"}
      assert %{type: :run_finished} = entry(5)
    end

    test "can be recovered in other ways", context do
      for {answer, index, result} <- [
            {{:ok, "found"}, 1, {:ok, "found"}},
            {{:error, "refused"}, 2, {:error, "refused"}}
          ] do
        context = %{context | id: "#{context.id} #{index}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        recover = fn _args, _ref, _context -> answer end
        run(context, [{"ticket", []}], %{"ticket" => [run: waits(), recover: recover]})
        send(running(2), {:raise, "oops"})

        assert {2, outcome, value} = outcome(3)
        assert {outcome, value} == result
        entry(4)
      end
    end

    test "is unknown if the tool breaks or takes too long to answer", context do
      for {recover, index} <- [
            {fn _args, _ref, _context -> raise "oops" end, 1},
            {fn _args, _ref, _context -> Process.sleep(:infinity) end, 2}
          ] do
        context = %{context | id: "#{context.id} #{index}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        toolbox = %{"ticket" => [run: waits(), recover: recover]}
        run(context, [{"ticket", []}], toolbox, recover_timeout: 30)
        send(running(2), {:raise, "oops"})
        assert {:unknown_outcome, 2, _reason} = notice(:unknown_outcome)
      end
    end
  end

  describe "an unknown outcome" do
    setup context do
      recover = fn _args, _ref, _context -> :unknown end
      toolbox = %{"ticket" => [run: waits(), recover: recover]}
      opts = [plugins: [{Gate, check_entry: &__MODULE__.ask/2}]]
      agent = run(context, [{"ticket", []}], toolbox, opts)
      send(running(2), {:raise, "oops"})
      notice(:unknown_outcome)
      %{agent: agent}
    end

    # Retries are answered with what the application noted last.
    def ask(session, %{type: :call_requested, position: 2}) do
      case session.assigns[:retry] do
        nil -> :ok
        answer -> answer
      end
    end

    def ask(_session, _entry), do: :ok

    test "can be tried again", %{agent: agent} do
      assert Shifu.retry(agent, 2) == :ok
      worker = running(2)
      assert Shifu.retry(agent, 2) == {:rejected, :not_unknown}
      send(worker, {:return, {:ok, "T-7"}})
      assert outcome(3) == {2, :ok, "T-7"}
      assert Shifu.retry(agent, 2) == {:rejected, :not_open}
    end

    test "can be stopped, and the Run goes on", %{agent: agent} do
      assert Shifu.stop(agent, "s1", 2) == :ok
      assert Shifu.stop(agent, "s1", 2) == :ok
      assert %{type: :stop_requested} = entry(3)
      assert outcome(4) == {2, :unknown, nil}
      assert %{type: :run_finished, data: %{reason: :done}} = entry(5)
      assert Shifu.stop(agent, "s2", 2) == {:rejected, :not_open}
    end
  end

  describe "a retry" do
    defmodule Pause do
      use Shifu.Plugin

      def init(_agent, _opts), do: %{private: %{answer: nil}}

      def apply_entry(session, %{type: :custom, data: %{name: "answer", data: answer}}),
        do: put_private(session, :answer, answer)

      def apply_entry(session, _entry), do: session

      def check_entry(session, %{type: :call_requested, position: position})
          when position != nil do
        case session.private.answer do
          nil -> :ok
          :break -> raise "oops"
          answer -> answer
        end
      end

      def check_entry(_session, _entry), do: :ok
    end

    setup context do
      recover = fn _args, _ref, _context -> :retry end
      toolbox = %{"lint" => [run: waits(), recover: recover]}
      agent = run(context, [{"lint", []}], toolbox, plugins: [Pause])
      %{agent: agent}
    end

    defp answer(agent, id, answer),
      do: :ok = Shifu.append(agent, id, Entry.custom("answer", answer))

    test "waits as long as a plugin holds it", %{agent: agent} do
      worker = running(2)
      answer(agent, 1, {:hold, :paused})
      send(worker, {:raise, "oops"})

      await(fn -> Shifu.status(agent).retrying == %{2 => :paused} end)
      answer(agent, 2, :break)
      await(fn -> match?(%{2 => {:plugin_crashed, _crash}}, Shifu.status(agent).retrying) end)
      refute_received {:running, _id, _pid}

      answer(agent, 3, nil)
      send(running(2), {:return, {:ok, 1}})
      assert outcome(6) == {2, :ok, 1}
    end

    test "that is denied leaves the outcome unknown", %{agent: agent} do
      worker = running(2)
      answer(agent, 1, {:deny, :no})
      send(worker, {:raise, "oops"})
      assert notice(:unknown_outcome) == {:unknown_outcome, 2, {:retry_denied, :no}}
      assert Shifu.retry(agent, 2) == {:rejected, :no}

      answer(agent, 2, {:hold, :paused})
      assert Shifu.retry(agent, 2) == :ok
      assert %{retrying: %{2 => :paused}} = Shifu.status(agent)
    end
  end

  describe "a call that can't tell what it did" do
    test "waits for the application", context do
      agent = run(context, [{"post", []}], %{"post" => [run: waits()]})
      send(running(2), {:return, :unknown})
      notice(:unknown_outcome)
      assert %{unknown: %{2 => :unknown}, position: 2} = Shifu.status(agent)

      assert Shifu.retry(agent, 2) == :ok
      send(running(2), {:return, :unknown})
      notice(:unknown_outcome)
      assert Shifu.finish(agent, 2, {:ok, "posted"}) == :ok
      assert outcome(3) == {2, :ok, "posted"}
    end

    test "leaves a stop to the tool", context do
      test = self()

      cancel = fn _ref, _context ->
        send(test, {:cancel, self()})
        receive(do: (answer -> answer))
      end

      agent = run(context, [{"post", []}], %{"post" => [run: waits(), cancel: cancel]})
      worker = running(2)
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert_receive {:cancel, helper}
      send(worker, {:return, :unknown})
      await(fn -> not Process.alive?(worker) end)
      send(helper, :cancelled)
      assert outcome(4) == {2, :unknown, nil}
    end

    test "is looked up by its tool first, and only once", context do
      test = self()

      recover = fn _args, _ref, _context ->
        send(test, :recover)
        :retry
      end

      agent = run(context, [{"post", []}], %{"post" => [run: waits(), recover: recover]})
      send(running(2), {:return, :unknown})
      assert_receive :recover
      send(running(2), {:return, :unknown})
      notice(:unknown_outcome)
      refute_received :recover
      assert Shifu.stop(agent, "s1", 2) == :ok
      assert outcome(4) == {2, :unknown, nil}
    end

    test "may turn out to go on in the background", context do
      recover = fn _args, _ref, _context -> {:background, "job-7", %{note: "building"}} end
      agent = run(context, [{"build", []}], %{"build" => [run: waits(), recover: recover]})
      send(running(2), {:raise, "oops"})
      assert %{type: :call_deferred, data: %{ref: "job-7"}} = entry(3)
      assert %{type: :run_finished} = entry(4)
      assert Shifu.finish(agent, 2, {:ok, "built"}) == :ok
      assert outcome(5) == {2, :ok, "built"}
    end

    test "is not settled by an outcome only the kernel may write", context do
      agent = run(context, [{"post", []}], %{"post" => [run: waits()]})

      for outcome <- [:denied, {:denied, :no}, {:result_denied, %{was: :ok, reason: :no}}],
          do: assert(Shifu.finish(agent, 2, outcome) == {:rejected, :invalid_outcome})

      assert Shifu.finish(agent, 2, :cancelled) == :ok
      assert outcome(3) == {2, :cancelled, nil}
    end
  end

  describe "a tool with a time limit" do
    test "is killed when it is over, and then asked", context do
      test = self()

      recover = fn _args, _ref, _context ->
        send(test, :recover)
        :unknown
      end

      tool = [run: waits(), timeout: 30, recover: recover]
      agent = run(context, [{"deploy", []}], %{"deploy" => tool})
      worker = running(2)
      assert_receive :recover
      assert notice(:unknown_outcome) == {:unknown_outcome, 2, :timeout}
      refute Process.alive?(worker)
      # As if it had been on its way.
      send(pid(context), {:run_timeout, worker})
      assert Shifu.finish(agent, 2, {:ok, "it is up"}) == :ok
      assert outcome(3) == {2, :ok, "it is up"}
    end

    test "gets one more try if that is safe, and the time starts again", context do
      run(context, [{"lint", []}], %{"lint" => [run: waits(), timeout: 60, recover: :retry]})
      first = running(2)
      assert running(2) != first
      assert outcome(3) == {2, :error, :timeout}
    end

    test "gets the time again after a restart of the agent", context do
      agent = run(context, [{"lint", []}], %{"lint" => [run: waits(), timeout: 200]})
      worker = running(2)
      crash(context)
      :ok = Shifu.subscribe(agent, 3)
      notice(:unknown_outcome)
      refute Process.alive?(worker)
    end

    test "is stopped before that", context do
      cancel = fn _ref, _context -> Process.sleep(:infinity) end
      tool = [run: waits(), timeout: 60, cancel: cancel]
      agent = run(context, [{"lint", []}], %{"lint" => tool}, cancel_timeout: 120)
      running(2)
      assert Shifu.stop(agent, "s1", 2) == :ok
      assert outcome(4) == {2, :unknown, nil}
    end
  end

  describe "a tool that goes to the background by itself" do
    defp in_background(work) do
      fn _args, context -> Shifu.background(context, %{note: "running"}, work) end
    end

    test "lets the Run go on, and its result counts later", context do
      test = self()

      work = fn ->
        send(test, {:working, self()})
        receive(do: ({:result, result} -> result))
      end

      agent = run(context, [{"tests", []}], %{"tests" => [run: in_background(work)]})
      assert %{type: :call_deferred, data: %{ref: nil, meta: %{note: "running"}}} = entry(3)
      assert %{type: :run_finished} = entry(4)
      assert_receive {:working, worker}

      crash(context)
      :ok = Shifu.subscribe(agent, 5)
      send(worker, {:result, {:ok, "green"}})
      assert outcome(5) == {2, :ok, "green"}
      refute_received {:working, _pid}
    end

    test "is recovered like any other if it crashes", context do
      tool = [run: in_background(fn -> exit(:oops) end)]
      agent = run(context, [{"tests", []}], %{"tests" => tool})
      notice(:unknown_outcome)
      assert %{run: nil, unknown: %{2 => _reason}} = Shifu.status(agent)
      assert Shifu.stop(agent, "s1", 2) == :ok
      await(fn -> List.last(types(context)) == :call_finished end)

      other = %{context | id: context.id <> " again"}
      on_exit(fn -> Shifu.close_session(other.id) end)
      run(other, [{"tests", []}], %{"tests" => [recover: :retry] ++ tool})
      await(fn -> List.last(types(other)) == :call_finished end)
      assert %{outcome: :error, value: {:crashed, _reason}} = List.last(entries(other)).data
    end

    test "doesn't start after a stop", context do
      test = self()

      run = fn _args, context ->
        send(test, {:here, self()})
        receive(do: (:go_on -> :ok))
        Shifu.background(context, %{}, fn -> send(test, :worked) end)
      end

      cancel = fn _ref, _context -> Process.sleep(:infinity) end
      agent = run(context, [{"tests", []}], %{"tests" => [run: run, cancel: cancel]})
      assert_receive {:here, worker}
      assert Shifu.stop(agent, "s1", :run) == :ok
      send(worker, :go_on)
      assert outcome(4) == {2, :error, :stopped}
      refute_received :worked
    end

    test "tries again until the agent is there", context do
      test = self()

      run = fn _args, context ->
        send(test, {:here, self()})
        receive(do: (:go_on -> :ok))
        Shifu.background(context, %{}, fn -> {:ok, 1} end)
      end

      agent = run(context, [{"tests", []}], %{"tests" => [run: run]})
      assert_receive {:here, worker}
      FaultyTape.break(context.faults, :append, :error)
      send(worker, :go_on)
      assert %{type: :call_deferred} = entry(3)
      await(fn -> Shifu.status(agent).calls == %{} end)
    end
  end

  describe "a call in the background" do
    test "goes on elsewhere until somebody reports", context do
      run = fn _args, _context -> {:background, "job-7", %{note: "building"}} end
      agent = run(context, [{"build", [wake: false]}], %{"build" => [run: run]})

      assert %{type: :call_deferred, data: %{ref: "job-7", meta: %{note: "building"}}} = entry(3)
      assert %{type: :run_finished} = entry(4)
      assert %{run: nil, calls: %{2 => call}} = Shifu.status(agent)
      assert %{mode: :background, ref: "job-7", meta: %{wake: false, note: "building"}} = call

      assert Shifu.finish(agent, 2, {:error, "no space"}) == :ok
      assert outcome(5) == {2, :error, "no space"}

      assert Shifu.finish(agent, 2, {:ok, "late"}) == {:rejected, :not_open}
      assert notice(:late_result) == {:late_result, 2, {:ok, "late"}}
      assert length(types(context)) == 5
    end

    test "that the application moved keeps running, and outlives a stop", context do
      agent =
        run(context, [{"tests", []}, {"lint", []}], %{
          "tests" => [run: waits()],
          "lint" => [run: waits()]
        })

      tests = running(2)
      running(3)

      assert Shifu.background(agent, 2, %{note: "later"}) == :ok
      assert Shifu.background(agent, 2) == :ok
      assert Shifu.background(agent, 9) == {:rejected, :not_open}

      assert Shifu.stop(agent, "s1", :run) == :ok
      assert outcome(6) == {3, :unknown, nil}
      assert %{type: :run_finished} = entry(7)

      send(tests, {:return, {:ok, "green"}})
      assert outcome(8) == {2, :ok, "green"}
    end

    test "keeps to one entry about the move, and hands on the reference", context do
      recover = fn _args, _ref, _context -> :unknown end
      cancel = fn ref, _context -> if ref == "job-7", do: :cancelled, else: :unknown end
      tool = [run: waits(), recover: recover, cancel: cancel]
      agent = run(context, [{"build", []}], %{"build" => tool})
      worker = running(2)

      assert Shifu.background(agent, 2) == :ok
      send(worker, {:return, {:background, "job-7", %{}}})
      await(fn -> not Process.alive?(worker) end)

      assert Shifu.stop(agent, "s1", 2) == :ok
      assert Enum.count(types(context), &(&1 == :call_deferred)) == 1
      await(fn -> List.last(types(context)) == :call_finished end)
      assert %{outcome: :cancelled} = List.last(entries(context)).data
    end

    test "stays in the foreground if a plugin wants it there", context do
      deny = fn _session, entry ->
        if entry.type == :call_deferred, do: {:deny, :needed}, else: :ok
      end

      run = fn _args, _context -> {:background, "job-7", %{}} end

      agent =
        run(context, [{"model", []}], %{"model" => [run: run]},
          plugins: [{Gate, check_entry: deny}]
        )

      await(fn ->
        Names.whereis({:call, context.id, 2}) == nil and Shifu.status(agent).position == 2
      end)

      assert Shifu.background(agent, 2) == {:rejected, :needed}
      assert Shifu.finish(agent, 2, {:ok, "answer"}) == :ok
      assert outcome(3) == {2, :ok, "answer"}
    end
  end

  describe "a result that breaks a plugin" do
    test "is kept until the plugin works again", context do
      broken = start_supervised!({Agent, fn -> true end})

      look = fn _session, entry ->
        if entry.type in [:call_finished, :call_deferred] and Agent.get(broken, & &1),
          do: raise("oops"),
          else: :ok
      end

      agent =
        run(
          context,
          [{"lint", []}, {"build", []}],
          %{
            "lint" => [run: fn _args, _context -> {:ok, 1} end],
            "build" => [run: fn _args, _context -> {:background, 7, %{}} end]
          },
          plugins: [{Gate, check_entry: look}]
        )

      notice(:plugin_crashed)
      notice(:plugin_crashed)
      assert length(types(context)) == 3

      # The worker is not needed any more, the result is here.
      worker = await(fn -> Names.whereis({:call, context.id, 2}) end)
      Process.exit(worker, :kill)
      await(fn -> Names.whereis({:call, context.id, 2}) == nil end)

      Agent.update(broken, &not/1)
      assert Shifu.ask_again(agent) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)

      assert Enum.sort(types(context) -- [:input_received, :run_finished]) ==
               [:call_deferred, :call_finished, :call_requested, :call_requested]
    end

    test "doesn't keep a stop from ending the call", context do
      break = fn _session, entry ->
        if entry.type == :call_finished, do: raise("oops"), else: :ok
      end

      agent =
        run(context, [{"lint", []}], %{"lint" => [run: fn _args, _context -> {:ok, 1} end]},
          plugins: [{Gate, check_entry: break}]
        )

      notice(:plugin_crashed)
      assert Shifu.stop(agent, "s1", :run) == :ok

      # What it was is known, but nobody could check it.
      assert outcome(4) == {2, :result_denied, %{was: :ok, reason: {:plugin_crashed, Gate}}}
      assert notice(:unchecked_result) == {:unchecked_result, 2, {:ok, 1}}
      assert %{type: :run_finished} = entry(5)
    end
  end

  describe "a stop" do
    test "of the Run asks each tool, and ends the workers", context do
      agent =
        run(context, [{"a", []}, {"b", []}, {"c", []}], %{
          "a" => [run: waits(), cancel: fn nil, %Context{call_id: 2} -> :cancelled end],
          "b" => [run: waits(), cancel: fn _ref, _context -> raise "oops" end],
          "c" => [run: waits()]
        })

      workers = for id <- 2..4, do: running(id)
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert Shifu.send_input(agent, "m2", "and then this") == :ok

      finished = fn -> Enum.filter(entries(context), &(&1.type == :call_finished)) end
      await(fn -> length(finished.()) == 3 end)
      outcomes = Map.new(finished.(), &{&1.data.call_id, &1.data.outcome})
      assert outcomes == %{2 => :cancelled, 3 => :unknown, 4 => :unknown}
      refute Enum.any?(workers, &Process.alive?/1)
    end

    test "takes the result if it arrives before the call is cancelled", context do
      test = self()

      cancel = fn _ref, _context ->
        send(test, {:cancelling, self()})
        Process.sleep(:infinity)
      end

      agent = run(context, [{"ticket", []}], %{"ticket" => [run: waits(), cancel: cancel]})
      worker = running(2)
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert_receive {:cancelling, helper}
      assert Shifu.stop(agent, "s2", 2) == :ok
      assert Shifu.append(agent, "a1", Entry.custom("note", nil)) == :ok
      send(worker, {:return, {:ok, "T-7"}})

      assert outcome(5) == {2, :ok, "T-7"}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(6)
      await(fn -> not Process.alive?(helper) end)
    end

    test "ends a call at once if nobody misses its result", context do
      agent = run(context, [{"model", []}], %{"model" => [drop_on_stop: true, run: waits()]})
      worker = running(2)
      old = pid(context)

      # The answer is there first, but its turn comes after the stop.
      :sys.suspend(old)
      stop = Task.async(fn -> Shifu.stop(agent, "s1", :run) end)

      queued = fn count ->
        Process.info(old, :message_queue_len) == {:message_queue_len, count}
      end

      await(fn -> queued.(1) end)
      send(worker, {:return, {:ok, "an answer"}})
      await(fn -> queued.(2) end)
      :sys.resume(old)

      assert Task.await(stop) == :ok
      assert %{type: :stop_requested} = entry(3)
      assert outcome(4) == {2, :cancelled, nil}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(5)
      assert notice(:late_result) == {:late_result, 2, {:ok, "an answer"}}
      await(fn -> not Process.alive?(worker) end)
    end

    test "keeps such a result out if the agent breaks right after it", context do
      agent = run(context, [{"model", []}], %{"model" => [drop_on_stop: true, run: waits()]})
      worker = running(2)
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/4)
      assert {:error, {:no_reply, _reason}} = Shifu.stop(agent, "s1", :run)
      send(worker, {:return, {:ok, "an answer"}})

      await(fn -> List.last(types(context)) == :run_finished end)
      assert [_input, _model, _stop, %{data: %{outcome: :cancelled}}, _end] = entries(context)
      await(fn -> not Process.alive?(worker) end)
    end

    test "gives up on a tool that takes too long", context do
      sleep = fn _ref, _context -> Process.sleep(:infinity) end
      toolbox = %{"ticket" => [run: waits(), cancel: sleep]}
      agent = run(context, [{"ticket", []}], toolbox, cancel_timeout: 100)
      worker = running(2)
      assert Shifu.stop(agent, "s1", 2) == :ok
      send(worker, {:raise, "oops"})
      assert outcome(4) == {2, :unknown, nil}
    end

    test "leaves a move to the background without effect", context do
      cancel = fn _ref, _context -> Process.sleep(:infinity) end
      toolbox = %{"build" => [run: waits(), cancel: cancel]}
      agent = run(context, [{"build", []}], toolbox, cancel_timeout: 100)
      worker = running(2)
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert Shifu.background(agent, 2) == {:rejected, :stopping}
      send(worker, {:return, {:background, "job-7", %{}}})

      assert outcome(4) == {2, :unknown, nil}
    end
  end

  test "an outcome from the application ends the worker, and what it still says is late",
       context do
    agent = run(context, [{"ticket", []}], %{"ticket" => [run: waits()]})
    worker = running(2)

    assert Shifu.finish(agent, 2, :unknown) == :ok
    assert outcome(3) == {2, :unknown, nil}
    await(fn -> not Process.alive?(worker) end)

    # As if it had been on its way.
    GenServer.cast(agent, {{:result, 2}, worker, {:ok, "T-7"}})
    assert notice(:late_result) == {:late_result, 2, {:ok, "T-7"}}
    GenServer.cast(agent, {{:recover, 2}, worker, :retry})
    assert Shifu.finish(agent, 9, :cancelled) == {:rejected, :not_open}
  end

  describe "after a restart of the agent" do
    test "a worker goes on, and there is only one", context do
      agent =
        run(context, [{"tests", []}], %{
          "tests" => [run: waits(), recover: fn _args, _ref, _context -> :retry end]
        })

      worker = running(2)
      crash(context)
      :ok = Shifu.subscribe(agent, 3)

      send(worker, {:return, {:ok, "green"}})
      assert outcome(3) == {2, :ok, "green"}
      refute_received {:running, _id, _pid}
    end

    test "a result that was reported to the one before is not lost", context do
      agent = run(context, [{"tests", []}], %{"tests" => [run: waits()]})
      worker = running(2)
      old = pid(context)
      :sys.suspend(old)
      send(worker, {:return, {:ok, "green"}})

      await(fn ->
        match?({:message_queue_len, n} when n > 0, Process.info(old, :message_queue_len))
      end)

      crash(context)
      :ok = Shifu.subscribe(agent, 3)

      assert outcome(3) == {2, :ok, "green"}
      assert %{type: :run_finished} = entry(4)
      await(fn -> not Process.alive?(worker) end)
      await(fn -> :sys.get_state(agent).runtime.calls.leaving == %{} end)
    end

    test "and of the storage alike", context do
      agent = run(context, [{"tests", []}], %{"tests" => [run: waits()]})
      worker = running(2)
      FaultyTape.break(context.faults, :append, :error)
      send(worker, {:return, {:ok, "green"}})

      assert outcome(3) == {2, :ok, "green"}
      assert %{type: :run_finished} = entry(4)
      assert %{unknown: unknown, calls: calls} = Shifu.status(agent)
      assert {calls, unknown} == {%{}, %{}}
    end

    test "nothing goes on for a call that has its outcome", context do
      agent =
        run(context, [{"a", []}, {"b", []}], %{
          "a" => [run: waits()],
          "b" => [run: waits()]
        })

      [done, stopped] = for id <- 2..3, do: running(id)
      old = pid(context)

      # Written, but the worker isn't told.
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/4)
      send(done, {:return, {:ok, "a"}})
      await(fn -> pid(context) not in [nil, old] end)
      await(fn -> not Process.alive?(done) end)

      # Written, but the worker isn't killed.
      FaultyTape.break(context.faults, :append, &__MODULE__.write_and_kill/4)
      assert {:error, {:no_reply, _reason}} = Shifu.finish(agent, 3, :cancelled)
      await(fn -> not Process.alive?(stopped) end)

      await(fn -> List.last(types(context)) == :run_finished end)

      assert [_input, _a, _b, %{data: %{outcome: :ok}}, %{data: %{outcome: :cancelled}}, _end] =
               entries(context)
    end

    test "only the new agent's question to the tool counts", context do
      test = self()

      cancel = fn _ref, _context ->
        send(test, {:cancelling, self()})
        Process.sleep(:infinity)
      end

      agent = run(context, [{"a", []}], %{"a" => [run: waits(), cancel: cancel]})
      running(2)
      assert Shifu.stop(agent, "s1", 2) == :ok
      assert_receive {:cancelling, first}
      crash(context)
      assert_receive {:cancelling, second}
      await(fn -> not Process.alive?(first) end)
      assert Process.alive?(second)
    end
  end

  describe "after a restart of the whole Session" do
    defp restart(context, toolbox, opts \\ []) do
      :ok = Shifu.close_session(context.id)
      # Without an input: whatever happens now comes from the Tape.
      agent =
        start(context,
          plugins: opts[:plugins] || [{Caller, calls: [{"tool", %{}, []}]}],
          toolbox: toolbox
        )

      :ok = Shifu.subscribe(agent, opts[:from] || 3)
      agent
    end

    test "the tool is asked with the reference from the Tape", context do
      test = self()
      run = fn _args, _context -> {:background, "job-7", %{}} end
      run(context, [{"tool", []}], %{"tool" => [run: run]})
      assert %{type: :run_finished} = entry(4)

      recover = fn args, ref, context ->
        send(test, {:recover, args, ref, context.session})
        {:running, "job-8"}
      end

      agent = restart(context, %{"tool" => [run: run, recover: recover]}, from: 5)
      assert_receive {:recover, %{}, "job-7", nil}
      assert Shifu.finish(agent, 2, {:ok, 1}) == :ok
      assert outcome(5) == {2, :ok, 1}
    end

    test "a call runs again only if that is safe, with the Session as of its request", context do
      agent = run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      running(2)
      assert Shifu.send_input(agent, "m2", "hurry") == :ok

      test = self()

      again = fn _args, context ->
        send(test, {:again, context.session.position})
        {:ok, 1}
      end

      restart(
        context,
        %{"tool" => [run: again, recover: fn _args, _ref, _context -> :retry end]},
        from: 4
      )

      assert_receive {:again, 2}
      assert outcome(4) == {2, :ok, 1}
    end

    test "the Session as of the request is computed again if a snapshot covers it", context do
      agent = run(context, [{"tool", []}], %{"tool" => [run: waits()]}, snapshot_every: 3)
      running(2)
      assert Shifu.send_input(agent, "m2", "hurry") == :ok

      test = self()

      again = fn _args, context ->
        send(test, {:again, context.session.position})
        {:ok, 1}
      end

      :ok = Shifu.close_session(context.id)
      # Reads what is after the snapshot. The next read is for the call.
      FaultyTape.break(context.faults, :read, fn _id, _from, _opts -> :ok end)
      FaultyTape.break(context.faults, :read, :error)

      start(context,
        plugins: [{Caller, calls: [{"tool", %{}, []}]}],
        toolbox: %{
          "tool" => [run: again, recover: fn _args, _ref, _context -> :retry end]
        }
      )

      assert_receive {:again, 2}, 2_000
      await(fn -> List.last(types(context)) == :run_finished end)
    end

    # How often a plugin sees the first entry: when it is written, when the plugin
    # catches up after the restart, and to compute the Session as of the request.
    for {step, turn} <- ["catches up": 2, "computes the Session as of the request": 3] do
      test "a call waits for a plugin that breaks when it #{step}", context do
        seen = start_supervised!({Agent, fn -> 0 end})

        apply_entry = fn session, entry ->
          if entry.position == 1 and
               Agent.get_and_update(seen, &{&1 + 1, &1 + 1}) == unquote(turn),
             do: raise("oops")

          session
        end

        opts = [plugins: [{Gate, apply_entry: apply_entry}]]
        run(context, [{"tool", []}], %{"tool" => [run: waits()]}, opts)
        running(2)
        :ok = Shifu.close_session(context.id)

        plugins = Enum.concat(opts[:plugins], [{Caller, calls: [{"tool", %{}, []}]}])
        toolbox = %{"tool" => [run: waits(), recover: :retry]}
        agent = start(context, plugins: plugins, toolbox: toolbox)

        # It is asked again by itself.
        send(running(2), {:return, {:ok, 1}})
        await(fn -> List.last(types(context)) == :run_finished end)
        assert Agent.get(seen, & &1) > unquote(turn)
        assert Shifu.status(agent).broken == []
      end
    end

    test "a call whose worker went down with it is taken for lost, not for crashed", context do
      agent = run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      worker = running(2)

      # As if the agent had found the name of a worker that is gone.
      send(pid(context), {:DOWN, make_ref(), :process, worker, :noproc})
      assert notice(:unknown_outcome) == {:unknown_outcome, 2, :restarted}
      assert Shifu.stop(agent, "s1", :run) == :ok
    end

    test "a call whose tool is gone is unknown, and stays so on a retry", context do
      run(context, [{"tool", []}], %{"tool" => [run: waits()]})
      running(2)

      agent = restart(context, %{})
      await(fn -> Shifu.status(agent).unknown == %{2 => :restarted} end)
      assert Shifu.retry(agent, 2) == {:rejected, :not_registered}
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert outcome(4) == {2, :unknown, nil}
    end

    test "a stop is carried on, and nothing is recovered", context do
      cancel = fn _ref, _context -> Process.sleep(:infinity) end
      agent = run(context, [{"tool", []}], %{"tool" => [run: waits(), cancel: cancel]})
      running(2)
      assert Shifu.stop(agent, "s1", :run) == :ok

      refute_recover = fn _args, _ref, _context -> raise "not asked" end

      toolbox = %{
        "tool" => [
          run: waits(),
          recover: refute_recover,
          cancel: fn _ref, _context -> :cancelled end
        ]
      }

      restart(context, toolbox)
      assert %{type: :stop_requested} = entry(3)
      assert outcome(4) == {2, :cancelled, nil}
      assert %{type: :run_finished, data: %{reason: :stopped}} = entry(5)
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

    def kill(_id, _expected, _entries, _opts), do: Process.exit(self(), :kill)

    def write_and_kill(id, expected, entries, opts) do
      :ok = FaultyTape.append(id, expected, entries, opts)
      Process.exit(self(), :kill)
    end

    # Five groups: the input, two requests, two results, the end of the Run.
    for {name, _break} <- @breaks, turn <- 1..5 do
      test "every call runs once and ends once: #{name}, group #{turn}", context do
        runs = start_supervised!({Agent, fn -> [] end})

        run = fn _args, context ->
          Agent.update(runs, &[context.call_id | &1])
          {:ok, context.call_id}
        end

        calls = [{"a", %{}, []}, {"b", %{}, []}]
        toolbox = %{"a" => [run: run], "b" => [run: run]}

        for _time <- 2..unquote(turn)//1,
            do:
              FaultyTape.break(context.faults, :append, fn _id, _position, _entries, _opts ->
                :ok
              end)

        FaultyTape.break(context.faults, :append, @breaks[unquote(name)])
        agent = start(context, plugins: [{Caller, calls: calls}], toolbox: toolbox)

        await(fn -> Shifu.send_input(agent, "m1", "go") == :ok end)

        # A request that is on the Tape without the agent knowing may have been
        # started. Nobody but the application can say that it wasn't.
        await(fn ->
          with %{unknown: unknown} <- Shifu.status(agent),
               do: Enum.each(unknown, fn {id, _reason} -> Shifu.retry(agent, id) end)

          List.last(types(context)) == :run_finished
        end)

        assert Enum.sort(types(context)) ==
                 Enum.sort([
                   :input_received,
                   :call_requested,
                   :call_requested,
                   :call_finished,
                   :call_finished,
                   :run_finished
                 ])

        assert runs |> Agent.get(& &1) |> Enum.sort() == [2, 3]
      end
    end
  end
end
