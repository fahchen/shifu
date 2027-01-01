defmodule Shifu.Kernel.PluginTest do
  @moduledoc """
  Each plugin has a process that has its code run and its own processes started, whatever
  they do. If that process breaks, it is started again.
  """

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Held
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Closing
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.PluginConfig
  alias Shifu.PluginCrash

  defmodule Child do
    @moduledoc "A process, given as `{id, what its child spec does, how it starts}`."

    def child_spec({id, spec, start}) do
      spec.(id)
      %{id: id, start: {Kernel, :apply, [start, [id]]}}
    end
  end

  defmodule Brings do
    @moduledoc "Brings the processes in its option `:children`."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, opts), do: %{children: opts[:children]}
  end

  defp runs(_id), do: Agent.start_link(fn -> nil end)
  defp right(_id), do: :ok

  # Not before the test says so.
  defp waits(test) do
    fn id ->
      send(test, {:starting, id, self()})
      receive(do: (:go_on -> runs(id)))
    end
  end

  # Doesn't wait until the processes are there.
  defp open(context, plugins, extra \\ []) do
    opts = [id: context.id, tape: context.storage, plugin_restart_delay: 20]
    opts = Keyword.merge(opts, [plugins: Held.name(plugins)] ++ extra)
    {:ok, session} = Shifu.start_session(opts)
    :ok = Shifu.subscribe(session)
    session
  end

  defp now(session, plugins) do
    await(fn -> Map.take(Shifu.status(session).plugins, Map.keys(plugins)) == plugins end)
  end

  defp failed(plugin) do
    assert_receive {:shifu, _id, {:notice, {:plugin_processes_failed, ^plugin, reason}}}, 500
    reason
  end

  defp gone(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  describe "a child spec that is wrong stops its plugin and nothing else," do
    for {what, children} <- [
          "a module without one": [:no_module],
          "no child at all": [1],
          "without a start": [%{id: 1, token: "whisper"}],
          "with a start that is none": [%{id: 1, start: "whisper"}],
          "the same twice": [{Agent, :a}, {Agent, :a}],
          "with what no supervisor of these takes": [
            %{id: 1, start: {Agent, :start_link, []}, significant: true, restart: :temporary}
          ]
        ] do
      @children children
      test "#{what}", context do
        log =
          capture_log(fn ->
            plugins = [{Brings, children: @children}, {Brings, as: :right, children: []}]
            session = open(context, plugins)
            now(session, %{Brings => :stopped, {Brings, :right} => :no_processes})
            await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
            assert send_and_wait(session, "m1", "hi") == :ok
          end)

        # Nobody may have subscribed yet when it is told.
        assert log =~ "#{context.id}: {:plugin_processes_failed, #{inspect(Brings)}, "
        refute log =~ "whisper"
      end
    end

    test "that raises, and what was there before it", context do
      test = self()

      breaks = fn _id ->
        [{_id, first, _type, _modules}] =
          Supervisor.which_children(Names.whereis({:plugin_children, context.id, Brings}))

        send(test, {:first, first})
        :lists.nth(0, ["whisper of a child spec"])
      end

      log =
        capture_log(fn ->
          # The specs of all are asked for before any is started, so this is a change.
          session = open(context, [{Brings, children: [{Child, {1, &right/1, &runs/1}}]}])
          now(session, %{Brings => :running})
          children = [{Child, {1, &right/1, &runs/1}}, {Child, {2, breaks, &runs/1}}]
          assert Shifu.update_plugin(session, Brings, children: Held.name(children)) == :ok
          assert_receive {:first, first}
          assert {:function_clause, _stacktrace} = failed(Brings)
          gone(first)
          now(session, %{Brings => :stopped})
        end)

      refute log =~ "whisper of a child spec"
    end
  end

  test "a change ends what isn't as it was before it asks for the new child spec", context do
    test = self()

    told = fn id ->
      supervisor = Names.whereis({:plugin_children, context.id, Brings})
      there = for {id, _pid, _type, _modules} <- Supervisor.which_children(supervisor), do: id
      send(test, {:spec, id, Enum.sort(there)})
    end

    child = fn id, spec -> {Child, {id, spec, &runs/1}} end
    session = open(context, [{Brings, children: [child.(1, &right/1), child.(2, &right/1)]}])
    now(session, %{Brings => :running})
    [first] = for {1, pid, _type, _modules} <- children(context), do: pid

    changed = Held.name([child.(1, &right/1), child.(2, told)])
    assert Shifu.update_plugin(session, Brings, children: changed) == :ok
    assert_receive {:spec, 2, [1]}
    await(fn -> length(children(context)) == 2 end)
    assert {1, first, :worker, [Kernel]} in children(context)

    # It can be brought back after a wrong one.
    assert Shifu.update_plugin(session, Brings, children: [:no_module]) == :ok
    now(session, %{Brings => :stopped})
    assert Shifu.update_plugin(session, Brings, children: changed) == :ok
    now(session, %{Brings => :running})
    assert_receive {:spec, 2, []}
  end

  defp children(context),
    do: Supervisor.which_children(Names.whereis({:plugin_children, context.id, Brings}))

  test "what a supervisor that gave up had is started again as a whole", context do
    children = [{Child, {1, &right/1, &runs/1}}]
    session = open(context, [{Brings, children: children}])
    now(session, %{Brings => :running})
    Process.exit(Names.whereis({:plugin_children, context.id, Brings}), :kill)
    now(session, %{Brings => :stopped})

    more = Held.name([{Child, {2, &right/1, &runs/1}} | children])
    assert Shifu.update_plugin(session, Brings, children: more) == :ok
    now(session, %{Brings => :running})
    assert length(children(context)) == 2
  end

  describe "while a process starts and doesn't get to an end," do
    setup context do
      hangs = {Child, {:hangs, &right/1, waits(self())}}
      right = {Child, {:right, &right/1, &runs/1}}
      later = {Brings, as: :later, children: [right]}
      %{plugins: &[{Brings, [children: [right, hangs]] ++ &1}, later], context: context}
    end

    test "the Session closes", %{context: context, plugins: plugins} do
      open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      monitor = Process.monitor(supervisor)
      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      assert Task.await(closing, 1_000) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^supervisor, :killed}
    end

    test "the plugin is stopped once its time is over, and the next one's turn comes",
         %{context: context, plugins: plugins} do
      session = open(context, plugins.(init_timeout: 300))
      assert_receive {:starting, :hangs, supervisor}
      assert failed(Brings) == :timeout
      gone(supervisor)
      now(session, %{Brings => :stopped, {Brings, :later} => :running})
    end

    test "one that is removed ends at once", %{context: context, plugins: plugins} do
      session = open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      # A change waits until all of them are there, but the end of the process doesn't.
      :ok = Plugin.stop(plugin(context, Brings))
      gone(supervisor)
      assert_receive {:starting, :hangs, again}
      send(again, :go_on)
      now(session, %{Brings => :running})
    end

    test "a process of the plugin that starts again starts all of it again", context do
      %{context: context, plugins: plugins} = context
      session = open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      Process.exit(plugin(context, Brings), :kill)
      gone(supervisor)
      assert_receive {:starting, :hangs, again}
      send(again, :go_on)
      now(session, %{Brings => :running, {Brings, :later} => :running})
    end

    test "the plugin is stopped if the task that starts it is killed",
         %{context: context, plugins: plugins} do
      session = open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      {task, _timer} = :sys.get_state(plugin(context, Brings)).starting
      Process.exit(task.pid, :kill)
      assert failed(Brings) == :killed
      gone(supervisor)
      now(session, %{Brings => :stopped, {Brings, :later} => :running})
    end

    test "no option gets into the log", %{context: context, plugins: plugins} do
      session = open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      process = plugin(context, Brings)
      # The children are options of the plugin.
      shown = inspect(:sys.get_status(process), limit: :infinity)
      assert shown =~ context.id
      refute shown =~ "Shifu.Held"

      # A stray message changes nothing.
      send(process, "whisper to the plugin")
      send(supervisor, :go_on)
      now(session, %{Brings => :running, {Brings, :later} => :running})
    end
  end

  test "without a limit it takes as long as it takes", context do
    plugin = {Brings, init_timeout: :infinity, children: [{Child, {1, &right/1, waits(self())}}]}
    session = open(context, [plugin])
    assert_receive {:starting, 1, supervisor}
    send(supervisor, :go_on)
    now(session, %{Brings => :running})
  end

  describe "the process of a plugin" do
    # Its tool says which `init` it is from.
    defmodule Tells do
      @moduledoc false
      use Shifu.Plugin

      @impl Shifu.Plugin
      def init(_thread, opts), do: opts[:init].()
    end

    defp counted(test) do
      count = :counters.new(1, [])

      fn ->
        :counters.add(count, 1, 1)
        number = :counters.get(count, 1)
        run = fn _args, _context -> {:ok, number} end
        send(test, {:init, number})
        %{tools: [%Shifu.Tool{name: "which", input_schema: %{}, run: run}]}
      end
    end

    defp notices do
      receive do
        {:shifu, _id, {:notice, notice}} -> [notice | notices()]
        {:shifu, _id, {:entry, _entry}} -> notices()
      after
        0 -> []
      end
    end

    defp which(context, session, id) do
      :ok = push_and_wait(session, {:call, "which", %{}}, id: id)

      await(fn ->
        Enum.find_value(entries(context), &(&1.type == :call_finished and &1.data.value))
      end)
    end

    test "is back after a while, with the tools from before", context do
      started = {Child, {1, &right/1, &runs/1}}
      plugins = [{Tells, init: counted(self())}, {Brings, children: [started]}]
      session = open(context, plugins)
      now(session, %{Brings => :running})
      assert_received {:init, 1}
      before = System.monotonic_time(:millisecond)
      _next = crash_plugin(context, Tells)
      assert System.monotonic_time(:millisecond) - before >= 20

      assert which(context, session, "c1") == 1
      refute_received {:init, _again}
      crash = %PluginCrash{plugin: Tells, callback: nil, reason: {:exit, :killed}}
      assert {:plugin_crashed, crash} in notices()
      assert %{broken: []} = Shifu.status(session)
    end

    test "leaves no other plugin waiting, and nothing is written until it is back", context do
      child = {Child, {1, &right/1, &runs/1}}
      session = open(context, [{Brings, children: [child]}, {Brings, as: :b, children: [child]}])
      now(session, %{Brings => :running, {Brings, :b} => :running})
      other = Names.whereis({:plugin_children, context.id, {Brings, :b}})
      Process.exit(plugin(context, Brings), :kill)
      starting = %{Brings => :starting, {Brings, :b} => :running}

      await(fn ->
        match?(
          %{state: :starting, plugins: plugins} when plugins == starting,
          Shifu.status(session)
        )
      end)

      assert send_and_wait(session, "m1", "hi") == :ok
      now(session, %{Brings => :running, {Brings, :b} => :running})
      assert Names.whereis({:plugin_children, context.id, {Brings, :b}}) == other
    end

    test "that breaks six times in a row is given up, and the line goes on without it", context do
      child = {Child, {1, &right/1, &runs/1}}
      plugins = [{Brings, children: [child]}, {Tells, init: counted(self())}]
      session = open(context, plugins, plugin_restart_delay: 50)
      now(session, %{Brings => :running})
      started = System.monotonic_time(:millisecond)
      for _time <- 1..5, do: crash_plugin_slowly(context, Brings)
      # Each pause is as long as the first. Twice as long each time, it would be 1550.
      assert (System.monotonic_time(:millisecond) - started) in 250..1_400
      assert {:plugin_failed, Brings} not in notices()
      now(session, %{Brings => :running})
      Process.exit(plugin(context, Brings), :kill)

      assert_receive {:shifu, _id, {:notice, {:plugin_failed, Brings}}}
      now(session, %{Brings => :no_processes, Tells => :no_processes})
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert plugin(context, Brings) == nil
      assert Names.whereis({:plugin_children, context.id, Brings}) == nil
      assert [%PluginCrash{plugin: Brings, callback: nil}] = Shifu.status(session).broken
      assert which(context, session, "c1") == 1

      # With other options it is there once more.
      two = Held.name([child, {Child, {2, &right/1, &runs/1}}])
      assert Shifu.update_plugin(session, Brings, children: two) == :ok
      now(session, %{Brings => :running})
      assert length(children(context)) == 2
      await(fn -> match?(%{broken: []}, Shifu.status(session)) end)
    end

    # A pause may be longer than what `await` has patience for by itself.
    defp crash_plugin_slowly(context, id) do
      pid = plugin(context, id)
      Process.exit(pid, :kill)
      await(fn -> plugin(context, id) not in [nil, pid] end, 1_000)
    end

    test "that breaks six times in a row ends the Session if it guards something", context do
      session = open(context, [{Brings, on_crash: :fail_run, children: []}])
      {:ok, ref} = Shifu.monitor_session(context.id)
      _state = rest(context)
      :ok = last_try(context, Brings)
      Process.exit(plugin(context, Brings), :kill)
      failed = {:session_failed, {:plugin_crashed, Brings}}
      assert_receive {:shifu, ^session, {:notice, ^failed}}
      assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}
    end

    test "that has run for a while begins to count anew", context do
      _session = open(context, [{Brings, children: []}])
      _state = rest(context)
      # As if it was back for longer than 15 seconds.
      :sys.replace_state(thread(context), fn thread ->
        put_in(thread.plugins.crashes[Brings], {5, System.monotonic_time(:millisecond) - 15_001})
      end)

      _next = crash_plugin(context, Brings)

      await(fn ->
        match?(%{Brings => {1, _since}}, :sys.get_state(thread(context)).plugins.crashes)
      end)
    end

    test "that breaks while init is asked starts over with that", context do
      test = self()

      init = fn ->
        send(test, {:init, self()})
        receive(do: (:go_on -> %{}))
      end

      opts = [id: context.id, tape: context.storage, plugin_restart_delay: 20]
      opts = [plugins: Held.name([{Tells, init: init}])] ++ opts
      starting = Task.async(fn -> Shifu.start_session(opts) end)
      assert_receive {:init, first}
      Process.exit(plugin(context, Tells), :kill)
      gone(first)
      assert_receive {:init, second}
      send(second, :go_on)
      assert {:ok, _session} = Task.await(starting)
    end

    test "is started again only once it is clear that the line isn't closing", context do
      session = open(context, [{Brings, children: []}])
      _state = rest(context)
      supervisor = Names.whereis({:session, context.id})
      :ok = :sys.suspend(supervisor)
      pid = plugin(context, Brings)
      Process.exit(pid, :kill)
      gone(pid)
      assert %{state: :ready} = Shifu.status(session)
      :ok = :sys.resume(supervisor)
      await(fn -> plugin(context, Brings) not in [nil, pid] end)
    end

    test "comes back once one that is still ending is gone", context do
      session = open(context, [{Brings, children: []}])
      _state = rest(context)
      pid = plugin(context, Brings)
      Process.exit(pid, :kill)
      gone(pid)

      # This one still has the name.
      arg = %{
        session_id: context.id,
        line: "main",
        id: Brings,
        owner: self(),
        hibernate_after: :infinity
      }

      plugins = Names.via({:plugins, context.id})
      {:ok, pid} = DynamicSupervisor.start_child(plugins, {Plugin, arg})

      await(fn ->
        match?(%{Brings => {:starting, _}}, :sys.get_state(thread(context)).plugins.processes)
      end)

      :ok = Plugin.stop(pid)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert plugin(context, Brings) not in [nil, pid]
    end

    # Asks its supervisor whether the line is closing, which doesn't answer yet.
    defp held_back(context) do
      supervisor = Names.whereis({:session, context.id})
      :ok = :sys.suspend(supervisor)
      supervisor
    end

    defp waits_for_turn(context) do
      await(fn ->
        case :sys.get_state(thread(context)).plugins.processes do
          %{Brings => {:waiting, turn}} -> turn
          _starting -> nil
        end
      end)
    end

    defp in_question(context),
      do: await(fn -> :gen_server.reqids_size(:sys.get_state(thread(context)).asked) > 0 end)

    test "may be gone when it is removed", context do
      session = open(context, [{Brings, children: []}, {Brings, as: :b, children: []}])
      _state = rest(context)
      supervisor = held_back(context)
      Process.exit(plugin(context, Brings), :kill)
      in_question(context)
      assert Shifu.remove_plugin(session, Brings) == :ok

      await(fn ->
        match?(%{Brings => {:leaving, _}}, :sys.get_state(thread(context)).plugins.processes)
      end)

      :ok = :sys.resume(supervisor)

      await(fn ->
        Map.keys(:sys.get_state(thread(context)).plugins.processes) == [{Brings, :b}]
      end)

      assert notices() == []
      assert send_and_wait(session, "m1", "hi") == :ok
    end

    @tag :capture_log
    test "is nobody's concern if the supervisor of the line goes before it answers", context do
      _session = open(context, [{Brings, children: []}])
      _state = rest(context)
      supervisor = held_back(context)
      thread = thread(context)
      Process.exit(plugin(context, Brings), :kill)
      in_question(context)

      # It would end with its supervisor, maybe before it hears that nobody answers.
      :sys.replace_state(thread, fn state ->
        true = Process.unlink(supervisor)
        state
      end)

      Process.exit(supervisor, :kill)
      await(fn -> :gen_server.reqids_size(:sys.get_state(thread).asked) == 0 end)
      assert notices() == []
      Process.exit(thread, :kill)
    end

    test "waits for the supervisor of all of them", context do
      session = open(context, [{Brings, children: []}])
      _state = rest(context)
      # So that it can't start again before they are gone.
      plugins = Names.whereis({:plugins, context.id})
      :ok = :sys.suspend(plugins)
      Process.exit(plugin(context, Brings), :kill)
      await(fn -> match?(%{state: :starting}, Shifu.status(session)) end)
      supervisor = held_back(context)
      Process.exit(plugins, :kill)
      gone(plugins)
      # Its turn comes, and there is nobody to start it, so it waits for another one.
      turn = waits_for_turn(context)
      await(fn -> waits_for_turn(context) != turn end)
      assert %{state: :starting} = Shifu.status(session)
      :ok = :sys.resume(supervisor)
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert plugin(context, Brings) != nil
    end

    test "has other processes by the time it is clear that those before gave up", context do
      child = {Child, {1, &right/1, &runs/1}}
      session = open(context, [{Brings, children: [child]}])
      now(session, %{Brings => :running})
      supervisor = held_back(context)
      Process.exit(Names.whereis({:plugin_children, context.id, Brings}), :kill)
      in_question(context)
      two = Held.name([child, {Child, {2, &right/1, &runs/1}}])
      assert Shifu.update_plugin(session, Brings, children: two) == :ok
      await(fn -> match?(%{telling: nil, left: []}, :sys.get_state(thread(context)).plugins) end)
      now(session, %{Brings => :running})
      :ok = :sys.resume(supervisor)
      await(fn -> :gen_server.reqids_size(:sys.get_state(thread(context)).asked) == 0 end)
      now(session, %{Brings => :running})
      assert length(children(context)) == 2
    end

    test "ends while others come and go, which wait for nothing", context do
      session = open(context, [{Shifu.SlowToEnd, test: self()}, {Brings, children: []}])
      assert_receive {:started, slow}
      now(session, %{Shifu.SlowToEnd => :running})
      assert Shifu.remove_plugin(session, Shifu.SlowToEnd) == :ok
      assert_receive {:ending, ^slow}
      assert Shifu.add_plugin(session, {Brings, as: :b, children: []}) == :ok
      assert Shifu.remove_plugin(session, {Brings, :b}) == :ok

      # It comes back once the one before is gone.
      again = Held.name({Shifu.SlowToEnd, test: self()})
      adding = Task.async(fn -> Shifu.add_plugin(session, again) end)
      assert Task.yield(adding, 30) == nil
      send(slow, :end)
      assert Task.await(adding) == :ok
      assert_receive {:started, _next}
    end

    test "doesn't wait for ever for what one that was killed has left", context do
      session = open(context, [{Shifu.SlowToEnd, test: self()}], leftover_timeout: 50)
      assert_receive {:started, slow}
      now(session, %{Shifu.SlowToEnd => :running})
      Process.exit(plugin(context, Shifu.SlowToEnd), :kill)
      assert_receive {:ending, ^slow}
      assert_receive {:started, _next}, 1_000
    end

    test "says nothing of a call whose task ended with the line", context do
      line = {context.id, "closing"}
      start_supervised!({Task.Supervisor, name: Names.via({:workers, line})})
      test = self()

      arg = %{
        session_id: context.id,
        line: "closing",
        id: Brings,
        owner: test,
        hibernate_after: :infinity
      }

      plugin = start_supervised!({Plugin, arg})

      run = fn 1 ->
        send(test, {:runs, self()})
        Process.sleep(:infinity)
      end

      limits = %{timeout: :infinity, max_retries: 1, retry_delay: 0, max_retry_delay: 0}
      :ok = Plugin.run(plugin, Map.merge(limits, %{id: 1, run: run}), {test, :foreground})
      assert_receive {:runs, task}
      Process.exit(task, :kill)

      # There is nobody any more who could say that it isn't closing.
      await(fn ->
        %{executions: %{1 => execution}, asked: asked} = :sys.get_state(plugin)
        execution.state == :in_question and :gen_server.reqids_size(asked) == 0
      end)

      refute_received {:"$gen_cast", _news}
    end

    # As if one of them was gone and that was why.
    test "isn't told either if it is a line that asks", context do
      session = open(context, [{Brings, children: []}])
      now(session, %{Brings => :no_processes})

      :sys.replace_state(thread(context), fn thread ->
        nobody = {:session, {context.id, "nobody"}}
        asked = Closing.ask(thread.asked, nobody, {:lost, :whatever})
        %{thread | asked: asked}
      end)

      await(fn -> :gen_server.reqids_size(:sys.get_state(thread(context)).asked) == 0 end)
      now(session, %{Brings => :no_processes})
    end

    test "is kept out of the log if it breaks", context do
      _session = open(context, [{Brings, key: "whisper to the plugin", children: []}])
      pid = plugin(context, Brings)

      log =
        capture_log(fn ->
          # It takes no calls.
          assert catch_exit(GenServer.call(pid, :unknown))
          await(fn -> plugin(context, Brings) not in [nil, pid] end)
        end)

      assert log =~ "bad call: Shifu.Kernel.Plugin"
      refute log =~ "whisper to the plugin"
    end
  end

  describe "a callback that is asked for" do
    defmodule Asked do
      @moduledoc "Not a real plugin, but its callback is called the same way."

      def answer(function), do: function.()
    end

    # A plugin of a line that isn't there otherwise. The test hears what it tells the line,
    # and says that the line isn't closing.
    setup context do
      line = {context.id, "asked"}
      workers = start_supervised!({Task.Supervisor, name: Names.via({:workers, line})})
      supervisor = {Task.Supervisor, name: Names.via({:session, line})}
      start_supervised!(supervisor, id: :session)

      arg = %{
        session_id: context.id,
        line: "asked",
        id: Asked,
        owner: self(),
        hibernate_after: :infinity
      }

      %{asked: start_supervised!({Plugin, arg}), workers: workers}
    end

    defp job(function, fields \\ %{}) do
      plugin = %PluginConfig{module: Asked, timeout: 5_000}

      check = fn
        :wrong -> {:error, :wrong_answer}
        answer -> {:ok, {:checked, answer}}
      end

      Map.merge(Callback.job(plugin, :answer, [function], check), fields)
    end

    defp ask(plugin, function, fields \\ %{}),
      do: Task.async(fn -> Plugin.ask(plugin, job(function, fields)) end)

    defp crashed(plugin) do
      assert_receive {:"$gen_cast", {:plugin, ^plugin, Asked, {:crashed, crash}}}
      crash
    end

    # Each try says that it runs, and does then what the test says.
    defp tries(test) do
      fn ->
        send(test, {:runs, self()})
        receive(do: (function when is_function(function) -> function.()))
      end
    end

    defp trying do
      assert_receive {:runs, task}
      task
    end

    defp waiting(plugin) do
      await(fn ->
        executions = :sys.get_state(plugin).executions
        executions != %{} and Enum.all?(executions, &match?({_id, %{state: :waiting}}, &1))
      end)
    end

    defp idle?(plugin) do
      %{executions: executions, askers: askers} = :sys.get_state(plugin)
      executions == %{} and askers == %{}
    end

    test "is answered, and has six tries with growing pauses", %{asked: plugin} do
      assert %{max_retries: 5, retry_delay: 200, timeout: 5_000} = job(fn -> 1 end)
      assert Plugin.ask(plugin, job(fn -> 1 end)) == {:ok, {:checked, 1}}
      refute_received {:"$gen_cast", _news}
      assert idle?(plugin)
    end

    test "is asked again if it breaks, and the line hears of each time", %{asked: plugin} do
      asker = ask(plugin, tries(self()), %{retry_delay: 0})
      send(trying(), fn -> raise "oops" end)
      assert %{plugin: Asked, callback: :answer, reason: %{message: "oops"}} = crashed(plugin)
      send(trying(), fn -> :wrong end)
      assert crashed(plugin).reason == :wrong_answer
      Process.exit(trying(), :kill)
      assert crashed(plugin).reason == {:exit, :killed}
      send(trying(), fn -> :fine end)
      assert Task.await(asker) == {:ok, {:checked, :fine}}
      refute_received {:"$gen_cast", _news}
      assert idle?(plugin)
    end

    test "that has failed for the last time is the crash", %{asked: plugin} do
      hangs = fn -> Process.sleep(:infinity) end
      asker = ask(plugin, hangs, %{max_retries: 1, retry_delay: 0, timeout: 20})
      assert %PluginCrash{reason: :timeout} = crashed(plugin)
      assert %PluginCrash{reason: :timeout} = crash = crashed(plugin)
      assert Task.await(asker) == {:crash, crash}
      assert idle?(plugin)
    end

    test "has the line hear of what it shouldn't do", %{asked: plugin} do
      links = fn ->
        spawn_link(fn -> Process.sleep(:infinity) end)
        :linked
      end

      assert Plugin.ask(plugin, job(links)) == {:ok, {:checked, :linked}}

      assert_received {:"$gen_cast",
                       {:plugin, ^plugin, Asked, {:notice, {:left_processes, Asked, :answer}}}}
    end

    test "is tried again at once if the line says so, but no call is", %{asked: plugin} do
      call = %{
        id: {"asked", 1},
        run: fn _try -> {:error, :no, []} end,
        timeout: :infinity,
        max_retries: 1,
        retry_delay: 60_000,
        max_retry_delay: 60_000
      }

      asker = ask(plugin, tries(self()), %{retry_delay: 60_000})
      send(trying(), fn -> raise "oops" end)
      :ok = Plugin.run(plugin, call, {self(), :foreground})
      waiting(plugin)

      :ok = Plugin.retry_now(plugin)
      send(trying(), fn -> :fine end)
      assert Task.await(asker) == {:ok, {:checked, :fine}}
      assert %{{"asked", 1} => %{state: :waiting}} = :sys.get_state(plugin).executions
    end

    test "a transfer leaves the execution running when a former owner is found gone",
         %{asked: plugin} = context do
      owner = start_supervised!({Agent, fn -> nil end}, id: :owner, restart: :temporary)
      test = self()
      id = {"asked", 1}

      run = fn _try ->
        send(test, {:running, self()})
        receive(do: (:go_on -> {:ok, 1, []}))
      end

      call = %{
        id: id,
        run: run,
        timeout: :infinity,
        max_retries: 0,
        retry_delay: 0,
        max_retry_delay: 0
      }

      :ok = Plugin.run(plugin, call, {owner, :foreground})
      assert_receive {:running, task}
      supervisor = Names.whereis({:session, {context.id, "asked"}})
      :ok = :sys.suspend(supervisor)
      Process.exit(owner, :shutdown)
      await(fn -> :gen_server.reqids_size(:sys.get_state(plugin).asked) == 1 end)

      :ok = Plugin.transfer(plugin, id, {test, :background})
      assert %{owners: %{^id => {_monitor, :background}}} = :sys.get_state(plugin)
      :ok = :sys.resume(supervisor)
      await(fn -> :gen_server.reqids_size(:sys.get_state(plugin).asked) == 0 end)
      assert Process.alive?(task)
      send(task, :go_on)
      assert_receive {:"$gen_cast", {:plugin, ^plugin, Asked, {:result, ^id, {:ok, 1, []}}}}
      :ok = Plugin.transfer(plugin, id, {test, :foreground})
      assert %{executions: %{}, owners: %{}} = :sys.get_state(plugin)
    end

    test "ends with whoever asked for it", %{asked: plugin} do
      # While it runs, and while it waits.
      for break? <- [false, true] do
        asker = ask(plugin, tries(self()), %{retry_delay: 60_000})
        task = trying()

        if break? do
          send(task, fn -> raise "oops" end)
          waiting(plugin)
          crashed(plugin)
        end

        _none = Task.shutdown(asker, :brutal_kill)
        gone(task)
        await(fn -> idle?(plugin) end)
        refute_received {:"$gen_cast", _news}
      end
    end

    # As if the supervisor of all tasks was gone, with the one that asks.
    test "blames nobody if whoever asked for it is gone as well", context do
      %{asked: plugin, workers: closing} = context
      asker = ask(plugin, tries(self()))
      task = trying()
      :ok = :sys.suspend(closing)
      Process.exit(task, :kill)
      await(fn -> :gen_server.reqids_size(:sys.get_state(plugin).asked) == 1 end)
      _none = Task.shutdown(asker, :brutal_kill)
      await(fn -> idle?(plugin) end)

      :ok = :sys.resume(closing)
      await(fn -> :gen_server.reqids_size(:sys.get_state(plugin).asked) == 0 end)
      refute_received {:"$gen_cast", _news}
    end

    # Whoever asks is ended with it, but may hear of that later than the callback.
    test "blames nobody while the supervisor of all tasks ends", context do
      %{asked: plugin, workers: workers} = context
      test = self()

      # The supervisor takes as long to end as this one.
      {:ok, slow} =
        Task.Supervisor.start_child(workers, fn ->
          Process.flag(:trap_exit, true)
          send(test, :traps)
          receive(do: (:end -> :ok))
        end)

      assert_receive :traps
      asker = ask(plugin, tries(test))
      task = trying()
      stopping = Task.async(fn -> Supervisor.stop(workers, :shutdown) end)
      gone(task)
      refute_receive {:"$gen_cast", _news}, 50

      _none = Task.shutdown(asker, :brutal_kill)
      await(fn -> idle?(plugin) end)
      send(slow, :end)
      assert Task.await(stopping) == :ok
      refute_received {:"$gen_cast", _news}
    end

    test "ends with the process of the plugin", %{asked: plugin} do
      test = self()

      asker =
        Task.async(fn -> catch_exit(Plugin.ask(plugin, job(tries(test)))) end)

      task = trying()
      :ok = Plugin.stop(plugin)
      assert {:normal, _call} = Task.await(asker)
      gone(task)
    end

    # What `init` does is up to the test, as with the others.
    defp init(fields \\ []),
      do: struct!(%PluginConfig{module: __MODULE__.Tells, opts: [init: tries(self())]}, fields)

    defp brought(plugin, config) do
      assert_receive {:"$gen_cast", {:plugin, ^plugin, Asked, {:init, ^config, result}}}
      result
    end

    test "is asked once if it is init, whatever comes of it", %{asked: plugin} do
      config = init()
      parts = %{private: %{n: 1}}

      for {code, result} <- [
            {fn -> parts end, {:ok, {__MODULE__.Tells, parts}}},
            {fn -> :wrong end, {:crash, :invalid_answer}},
            {fn -> Process.exit(self(), :kill) end, {:crash, {:exit, :killed}}}
          ] do
        :ok = Plugin.ask_init(plugin, config)
        task = trying()
        # It is at it already.
        :ok = Plugin.ask_init(plugin, config)
        send(task, code)

        case brought(plugin, config) do
          {:crash, crash} ->
            assert %PluginCrash{plugin: __MODULE__.Tells, callback: :init} = crash
            assert {:crash, crash.reason} == result

          answer ->
            assert answer == result
        end

        assert idle?(plugin)
        refute_received {:"$gen_cast", _news}
        refute_received {:runs, _another}
      end
    end

    test "has the time for init if it is that, and ends with the process", %{asked: plugin} do
      config = init(init_timeout: 20)
      :ok = Plugin.ask_init(plugin, config)
      task = trying()
      assert {:crash, %PluginCrash{callback: :init, reason: :timeout}} = brought(plugin, config)
      gone(task)

      # The time for the other callbacks doesn't count.
      :ok = Plugin.ask_init(plugin, init(timeout: 1))
      task = trying()
      refute_receive {:"$gen_cast", _news}, 30
      :ok = Plugin.stop(plugin)
      gone(task)
    end
  end
end
