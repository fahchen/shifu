defmodule Shifu.PluginStarterTest do
  @moduledoc "Each plugin has its processes started, whatever its child specs and they do."

  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginStarter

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
    def init(_agent, opts), do: %{children: opts[:children]}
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
  defp open(context, plugins) do
    opts = [id: context.id, tape: context.storage, plugins: Held.name(plugins)]
    {:ok, agent} = Shifu.start_session(opts)
    :ok = Shifu.subscribe(agent)
    agent
  end

  defp now(agent, plugins) do
    await(fn -> Map.take(Shifu.status(agent).plugins, Map.keys(plugins)) == plugins end)
  end

  defp failed(plugin) do
    assert_receive {:shifu, _id, {:notice, {:plugin_processes_failed, ^plugin, reason}}}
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
          "without a start": [%{id: 1}],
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
            agent = open(context, plugins)
            now(agent, %{Brings => :stopped, {Brings, :right} => :no_processes})
            await(fn -> match?(%{state: :ready}, Shifu.status(agent)) end)
            assert send_and_wait(agent, "m1", "hi") == :ok
          end)

        # Nobody may have subscribed yet when it is told.
        assert log =~ "#{context.id}: {:plugin_processes_failed, #{inspect(Brings)}, "
      end
    end

    test "that raises, and what was there before it", context do
      test = self()

      breaks = fn _id ->
        [{_id, first, _type, _modules}] =
          Supervisor.which_children(Names.whereis({:plugin, context.id, Brings}))

        send(test, {:first, first})
        :lists.nth(0, ["whisper of a child spec"])
      end

      log =
        capture_log(fn ->
          # The specs of all are asked for before any is started, so this is a change.
          agent = open(context, [{Brings, children: [{Child, {1, &right/1, &runs/1}}]}])
          now(agent, %{Brings => :running})
          children = [{Child, {1, &right/1, &runs/1}}, {Child, {2, breaks, &runs/1}}]
          assert Shifu.update_plugin(agent, Brings, children: Held.name(children)) == :ok
          assert_receive {:first, first}
          assert {:function_clause, _stacktrace} = failed(Brings)
          gone(first)
          now(agent, %{Brings => :stopped})
        end)

      refute log =~ "whisper of a child spec"
    end
  end

  test "a change ends what isn't as it was before it asks for the new child spec", context do
    test = self()

    told = fn id ->
      supervisor = Names.whereis({:plugin, context.id, Brings})
      there = for {id, _pid, _type, _modules} <- Supervisor.which_children(supervisor), do: id
      send(test, {:spec, id, Enum.sort(there)})
    end

    child = fn id, spec -> {Child, {id, spec, &runs/1}} end
    agent = open(context, [{Brings, children: [child.(1, &right/1), child.(2, &right/1)]}])
    now(agent, %{Brings => :running})
    [first] = for {1, pid, _type, _modules} <- children(context), do: pid

    changed = Held.name([child.(1, &right/1), child.(2, told)])
    assert Shifu.update_plugin(agent, Brings, children: changed) == :ok
    assert_receive {:spec, 2, [1]}
    await(fn -> length(children(context)) == 2 end)
    assert {1, first, :worker, [Kernel]} in children(context)

    # It can be brought back after a wrong one.
    assert Shifu.update_plugin(agent, Brings, children: [:no_module]) == :ok
    now(agent, %{Brings => :stopped})
    assert Shifu.update_plugin(agent, Brings, children: changed) == :ok
    now(agent, %{Brings => :running})
    assert_receive {:spec, 2, []}
  end

  defp children(context),
    do: Supervisor.which_children(Names.whereis({:plugin, context.id, Brings}))

  test "what a supervisor that gave up had is started again as a whole", context do
    children = [{Child, {1, &right/1, &runs/1}}]
    agent = open(context, [{Brings, children: children}])
    now(agent, %{Brings => :running})
    Process.exit(Names.whereis({:plugin, context.id, Brings}), :kill)
    now(agent, %{Brings => :stopped})

    more = Held.name([{Child, {2, &right/1, &runs/1}} | children])
    assert Shifu.update_plugin(agent, Brings, children: more) == :ok
    now(agent, %{Brings => :running})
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
      [{_id, _starter, _type, _modules}] = starters(context)
      monitor = Process.monitor(supervisor)
      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      assert Task.await(closing, 1_000) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^supervisor, :killed}
    end

    test "the plugin is stopped once its time is over, and the next one's turn comes",
         %{context: context, plugins: plugins} do
      agent = open(context, plugins.(init_timeout: 300))
      assert_receive {:starting, :hangs, supervisor}
      assert failed(Brings) == :timeout
      gone(supervisor)
      now(agent, %{Brings => :stopped, {Brings, :later} => :running})
    end

    test "a manager that starts again starts all of it again", context do
      %{context: context, plugins: plugins} = context
      agent = open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      Process.exit(Names.whereis({:plugin_manager, context.id}), :kill)
      gone(supervisor)
      assert_receive {:starting, :hangs, again}
      send(again, :go_on)
      now(agent, %{Brings => :running, {Brings, :later} => :running})
    end

    test "the plugin is stopped if its starter is killed", %{context: context, plugins: plugins} do
      agent = open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      [{_id, starter, _type, _modules}] = starters(context)
      # Whoever kills it kills the other one as well: nobody is left to do it.
      Process.exit(starter, :kill)
      Process.exit(supervisor, :kill)
      assert failed(Brings) == :killed
      now(agent, %{Brings => :stopped, {Brings, :later} => :running})
    end

    test "no option gets into the log", %{context: context, plugins: plugins} do
      agent = open(context, plugins.([]))
      assert_receive {:starting, :hangs, supervisor}
      [{_id, starter, _type, _modules}] = starters(context)
      # The children are options of the plugin.
      refute inspect(:sys.get_status(starter), limit: :infinity) =~ "Shifu.Held"

      # A stray message changes nothing.
      send(starter, "whisper to the starter")
      send(supervisor, :go_on)
      now(agent, %{Brings => :running, {Brings, :later} => :running})
    end
  end

  defp starters(context) do
    for {{PluginStarter, _ref}, _pid, _type, _modules} = child <-
          Supervisor.which_children(Names.whereis({:plugins, context.id})),
        do: child
  end

  test "without a limit it takes as long as it takes", context do
    plugin = {Brings, init_timeout: :infinity, children: [{Child, {1, &right/1, waits(self())}}]}
    agent = open(context, [plugin])
    assert_receive {:starting, 1, supervisor}
    send(supervisor, :go_on)
    now(agent, %{Brings => :running})
  end
end
