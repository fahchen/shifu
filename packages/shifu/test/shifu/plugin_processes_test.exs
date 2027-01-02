defmodule Shifu.PluginProcessesTest do
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog

  alias Shifu.Kernel.Names
  alias Shifu.Starting

  defmodule Passes do
    use Shifu.Plugin

    def propose(_session), do: :pass
  end

  defmodule Echo do
    use Shifu.Plugin

    def init(_thread, _opts), do: %{children: [{Elixir.Agent, fn -> nil end}]}
  end

  defp quiet, do: fn -> Agent.start_link(fn -> nil end) end

  # Besides those of the test there is the one that `start/2` adds.
  defp same?(some, plugins), do: Map.take(plugins, Map.keys(some)) == some

  defp kill_thread(context) do
    old = thread(context)
    Process.exit(old, :kill)
    await(fn -> thread(context) not in [nil, old] end)
  end

  defp now(session, some),
    do:
      await(fn ->
        with(%{plugins: all} <- Shifu.status(session), do: same?(some, all)) == true
      end)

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

    test "is waited for under a new supervisor of plugins", context do
      %{session: session, old: old} = slow(context)
      end_it(old, :plugins, context)

      # The next supervisor is there, and no process of the plugin until this one is gone.
      await(fn -> Names.whereis({:plugins, context.id}) end)
      await(fn -> match?(%{state: :starting}, Shifu.status(session)) end)
      refute_received {:started, _new}

      send(old, :end)
      assert_receive {:started, new}
      assert new != old
      now(session, %{Shifu.SlowToEnd => :running})
    end

    # Killed, the supervisor of the Session leaves the others behind.
    defp opened_again(old, context) do
      left = Names.whereis({:plugins, context.id})
      end_it(old, :session, context)
      monitored_by = monitored_by(left)
      opts = [plugins: [{Shifu.SlowToEnd, test: self()}]]
      opening = Task.async(fn -> start_again(context, opts) end)
      await(fn -> monitored_by(left) -- monitored_by != [] end)
      opening
    end

    defp monitored_by(pid), do: pid |> Process.info(:monitored_by) |> elem(1)

    test "holds up no other Session", context do
      %{session: session, old: old} = slow(context)
      opening = opened_again(old, context)
      other = "#{context.id}, another"
      on_exit(fn -> Shifu.close_session(other) end)
      opts = [id: other, tape: context.storage, plugins: [Echo]]
      starting = Task.async(fn -> Shifu.start_session(opts) end)
      assert {:ok, {:ok, _other}} = Task.yield(starting, 1_000)
      assert Task.yield(opening, 0) == nil

      send(old, :end)
      assert Task.await(opening) == session
    end

    test "is waited for before the Session is opened again", context do
      %{session: session, old: old} = slow(context)
      opening = opened_again(old, context)
      assert Task.yield(opening, 30) == nil
      refute_received {:started, _new}

      send(old, :end)
      assert Task.await(opening) == session
      assert_receive {:started, _new}
      now(session, %{Shifu.SlowToEnd => :running})
    end

    test "holds up the Session only for so long", context do
      %{session: session, old: old} = slow(context)
      monitor = Process.monitor(Names.whereis({:plugins, context.id}))
      end_it(old, :session, context)
      opts = [plugins: [{Shifu.SlowToEnd, test: self()}], leftover_timeout: 50]
      opening = Task.async(fn -> start_again(context, opts) end)
      assert_receive {:DOWN, ^monitor, :process, _plugins, :killed}, 1_000

      send(old, :end)
      assert Task.await(opening) == session
      assert_receive {:started, _new}
      now(session, %{Shifu.SlowToEnd => :running})
    end
  end

  test "each plugin is listed, and one that doesn't start holds up nothing", context do
    test = self()

    first = fn ->
      {:ok, pid} = Agent.start_link(fn -> nil end)
      send(test, {:first, pid})
      {:ok, pid}
    end

    plugins = [Passes, Echo, {Starting, fun: [first, Starting.waits(self())]}]

    {:ok, session} =
      Shifu.start_session(
        id: context.id,
        tape: context.storage,
        plugins: Shifu.Held.name(plugins)
      )

    assert_receive {:starting, one}
    assert %{state: :starting, plugins: during} = Shifu.status(session)
    assert %{Passes => :no_processes, Echo => :running, Starting => :starting} = during
    assert Shifu.subscribe(session) == :ok
    assert_received {:first, first}
    monitor = Process.monitor(first)

    send(one, {:fail, :no_network})

    assert_receive {:shifu, _id, {:notice, {:plugin_processes_failed, Starting, :no_network}}}
    # Not one of them is left.
    assert_receive {:DOWN, ^monitor, :process, ^first, _reason}
    assert Names.whereis({:plugin_children, context.id, Starting}) == nil

    stopped = %{Passes => :no_processes, Echo => :running, Starting => :stopped}
    # The notice may come before the Tape is read.
    await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
    assert %{state: :ready, plugins: ^stopped} = Shifu.status(session)
    assert send_and_wait(session, "m1", "hi") == :ok
    await(fn -> types(context) == [:run_started, :input_received, :run_finished] end)

    # The next thread tries again.
    kill_thread(context)
    assert_receive {:starting, one}
    send(one, {:fail, :no_network})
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

  test "that start are no warning in the log", context do
    plugins = [{Starting, fun: Starting.waits(self())}]

    log =
      capture_log([format: "[$level] $message\n"], fn ->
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
      end)

    started = "shifu Session #{context.id}: {:plugin_processes_started, #{inspect(Starting)}}"
    assert log =~ "[debug] #{started}"
    refute log =~ "[warning] #{started}"
  end

  test "that crash over and over only stop their plugin", context do
    session = start(context, run: :stays_open, plugins: [Echo, {Echo, as: :docs}])
    assert Shifu.subscribe(session) == :ok
    supervisor = Names.whereis({:plugin_children, context.id, Echo})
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

    # The next thread tries again.
    crash(context)
    now(session, %{Echo => :running, {Echo, :docs} => :running})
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
    supervisor = Names.whereis({:plugin_children, context.id, Starting})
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

    assert log =~ "#{context.id}: {:plugin_processes_failed, #{inspect(Starting)}, "
  end

  test "don't take the process of another Session for their own", context do
    pid = start_supervised!({Agent, fn -> nil end})
    taken = fn -> {:error, {:already_started, pid}} end
    session = start(context, plugins: [{Starting, fun: taken}])
    now(session, %{Starting => :stopped})
    assert Process.alive?(pid)
  end

  test "that don't start with an exception show only its message", context do
    start = fn -> {:error, %Shifu.Whisper{seen: "whisper of a child"}} end

    log =
      capture_log(fn ->
        session = start(context, plugins: [{Starting, fun: start}])
        now(session, %{Starting => :stopped})
      end)

    assert log =~ "#{inspect(Starting)}, ** (Shifu.Whisper) it broke}"
    refute log =~ "whisper of a child"
  end

  test "that don't start with data that looks like a stacktrace are only told", context do
    start = fn -> {:error, {:rows, [{:user, "whisper of a child", 1, "x"}]}} end

    log =
      capture_log(fn ->
        session = start(context, plugins: [{Starting, fun: start}])
        thread = thread(context)
        now(session, %{Starting => :stopped})
        assert send_and_wait(session, "m1", "hi") == :ok
        assert thread(context) == thread
      end)

    assert log =~ "#{inspect(Starting)}, {:rows, ...}}"
    refute log =~ "whisper of a child"
  end

  test "that don't start say why, but no options", context do
    # No clause takes that, and the stacktrace shows the arguments.
    wrong = fn -> :lists.nth(0, ["whisper of a child"]) end

    log =
      capture_log(fn ->
        session = start(context, plugins: [{Starting, fun: wrong}])
        now(session, %{Starting => :stopped})
      end)

    assert log =~ "#{context.id}: {:plugin_processes_failed, #{inspect(Starting)}, "
    assert log =~ "** (FunctionClauseError)"
    assert log =~ ":lists.nth/2\n"
    refute log =~ "whisper of a child"
  end

  test "end with the thread, and the next one starts them", context do
    plugins = [Echo, {Starting, fun: fn -> {:error, :no_network} end}, Passes]
    states = %{Echo => :running, Starting => :stopped, Passes => :no_processes}
    session = start(context, plugins: plugins)
    now(session, states)
    process = plugin(context, Echo)
    children = Names.whereis({:plugin_children, context.id, Echo})
    ended = for pid <- [process, children, child_of(children)], do: Process.monitor(pid)

    crash(context)
    for monitor <- ended, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason})
    now(session, states)
    assert plugin(context, Echo) not in [nil, process]
    assert Names.whereis({:plugin_children, context.id, Echo}) not in [nil, children]
    assert send_and_wait(session, "m1", "hi") == :ok
  end

  test "end with the thread also while they start", context do
    options = [
      id: context.id,
      tape: context.storage,
      plugins: Shifu.Held.name([{Starting, fun: Starting.waits(self())}, Echo])
    ]

    {:ok, session} = Shifu.start_session(options)
    assert_receive {:starting, one}
    monitor = Process.monitor(one)
    kill_thread(context)
    assert_receive {:DOWN, ^monitor, :process, ^one, _reason}
    assert_receive {:starting, two}
    send(two, :go_on)
    now(session, %{Starting => :running, Echo => :running})
    refute_received {:starting, _another}
  end

  test "are waited for by a call that comes while they are gone", context do
    test = self()
    run = fn _args, _context -> {:ok, send(test, :ran)} end
    session = start(context, toolbox: %{"note" => [run: run]})
    _state = rest(context)
    # Until this one answers, the line doesn't know whether the plugin broke, and asks for
    # no other process.
    supervisor = Names.whereis({:session, context.id})
    :ok = :sys.suspend(supervisor)
    Process.exit(plugin(context, Shifu.Toolbox), :kill)
    await(fn -> plugin(context, Shifu.Toolbox) == nil end)

    :ok = push_and_wait(session, {:call, "note", %{}}, id: "c1")
    # By then the line has tried to start it.
    %{runtime: runtime} = rest(context)
    assert [%{status: :requested}] = Map.values(runtime.calls.open)
    refute_received :ran

    :ok = :sys.resume(supervisor)
    assert_receive :ran
    await(fn -> rest(context).runtime.calls.open == %{} end)
    refute_received :ran
  end

  test "that nobody is there for any more end when the next thread looks", context do
    session = start(context, plugins: [Echo])
    # Killed with the thread, so nobody sees to it.
    supervisor = Names.whereis({:session, context.id})
    children = Names.whereis({:plugin_children, context.id, Echo})
    monitor = Process.monitor(children)
    :ok = :sys.suspend(supervisor)
    for pid <- [thread(context), plugin(context, Echo)], do: Process.exit(pid, :kill)
    :ok = :sys.resume(supervisor)

    assert_receive {:DOWN, ^monitor, :process, ^children, _reason}
    now(session, %{Echo => :running})
    assert Names.whereis({:plugin_children, context.id, Echo}) != children
  end
end
