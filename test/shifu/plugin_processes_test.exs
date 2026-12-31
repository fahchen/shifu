defmodule Shifu.PluginProcessesTest do
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Kernel.Names
  alias Shifu.Starting

  defmodule Finisher do
    use Shifu.Plugin

    def propose(%{run: nil}), do: :pass
    def propose(_session), do: {:ok, [run_finished()]}
  end

  defmodule Echo do
    use Shifu.Plugin

    def init(_thread, _opts), do: %{children: [{Elixir.Agent, fn -> nil end}]}
  end

  defp quiet, do: fn -> Agent.start_link(fn -> nil end) end

  # Besides those of the test there is the one that `start/2` adds.
  defp same?(some, plugins), do: Map.take(plugins, Map.keys(some)) == some

  defp now(session, some),
    do: await(fn -> same?(some, Shifu.status(session).plugins) end)

  describe "a process that takes long to end" do
    defp slow(context) do
      session = start(context, plugins: [{Shifu.SlowToEnd, test: self()}])
      assert_receive {:started, old}
      %{session: session, old: old}
    end

    defp end_it(old, part, context) do
      pid = Names.whereis({part, context.id})
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
      assert_receive {:ending, ^old}
    end

    test "is waited for by the manager of a new supervisor of plugins", context do
      %{session: session, old: old} = slow(context)
      end_it(old, :plugins, context)

      await(fn -> match?(%{state: :starting}, Shifu.status(session)) end)
      manager = Names.whereis({:plugin_manager, context.id})
      await(fn -> :sys.get_state(manager).awaited != nil end)
      refute_received {:started, _new}

      send(old, :end)
      assert_receive {:started, new}
      assert new != old
      now(session, %{Shifu.SlowToEnd => :running})
      assert Names.whereis({:plugin_manager, context.id}) == manager
    end

    test "is waited for before the line is started again", context do
      %{session: session, old: old} = slow(context)
      supervisor = Names.whereis({:session, context.id})
      end_it(old, :branch_supervisor, context)
      refute_received {:started, _new}

      send(old, :end)
      assert_receive {:started, _new}
      now(session, %{Shifu.SlowToEnd => :running})
      assert Names.whereis({:session, context.id}) == supervisor
    end

    # Takes the 5 seconds that are waited.
    test "holds up the line only for so long", context do
      %{session: session, old: old} = slow(context)
      supervisor = Names.whereis({:session, context.id})
      plugins = Names.whereis({:plugins, context.id})
      monitor = Process.monitor(plugins)
      end_it(old, :branch_supervisor, context)
      assert_receive {:DOWN, ^monitor, :process, ^plugins, :killed}, 6_000

      send(old, :end)
      assert_receive {:started, _new}
      now(session, %{Shifu.SlowToEnd => :running})
      assert Names.whereis({:session, context.id}) == supervisor
    end
  end

  test "each plugin is listed, and one that doesn't start holds up nothing", context do
    test = self()

    first = fn ->
      {:ok, pid} = Agent.start_link(fn -> nil end)
      send(test, {:first, pid})
      {:ok, pid}
    end

    plugins = [Finisher, Echo, {Starting, fun: [first, Starting.waits(self())]}]

    {:ok, session} =
      Shifu.start_session(
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name(plugins)
      )

    assert_receive {:starting, one}
    assert %{state: :starting, plugins: during} = Shifu.status(session)
    assert %{Finisher => :no_processes, Echo => :running, Starting => :starting} = during
    assert Shifu.subscribe(session) == :ok
    assert_received {:first, first}
    monitor = Process.monitor(first)

    send(one, {:fail, :no_network})

    assert_receive {:shifu, _id, {:notice, {:plugin_processes_failed, Starting, :no_network}}}
    # Not one of them is left.
    assert_receive {:DOWN, ^monitor, :process, ^first, _reason}
    assert Names.whereis({:plugin, context.id, Starting}) == nil

    stopped = %{Finisher => :no_processes, Echo => :running, Starting => :stopped}
    # The notice may come before the Tape is read.
    await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
    assert %{state: :ready, plugins: ^stopped} = Shifu.status(session)
    assert send_and_wait(session, "m1", "hi") == :ok
    await(fn -> types(context) == [:input_received, :run_finished] end)

    # The next agent knows as well.
    crash(context)
    now(session, stopped)
  end

  test "are told to subscribers once they are there", context do
    plugins = [{Starting, fun: Starting.waits(self())}, Echo]

    {:ok, session} =
      Shifu.start_session(
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name(plugins)
      )

    assert_receive {:starting, one}
    assert Shifu.subscribe(session) == :ok
    send(one, :go_on)
    assert_receive {:shifu, _id, {:notice, {:plugin_processes_started, Starting}}}
    assert_receive {:shifu, _id, {:notice, {:plugin_processes_started, Echo}}}
  end

  test "that crash over and over only stop their plugin", context do
    session = start(context, plugins: [Echo, {Echo, as: :docs}])
    assert Shifu.subscribe(session) == :ok
    supervisor = Names.whereis({:plugin, context.id, Echo})
    monitor = Process.monitor(supervisor)

    for _time <- 1..4 do
      [{_id, child, _type, _modules}] = Supervisor.which_children(supervisor)
      Process.exit(child, :kill)
      await(fn -> child_of(supervisor) != child end)
    end

    assert_receive {:DOWN, ^monitor, :process, ^supervisor, _reason}
    assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, Echo}}}
    now(session, %{Echo => :stopped, {Echo, :docs} => :running})
    assert send_and_wait(session, "m1", "hi") == :ok
    refute_received {:shifu, _id, {:notice, _notice}}

    # The next agent is told that they started, and finds out.
    crash(context)
    now(session, %{Echo => :stopped, {Echo, :docs} => :running})
  end

  defp child_of(supervisor) do
    case Supervisor.which_children(supervisor) do
      [{_id, child, _type, _modules}] -> child
    end
  catch
    :exit, _gone -> nil
  end

  test "that give up while others still start are stopped", context do
    plugins = [{Starting, fun: quiet()}, {Starting, as: :slow, fun: Starting.waits(self())}]

    {:ok, session} =
      Shifu.start_session(
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name(plugins)
      )

    assert_receive {:starting, one}
    supervisor = Names.whereis({:plugin, context.id, Starting})
    Process.exit(supervisor, :kill)
    now(session, %{Starting => :stopped})
    send(one, :go_on)
    now(session, %{{Starting, :slow} => :running})
  end

  test "fail if their supervisor gives up while they start", context do
    test = self()

    # The second one takes the supervisor of both with it.
    breaks = fn ->
      Process.exit(self(), :kill)
      send(test, :never)
    end

    log =
      capture_log(fn ->
        session = start(context, plugins: [{Starting, fun: [quiet(), breaks]}])
        now(session, %{Starting => :stopped})
        assert %{state: :ready} = Shifu.status(session)
      end)

    assert log =~ "plugin_processes_failed"
  end

  test "don't take the process of another Session for their own", context do
    pid = start_supervised!({Agent, fn -> nil end})
    taken = fn -> {:error, {:already_started, pid}} end
    session = start(context, plugins: [{Starting, fun: taken}])
    now(session, %{Starting => :stopped})
    assert Process.alive?(pid)
  end

  test "that don't start say why, but no options", context do
    # No clause takes that, and the stacktrace shows the arguments.
    wrong = fn -> :lists.nth(0, ["whisper of a child"]) end

    log =
      capture_log(fn ->
        session = start(context, plugins: [{Starting, fun: wrong}])
        now(session, %{Starting => :stopped})
      end)

    assert log =~ "plugin_processes_failed"
    assert log =~ ":function_clause"
    refute log =~ "whisper of a child"
  end

  test "are ended and started anew by a manager that starts again", context do
    session = start(context, plugins: [Echo])
    before = Names.whereis({:plugin, context.id, Echo})
    Process.exit(Names.whereis({:plugin_manager, context.id}), :kill)

    await(fn -> Names.whereis({:plugin, context.id, Echo}) not in [nil, before] end)
    refute Process.alive?(before)
    now(session, %{Echo => :running})
  end

  test "are kept out of the log if the manager breaks", context do
    start(context, plugins: [{Echo, key: "whisper to the manager"}])
    manager = Names.whereis({:plugin_manager, context.id})
    monitor = Process.monitor(manager)

    log =
      capture_log(fn ->
        # It takes no calls.
        assert catch_exit(GenServer.call(manager, :unknown))
        assert_receive {:DOWN, ^monitor, :process, ^manager, _reason}
        await(fn -> Names.whereis({:plugin_manager, context.id}) end)
      end)

    assert log =~ "Shifu.Kernel.PluginManager"
    refute log =~ "whisper to the manager"
  end

  test "are looked at in the log without the options", context do
    start(context, plugins: [{Echo, key: "secret option"}])
    manager = Names.whereis({:plugin_manager, context.id})
    assert inspect(:sys.get_status(manager), limit: :infinity) =~ context.id
    refute inspect(:sys.get_status(manager), limit: :infinity) =~ "secret"
  end
end
