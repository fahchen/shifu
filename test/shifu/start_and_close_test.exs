defmodule Shifu.StartAndCloseTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.PluginChildren
  alias Shifu.PluginCrash
  alias Shifu.Starting

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  # Says that init is asked, and waits to be told what it answers.
  defp gated(test) do
    fn _thread ->
      send(test, {:init, self()})

      receive do
        {:answer, fun} -> fun.()
      end
    end
  end

  defp answer(pid, fun \\ fn -> %{} end), do: send(pid, {:answer, fun})

  defp asked do
    assert_receive {:init, pid}, 2_000
    pid
  end

  defp options(context, plugins),
    do: [id: context.id, tape: context.storage, plugins: Shifu.Held.name(plugins)]

  defp session(context), do: Names.whereis({:session, context.id})

  # How many messages the agent has put off.
  defp put_off(session),
    do: :queue.len(:sys.get_state(Names.whereis({:branch, session})).put_off)

  defp other(context) do
    other = %{context | id: context.id <> " 2"}
    on_exit(fn -> Shifu.close_session(other.id) end)
    other
  end

  # A tool that says when it runs, and doesn't return.
  defp hanging_tool(test) do
    fn _args, _context ->
      send(test, {:running, self()})
      receive(do: (:never -> {:ok, nil}))
    end
  end

  # One that takes a while to end: it says when it is asked to, and waits.
  defp stubborn_tool(test) do
    fn _args, _context ->
      Process.flag(:trap_exit, true)
      send(test, {:running, self()})
      receive(do: ({:EXIT, _from, _reason} -> send(test, {:ending, self()})))
      receive(do: (:go_on -> {:ok, nil}))
    end
  end

  # A tool that says that it ran.
  defp ran(test) do
    fn _args, _context ->
      send(test, :ran)
      {:ok, nil}
    end
  end

  defp tool(run), do: %{"wait" => [run: run]}

  test "the processes of a Session, in the order they start", context do
    session =
      start(context, plugins: [{Starting, fun: fn -> Agent.start_link(fn -> nil end) end}])

    assert %{state: :ready} = Shifu.status(session)
    tree = session(context)

    started =
      for {id, pid, _type, _modules} <- Supervisor.which_children(tree) do
        {:ok, %{restart: restart}} = :supervisor.get_childspec(tree, id)
        {id, pid, restart}
      end

    assert Enum.reverse(started) == [
             {Shifu.Kernel.Agent, pid(context), :permanent},
             {Shifu.Kernel.TapeWriter, Names.whereis({:tape_writer, context.id}), :permanent},
             {Shifu.Kernel.BranchSupervisor, Names.whereis({:branch_supervisor, context.id}),
              :permanent}
           ]

    line = Names.whereis({:branch_supervisor, context.id})

    in_line =
      for {id, pid, _type, _modules} <- Supervisor.which_children(line) do
        {:ok, %{restart: restart}} = :supervisor.get_childspec(line, id)
        {id, pid, restart}
      end

    assert Enum.reverse(in_line) == [
             {Shifu.Kernel.Branch, branch(context), :permanent},
             {:entry_pipelines, Names.whereis({:entry_pipelines, context.id}), :permanent},
             {Shifu.Kernel.Plugins, Names.whereis({:plugins, context.id}), :permanent},
             {:workers, Names.whereis({:workers, context.id}), :permanent},
             {:branches, Names.whereis({:branches, context.id}), :permanent}
           ]

    # There is no other way to ask a supervisor.
    assert elem(:sys.get_state(line), 2) == :rest_for_one
    assert elem(:sys.get_state(tree), 2) == :one_for_one
    plugins = Names.whereis({:plugins, context.id})

    # One for each plugin, and the processes that one brings along. None is started again
    # from here.
    assert %{strategy: :one_for_one} = :sys.get_state(plugins)
    names = for {:undefined, pid, _type, _mod} <- Supervisor.which_children(plugins), do: pid

    expected = [
      plugin(context, Starting),
      plugin(context, Shifu.Toolbox),
      Names.whereis({:plugin_children, context.id, Starting})
    ]

    assert Enum.sort(names) == Enum.sort(expected)

    for module <- [Plugin, PluginChildren],
        do: assert(%{restart: :temporary} = module.child_spec([]))
  end

  describe "asking init" do
    test "holds up no other Session", context do
      options = options(context, [{First, init: gated(self())}])
      starting = Task.async(fn -> Shifu.start_session(options) end)
      init = asked()

      other = other(context)
      another = Task.async(fn -> Shifu.start_session(options(other, [])) end)
      assert {:ok, {:ok, _session}} = Task.yield(another, 500)

      answer(init)
      assert {:ok, _session} = Task.await(starting)
    end

    test "that fails is the answer, and the ID can be used again", context do
      for {init, opts} <- [
            {fn _thread -> :wrong end, []},
            {fn _thread -> raise "oops" end, []},
            {fn _thread -> Process.sleep(:infinity) end, [init_timeout: 30]}
          ] do
        plugins = [{First, [init: init] ++ opts}]

        assert {:error, %PluginCrash{plugin: First, callback: :init}} =
                 Shifu.start_session(options(context, plugins))

        assert session(context) == nil
      end

      assert {:ok, _session} = Shifu.start_session(options(context, []))
    end

    test "is waited for by a supervisor of the application", context do
      test = self()
      plugins = [{First, init: gated(test)}]
      spec = {Shifu, options(context, plugins)}
      after_it = %{id: :after, start: {Task, :start_link, [fn -> send(test, :after) end]}}

      starting =
        Task.async(fn ->
          Process.flag(:trap_exit, true)
          Supervisor.start_link([spec, after_it], strategy: :one_for_one)
        end)

      init = asked()
      refute_received :after
      answer(init, fn -> :wrong end)

      assert {:error, {:shutdown, {:failed_to_start_child, {Shifu, _id}, reason}}} =
               Task.await(starting)

      assert %PluginCrash{plugin: First, callback: :init} = reason
      refute_received :after

      starting = Task.async(fn -> Supervisor.start_link([spec], strategy: :one_for_one) end)
      init = asked()
      answer(init)
      assert {:ok, _supervisor} = Task.await(starting)
    end

    test "is all that start_session waits for, not the Tape", context do
      test = self()

      # The first read is for the list of plugins, which start_session does wait for.
      FaultyTape.break(context.faults, :load_snapshot, fn _id, _line, _at_most, _opts -> :ok end)

      FaultyTape.break(context.faults, :load_snapshot, fn _id, _line, _at_most, _opts ->
        send(test, {:reading, self()})
        receive(do: (:go_on -> :ok))
      end)

      plugins = [{Starting, fun: Starting.waits(test)}]
      starting = Task.async(fn -> Shifu.start_session(options(context, plugins)) end)
      assert_receive {:reading, reader}
      assert {:ok, {:ok, session}} = Task.yield(starting, 500)

      send(reader, :go_on)
      assert %{state: :starting} = Shifu.status(session)
      assert_receive {:starting, child}
      send(child, :go_on)
    end

    test "that fails ends the Session, also when nobody waits for it", context do
      options = options(context, [{First, init: gated(self())}])
      starting = spawn(fn -> Shifu.start_session(options) end)
      init = asked()
      session = session(context)
      Process.exit(starting, :kill)

      monitor = Process.monitor(session)
      answer(init, fn -> :wrong end)
      assert_receive {:DOWN, ^monitor, :process, ^session, :shutdown}, 2_000
    end

    test "is waited for also if the agent breaks meanwhile", context do
      options = options(context, [{First, init: gated(self())}])

      for {brought, result} <- [{:wrong, :error}, {%{}, :ok}] do
        starting = Task.async(fn -> Shifu.start_session(options) end)
        init = asked()
        crash_while_starting(context)
        answer(init, fn -> brought end)
        assert {^result, _rest} = Task.await(starting)
        # It is asked once.
        refute_received {:init, _again}
      end
    end

    test "is waited for no longer once the Session is gone", context do
      options = options(context, [{First, init: gated(self())}])
      starting = Task.async(fn -> Shifu.start_session(options) end)
      _init = asked()
      # Closed before the caller watches it, the reason would be lost.
      session = Names.whereis({:session, context.id})

      await(fn ->
        {:process, session} in elem(Process.info(starting.pid, :monitors), 1)
      end)

      assert Shifu.close_session(context.id) == :ok
      assert Task.await(starting) == {:error, :shutdown}
    end

    defp crash_while_starting(context) do
      pid = pid(context)
      Process.exit(pid, :kill)
      await(fn -> pid(context) not in [nil, pid] end)
    end
  end

  describe "before it is ready" do
    test "nothing is asked and no tool runs, while a process takes its time", context do
      test = self()

      propose = fn state ->
        send(test, {:asked, state.number})
        :pass
      end

      run = ran(test)
      plugins = [{First, propose: propose}, {Starting, fun: Starting.waits(test)}]

      {:ok, session} =
        Shifu.start_session(options(context, [{Shifu.Toolbox, tools: tool(run)} | plugins]))

      assert_receive {:starting, child}

      assert %{state: :starting, plugins: %{Starting => :starting}} =
               status = Shifu.status(session)

      assert map_size(status) == 2
      assert Shifu.subscribe(session) == :ok

      call = Task.async(fn -> Shifu.call(session, "wait", %{}, id: "c1") end)
      await(fn -> put_off(session) == 1 end)
      refute_received {:asked, _number}
      refute_received :ran

      send(child, :go_on)
      assert Task.await(call) == :ok
      assert_receive :ran
      assert_receive {:asked, _number}
    end

    test "what is sent waits, and is written in that order", context do
      plugins = [{Starting, fun: Starting.waits(self())}]
      {:ok, session} = Shifu.start_session(options(context, plugins))
      assert_receive {:starting, child}

      sent =
        for n <- 1..3 do
          task = Task.async(fn -> send_and_wait(session, n, "hi") end)
          await(fn -> put_off(session) == n end)
          task
        end

      assert entries(context) == []
      send(child, :go_on)
      assert Task.await_many(sent) == [:ok, :ok, :ok]
      assert for(%{data: data} <- entries(context), do: data.input_id) == [1, 2, 3]
    end

    test "a stop is written at once, before what waits", context do
      session = start(context)
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.close_session(context.id)

      plugins = [{Starting, fun: Starting.waits(self())}]
      {:ok, ^session} = Shifu.start_session(options(context, plugins))
      assert_receive {:starting, child}
      input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
      await(fn -> put_off(session) == 1 end)
      # Before the Tape is being read, the stop would be answered with an error.
      _state = rest(context)

      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> types(context) == [:input_received, :stop_requested, :run_finished] end)
      assert %{state: :starting} = Shifu.status(session)

      send(child, :go_on)
      assert Task.await(input) == :ok
    end

    test "a stop is kept while the state isn't there, and written first", context do
      session = start(context)
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.close_session(context.id)

      plugins = [{First, init: gated(self())}]
      starting = Task.async(fn -> Shifu.start_session(options(context, plugins)) end)
      init = asked()
      assert %{state: :starting, plugins: %{First => :starting}} = Shifu.status(session)
      input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
      await(fn -> put_off(session) == 1 end)

      assert Shifu.stop(session, "s1", :run) == {:error, :rebuilding}
      assert types(context) == [:input_received]

      answer(init)
      assert {:ok, ^session} = Task.await(starting)
      assert Task.await(input) == :ok
      assert [:input_received, :stop_requested | later] = types(context)
      assert :input_received in later
    end
  end

  describe "closing" do
    test "ends the calls, then the processes of plugins, then the agent", context do
      plugin = fn -> Agent.start_link(fn -> nil end) end

      plugins = [
        {Starting, fun: plugin},
        {Starting, as: :last, fun: plugin},
        {First, propose: once(Shifu.Plugin.call("wait", %{}))}
      ]

      start(context, plugins: plugins, toolbox: tool(hanging_tool(self())))
      assert_receive {:running, tool}

      names = %{
        tool => :tool,
        child(context, Starting) => :first,
        child(context, {Starting, :last}) => :last,
        pid(context) => :agent
      }

      for pid <- Map.keys(names), do: Process.monitor(pid)
      assert Shifu.close_session(context.id) == :ok

      order =
        for _pid <- names do
          assert_receive {:DOWN, _monitor, :process, pid, _reason}
          names[pid]
        end

      assert [:tool, one, two, :agent] = order
      assert Enum.sort([one, two]) == [:first, :last]
    end

    defp once(entry) do
      fn session -> if session.number == 1, do: {:ok, [entry]}, else: :pass end
    end

    defp child(context, plugin) do
      [{_id, child, _type, _modules}] =
        Supervisor.which_children(Names.via({:plugin_children, context.id, plugin}))

      child
    end

    test "a call that runs isn't an error, it is lost", context do
      plugins = [{First, propose: once(Shifu.Plugin.call("wait", %{}))}]
      tools = tool(hanging_tool(self()))
      start(context, plugins: plugins, toolbox: tools)
      assert_receive {:running, _tool}

      assert Shifu.close_session(context.id) == :ok
      assert types(context) == [:call_requested]

      start(context, plugins: plugins, toolbox: tools)
      await(fn -> length(entries(context)) == 2 end)
      assert %{outcome: :unknown, value: :lost} = List.last(entries(context)).data
    end

    test "a call that is written and not started never runs", context do
      test = self()
      run = ran(test)
      session = start(context, toolbox: tool(run))

      FaultyTape.after_group(context.faults, 1, fn ->
        spawn(fn -> Shifu.close_session(context.id) end)
        await(fn -> Names.whereis({:workers, context.id}) == nil end)
      end)

      _lost_or_not = Shifu.call(session, "wait", %{}, id: "c1")
      await(fn -> session(context) == nil end)
      assert types(context) == [:call_requested]
      refute_received :ran

      start(context, toolbox: tool(run))
      await(fn -> length(entries(context)) == 2 end)
      assert %{outcome: :unknown, value: :lost} = List.last(entries(context)).data
      refute_received :ran
    end

    test "nothing is written once the processes of plugins end", context do
      test = self()
      session = context.id

      # Writes something when it is asked to end.
      last_words = fn ->
        supervisor = self()

        started =
          Task.start_link(fn ->
            Process.flag(:trap_exit, true)
            send(supervisor, :ready)

            receive do
              {:EXIT, _supervisor, _reason} ->
                send(test, {:said, send_and_wait(session, "last", "words")})
            end
          end)

        receive(do: (:ready -> started))
      end

      start(context, plugins: [{Starting, fun: last_words}])
      :ok = send_and_wait(session, "m1", "hi")
      assert Shifu.close_session(context.id) == :ok
      assert_receive {:said, {:error, :rebuilding}}
      assert types(context) == [:input_received]
    end

    test "waits for its own calls, and no other Session does", context do
      plugins = [{First, propose: once(Shifu.Plugin.call("wait", %{}))}]
      tools = tool(stubborn_tool(self()))
      session = start(context, plugins: plugins, toolbox: tools)
      assert_receive {:running, tool}
      old = session(context)

      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      assert_receive {:ending, ^tool}
      also_closing = Task.async(fn -> Shifu.close_session(context.id) end)

      other = other(context)
      another = Task.async(fn -> Shifu.start_session(options(other, [])) end)
      assert {:ok, {:ok, _session}} = Task.yield(another, 500)

      again = Task.async(fn -> Shifu.start_session(options(context, [])) end)
      assert Task.yield(again, 50) == nil

      send(tool, :go_on)
      assert Task.await(closing) == :ok
      assert Task.await(also_closing) in [:ok, {:error, :not_found}]
      refute Process.alive?(old)
      assert Task.await(again) == {:ok, session}
    end

    test "may break meanwhile", context do
      plugins = [{First, propose: once(Shifu.Plugin.call("wait", %{}))}]
      start(context, plugins: plugins, toolbox: tool(stubborn_tool(self())))
      assert_receive {:running, tool}
      session = session(context)
      line = Names.whereis({:branch_supervisor, context.id})
      monitor = Process.monitor(line)

      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      assert_receive {:ending, ^tool}
      Process.exit(session, :kill)
      assert Task.await(closing) == :ok

      # The line lives on under the names of the Session until its tool is over,
      # which has taken the signal to end.
      Process.exit(tool, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^line, _reason}
    end

    test "a supervisor of the application waits for it too", context do
      plugins = [{First, propose: once(Shifu.Plugin.call("wait", %{}))}]
      start(context, plugins: plugins, toolbox: tool(stubborn_tool(self())))
      assert_receive {:running, tool}
      old = session(context)
      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      assert_receive {:ending, ^tool}

      again =
        Task.async(fn ->
          Supervisor.start_link([{Shifu, options(context, [])}], strategy: :one_for_one)
        end)

      assert Task.yield(again, 50) == nil
      send(tool, :go_on)
      assert Task.await(closing) == :ok
      assert {:ok, _supervisor} = Task.await(again)
      refute Process.alive?(old)
    end

    test "is only for the Sessions of Shifu", context do
      start_supervised!({Shifu, options(context, [])})
      assert Shifu.close_session(context.id) == {:error, :not_found}
      assert Shifu.close_session("no such Session") == {:error, :not_found}
      _state = rest(context)
      assert %{state: :ready} = Shifu.status(Shifu.thread(context.id))
    end
  end

  describe "what breaks" do
    test "the task of a tool: the call is an error, and ran once", context do
      plugins = [{First, propose: once(Shifu.Plugin.call("wait", %{}))}]
      start(context, plugins: plugins, toolbox: tool(hanging_tool(self())))
      assert_receive {:running, runner}
      Process.exit(runner, :kill)

      await(fn -> length(entries(context)) == 2 end)
      assert %{outcome: :error, value: {:exit, "killed"}} = List.last(entries(context)).data
      refute_received {:running, _again}
    end

    test "the task of a callback: nothing is written, and it is asked again", context do
      test = self()
      once_hangs = :counters.new(1, [])

      check = fn _session, _entry ->
        if :counters.get(once_hangs, 1) == 0 do
          :counters.add(once_hangs, 1, 1)
          send(test, {:asking, self()})
          receive(do: (:never -> :ok))
        end

        :ok
      end

      session = start(context, plugins: [{First, check_entry: check}])
      input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
      assert_receive {:asking, task}
      Process.exit(task, :kill)

      await(fn -> retrying?(context) end)

      assert [%PluginCrash{plugin: First, reason: {:exit, :killed}}] =
               Shifu.status(session).broken

      assert entries(context) == []
      _state = next_try(context)
      assert Task.await(input) == :ok
    end

    test "the agent: calls and processes go on, and init isn't asked again", context do
      test = self()

      init = fn _thread ->
        send(test, :asked_init)
        %{}
      end

      run = fn _args, _context ->
        send(test, {:running, self()})
        receive(do: (:go_on -> {:ok, 1}))
      end

      plugins = [
        {First, init: init, propose: once(Shifu.Plugin.call("wait", %{}))},
        {Starting, fun: fn -> Agent.start_link(fn -> nil end) end}
      ]

      start(context, plugins: plugins, toolbox: tool(run))
      assert_receive :asked_init
      assert_receive {:running, runner}
      child = child(context, Starting)

      crash(context)
      assert child(context, Starting) == child
      assert worker(context, {"main", 2}) == runner
      send(runner, :go_on)

      await(fn -> length(entries(context)) == 2 end)
      _state = rest(context)
      assert types(context) == [:call_requested, :call_finished]
      refute_received :asked_init
    end

    test "the process of a plugin: the branch still has what it brought", context do
      plugins = [{First, init: gated(self())}, {Starting, fun: Starting.waits(self())}]
      starting = Task.async(fn -> Shifu.start_session(options(context, plugins)) end)
      answer(asked())
      {:ok, session} = Task.await(starting)
      assert_receive {:starting, one}
      send(one, :go_on)
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      supervisor = session(context)

      for plugin <- [First, Starting], do: Process.exit(plugin(context, plugin), :kill)
      assert_receive {:starting, two}, 2_000
      refute_received {:init, _pid}
      assert %{state: :starting} = Shifu.status(session)
      input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
      await(fn -> put_off(session) == 1 end)
      send(two, :go_on)

      assert Task.await(input) == :ok
      assert %{state: :ready} = Shifu.status(session)
      assert session(context) == supervisor
    end

    test "the whole line: init is asked again, also later, and the Session stays", context do
      plugins = [{First, init: gated(self())}]
      starting = Task.async(fn -> Shifu.start_session(options(context, plugins)) end)
      answer(asked())
      {:ok, session} = Task.await(starting)
      supervisor = session(context)

      Process.exit(Names.whereis({:branch_supervisor, context.id}), :kill)
      answer(asked(), fn -> :wrong end)
      answer(asked(), fn -> :wrong end)

      # An agent that starts meanwhile waits for the next try.
      init = asked()
      crash_while_starting(context)
      assert %{state: :starting} = Shifu.status(session)
      answer(init)

      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert session(context) == supervisor
    end

    test "the agent and the branch, and then the Tape: the Session stays", context do
      session = start(context)
      supervisor = session(context)
      # Killed before it has told the next agent that its plugins work.
      branch = suspend(context)
      crash_while_starting(context)
      FaultyTape.break(context.faults, :read, :error)
      Process.exit(branch, :kill)

      await(fn -> branch(context) not in [nil, branch] end)
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert session(context) == supervisor
    end

    test "the process of a plugin and the branch: init of each is asked once more", context do
      plugins = [{First, init: gated(self())}, {Second, init: gated(self())}]
      starting = Task.async(fn -> Shifu.start_session(options(context, plugins)) end)
      answer(asked())
      answer(asked())
      {:ok, session} = Task.await(starting)
      _state = rest(context)
      other = plugin(context, Second)

      # The branch dies before it can start another one.
      branch = suspend(context)
      Process.exit(plugin(context, First), :kill)
      Process.exit(branch, :kill)
      answer(asked())
      answer(asked())
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      refute_received {:init, _another}
      assert plugin(context, Second) not in [nil, other]
    end

    test "the process of a plugin while a group goes on: the group starts over", context do
      test = self()

      check = fn _session, _entry ->
        send(test, {:asking, self()})
        receive(do: (:go_on -> :ok))
      end

      session = held_up(context, check_entry: check)
      input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
      assert_receive {:asking, pipeline}
      monitor = Process.monitor(pipeline)
      Process.exit(plugin(context, Starting), :kill)
      assert_receive {:starting, child}, 2_000
      assert_receive {:DOWN, ^monitor, :process, ^pipeline, _reason}
      # A stop doesn't wait, and the group doesn't start over before it is ready.
      assert Shifu.stop(session, "s1", :run) == :ok
      refute_received {:asking, _again}

      send(child, :go_on)
      assert_receive {:asking, again}
      send(again, :go_on)
      assert Task.await(input) == :ok
    end

    # A Session with a process that waits for the test each time it starts.
    defp held_up(context, script \\ []) do
      plugins = [{First, script}, {Starting, fun: Starting.waits(self())}]
      {:ok, session} = Shifu.start_session(options(context, plugins))
      assert_receive {:starting, child}
      send(child, :go_on)
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      session
    end

    test "the supervisor of plugins: calls end with it, the processes start again", context do
      plugins = [
        {First, propose: once(Shifu.Plugin.call("wait", %{}))},
        {Starting, fun: Starting.waits(self())}
      ]

      {:ok, session} =
        Shifu.start_session(
          options(context, [{Shifu.Toolbox, tools: tool(hanging_tool(self()))} | plugins])
        )

      assert_receive {:starting, one}
      send(one, :go_on)
      assert_receive {:running, runner}
      monitor = Process.monitor(runner)
      branch = branch(context)

      Process.exit(Names.whereis({:plugins, context.id}), :kill)
      assert_receive {:DOWN, ^monitor, :process, ^runner, _reason}
      assert_receive {:starting, two}, 2_000
      assert %{state: :starting, plugins: %{Starting => :starting}} = Shifu.status(session)

      send(two, :go_on)
      await(fn -> match?(%{plugins: %{Starting => :running}}, Shifu.status(session)) end)
      await(fn -> types(context) == [:call_requested, :call_finished] end)
      assert %{data: %{outcome: :error}} = List.last(entries(context))
      assert branch(context) == branch
    end

    test "the supervisors of calls and of groups: the Session goes on", context do
      session = start(context)
      supervisor = session(context)

      for {part, id} <- [workers: "m1", entry_pipelines: "m2"] do
        pid = Names.whereis({part, context.id})
        Process.exit(pid, :kill)
        await(fn -> Names.whereis({part, context.id}) not in [nil, pid] end)
        await(fn -> send_and_wait(session, id, "hi") == :ok end)
      end

      assert session(context) == supervisor
    end

    test "nothing is written or started while the supervisor of calls is gone", context do
      test = self()
      run = ran(test)
      session = start(context, toolbox: tool(run))
      supervisor = Names.whereis({:branch_supervisor, context.id})

      FaultyTape.after_group(context.faults, 1, fn ->
        hold(supervisor, context, :workers)
      end)

      assert Shifu.call(session, "wait", %{}, id: "c1") == :ok
      assert send_and_wait(session, "m1", "hi") == {:error, :rebuilding}
      assert %{state: :rebuilding} = Shifu.status(session)
      refute_received :ran

      :ok = :sys.resume(supervisor)
      await(fn -> length(entries(context)) == 2 end)
      assert session |> Shifu.thread() |> GenServer.whereis() |> Process.alive?()
    end

    test "a call waits while the supervisor of calls is gone", context do
      test = self()
      run = ran(test)
      session = start(context, toolbox: tool(run))
      pid = pid(context)
      supervisor = Names.whereis({:branch_supervisor, context.id})
      branch = suspend(context)

      call = Task.async(fn -> Shifu.call(session, "wait", %{}, id: "c1") end)
      await(fn -> Process.info(branch, :message_queue_len) == {:message_queue_len, 1} end)

      FaultyTape.after_group(context.faults, 1, fn ->
        hold(supervisor, context, :workers)
      end)

      :sys.resume(branch)
      assert Task.await(call) == :ok
      assert %{state: :ready, calls: calls} = Shifu.status(session)
      assert map_size(calls) == 1
      refute_received :ran

      :ok = :sys.resume(supervisor)
      assert_receive :ran
      assert pid(context) == pid
    end

    test "a group waits while the supervisor of its task is gone", context do
      check = fn _supervisor, _entry -> :ok end
      session = start(context, plugins: [{First, check_entry: check}])
      pid = pid(context)
      supervisor = Names.whereis({:branch_supervisor, context.id})
      _state = rest(context)
      hold(supervisor, context, :workers)

      input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
      assert Task.yield(input, 30) == nil
      :ok = :sys.resume(supervisor)
      assert Task.await(input) == :ok
      assert pid(context) == pid
    end

    # Kills a part of the Session and keeps its supervisor from starting it again.
    defp hold(supervisor, context, part) do
      pid = Names.whereis({part, context.id})
      monitor = Process.monitor(pid)
      :ok = :sys.suspend(supervisor)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
      end
    end

    test "a tool that ends while the processes of plugins start again waits", context do
      call = fn name -> Shifu.Plugin.call(name, %{}) end

      propose = fn state ->
        calls = [call.("finishes"), call.("breaks"), call.("late")]
        if state.number == 1, do: {:ok, calls}, else: :pass
      end

      test = self()

      run = fn name ->
        fn _args, _context ->
          send(test, {name, self()})
          receive(do: (:go_on -> {:ok, name}))
        end
      end

      tools = %{
        "finishes" => [run: run.(:finishes)],
        "breaks" => [run: run.(:breaks)],
        "late" => [run: run.(:late), timeout: 200]
      }

      plugins = [
        {Shifu.Toolbox, tools: tools},
        {First, propose: propose},
        {Starting, fun: Starting.waits(test)}
      ]

      {:ok, _session} = Shifu.start_session(options(context, plugins))
      assert_receive {:starting, one}
      send(one, :go_on)
      assert_receive {:finishes, finishes}
      assert_receive {:breaks, breaks}
      assert_receive {:late, late}
      late = Process.monitor(late)

      Process.exit(plugin(context, Starting), :kill)
      assert_receive {:starting, two}, 2_000
      send(finishes, :go_on)
      Process.exit(breaks, :kill)
      # Its time limit holds while the Session starts.
      assert_receive {:DOWN, ^late, :process, _pid, :killed}, 1_000
      await(fn -> for(n <- 2..4, do: done?(context, {"main", n})) == [true, true, true] end)
      assert Enum.all?(entries(context), &(&1.type == :call_requested))

      send(two, :go_on)
      await(fn -> length(entries(context)) == 6 end)

      outcomes = for %{type: :call_finished, data: data} <- entries(context), do: data.outcome
      assert Enum.sort(outcomes) == [:error, :error, :ok]
    end

    test "what is told twice or comes late changes nothing", context do
      test = self()

      init = fn _thread ->
        send(test, {:init, self()})
        receive(do: (:go_on -> %{}))
      end

      plugins = [{First, init: init}]
      starting = Task.async(fn -> Shifu.start_session(options(context, plugins)) end)
      assert_receive {:init, asking}
      process = plugin(context, First)
      send(process, :stray)
      # It is at it already.
      {config, _later, _parts, true} = :sys.get_state(branch(context)).plugins.asking
      :ok = Plugin.ask_init(process, config)
      send(asking, :go_on)
      {:ok, session} = Task.await(starting)
      refute_received {:init, _another}

      send(process, :stray)
      _state = :sys.get_state(process)
      GenServer.cast(branch(context), {:plugin, process, First, {:init, :another, :late}})
      _state = rest(context)
      assert %{state: :ready, plugins: %{First => :no_processes}} = Shifu.status(session)
    end

    test "the Tape, while a group waits: the group comes to nothing", context do
      test = self()
      asked_once = :counters.new(1, [])

      check = fn _session, entry ->
        if entry.data.input_id == "m1" and :counters.get(asked_once, 1) == 0 do
          :counters.add(asked_once, 1, 1)
          send(test, :asking)
          receive(do: (:never -> :ok))
        end

        :ok
      end

      session = held_up(context, check_entry: check)
      pid = pid(context)
      :ok = send_and_wait(session, "m0", "hi")
      input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
      assert_receive :asking
      Process.exit(plugin(context, Starting), :kill)
      assert_receive {:starting, child}, 2_000

      # The Tape stays broken until the test says otherwise.
      up = :atomics.new(1, [])
      FaultyTape.break(context.faults, :read, down(context.faults, up))
      # A subscriber that is behind has the Tape read.
      assert Shifu.subscribe(session) == :ok

      send(child, :go_on)
      assert Task.await(input) == {:error, :rebuilding}
      assert %{state: :rebuilding} = Shifu.status(session)
      assert pid(context) == pid

      :atomics.put(up, 1, 1)
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert pid(context) == pid
    end

    # A fault that stays until `up` is set.
    defp down(faults, up) do
      fn _id, _seen, _opts ->
        if :atomics.get(up, 1) == 0 do
          FaultyTape.break(faults, :read, down(faults, up))
          raise "the Tape is down"
        end
      end
    end

    test "the Tape, while a plugin starts again: it is read without it", context do
      session = held_up(context)
      :ok = send_and_wait(session, "m1", "hi")
      Process.exit(plugin(context, Starting), :kill)
      assert_receive {:starting, child}, 2_000

      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.stop(session, "s1", :run) == {:error, :broken}
      await(fn -> types(context) == [:input_received, :stop_requested, :run_finished] end)
      assert %{state: :starting} = Shifu.status(session)

      send(child, :go_on)
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
    end

    test "the agent over and over: the Session ends, and can be opened again", context do
      session = start(context)
      :ok = send_and_wait(session, "m1", "hi")
      supervisor = session(context)
      monitor = Process.monitor(supervisor)

      for _time <- 1..3, do: crash_while_starting(context)
      Process.exit(pid(context), :kill)
      assert_receive {:DOWN, ^monitor, :process, ^supervisor, :shutdown}

      start_again(context, [])
      assert %{position: {"main", 2}} = Shifu.status(session)
      assert [%Entry{type: :input_received}] = entries(context)
    end
  end
end
