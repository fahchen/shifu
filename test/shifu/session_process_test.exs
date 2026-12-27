defmodule Shifu.SessionProcessTest do
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog
  import Shifu.Plugin, only: [custom: 2, custom: 3]

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.Subscribers
  alias Shifu.Kernel.Turns
  alias Shifu.PluginCrash
  alias Shifu.Tape

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  defmodule Third do
    use Shifu.Scripted
  end

  # Finishes the Run as soon as it opens.
  defmodule Finisher do
    use Shifu.Plugin

    def propose(%{run: nil}), do: :pass
    def propose(_session), do: {:ok, [run_finished()]}
  end

  defmodule Echo do
    use Shifu.Plugin

    def init(agent, opts),
      do: %{children: [{Elixir.Agent, fn -> {agent, opts} end}]}
  end

  # Brings a process that starts with the function in its options, or one for each.
  defmodule Starting do
    use Shifu.Plugin

    def init(_agent, opts) do
      funs = opts[:fun] |> List.wrap() |> Enum.with_index()
      %{children: for({fun, id} <- funs, do: %{id: id, start: {Kernel, :apply, [fun, []]}})}
    end
  end

  defmodule NoStart do
    use Shifu.Plugin

    def init(_agent, _opts), do: raise("no processes today")
  end

  describe "starting" do
    test "needs a valid configuration", context do
      assert {:error, {:no_callbacks, Tape}} =
               Shifu.start_session(id: context.id, tape: context.storage, plugins: [Tape])

      assert {:error, %PluginCrash{plugin: NoStart, callback: :init}} =
               Shifu.start_session(id: context.id, tape: context.storage, plugins: [NoStart])
    end

    test "warns if no plugin ever proposes anything", context do
      warning = "Session #{context.id} has a propose/1"
      assert capture_log(fn -> start(context) end) =~ warning
      other = %{context | id: context.id <> " 2"}
      on_exit(fn -> Shifu.close_session(other.id) end)
      refute capture_log(fn -> start(other, plugins: [Finisher]) end) =~ "2 has a propose/1"
    end

    test "a Session that is running already is an error", context do
      agent = start(context)
      assert agent == Shifu.agent(context.id)

      assert {:error, {:already_started, _pid}} =
               Shifu.start_session(id: context.id, tape: context.storage)
    end

    test "under a supervisor of the application", context do
      start_supervised!({Shifu, id: context.id, tape: context.storage})
      # Not started by that, so not closed by it.
      assert Shifu.close_session(context.id) == {:error, :not_found}
      assert Shifu.send_input(Shifu.agent(context.id), "m1", "hi") == :ok
      stop_supervised!({Shifu, context.id})
      assert Shifu.close_session(context.id) == {:error, :not_found}
    end

    test "again by the supervisor of the application, once it is given up", context do
      start_supervised!({Shifu, id: context.id, tape: context.storage})
      agent = Shifu.agent(context.id)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      session = Names.whereis({:session, context.id})
      monitor = Process.monitor(session)

      # What happens when its processes crash too often.
      Supervisor.stop(session, :shutdown)
      assert_receive {:DOWN, ^monitor, :process, ^session, :shutdown}

      await(fn -> match?(%{state: :ready, position: 1}, Shifu.status(agent)) end)
      assert Names.whereis({:session, context.id}) not in [nil, session]
      assert Shifu.send_input(agent, "m2", "hi") == :ok
    end

    test "again goes on where the Tape ends", context do
      agent = start(context)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.close_session(context.id) == :ok

      assert {:error, {:no_reply, _reason}} = Shifu.send_input(agent, "m2", "hi")

      assert %{state: :ready, position: 1, run: %{started_at: 1}} = Shifu.status(start(context))
    end
  end

  describe "a Session that takes long" do
    test "to end holds up others who start or close the same, also while it starts", context do
      plugins = [{Starting, fun: slow(self())}, Finisher]
      options = [id: context.id, tape: context.storage, plugins: plugins]
      assert {:ok, agent} = Shifu.start_session(options)
      assert_receive {:starting, one}
      assert {:error, {:already_started, _pid}} = Shifu.start_session(options)

      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      await(fn -> pid(context) == nil or Names.whereis({:plugins, context.id}) == nil end)
      second = Task.async(fn -> Shifu.start_session(options) end)
      waits(context, 1)
      other_comes_and_goes(context)

      send(one, :go_on)
      assert Task.await(closing) == :ok
      assert Task.await(second) == {:ok, agent}
      assert_receive {:starting, two}
      send(two, :go_on)
      await(fn -> match?(%{plugins: %{Starting => :running}}, Shifu.status(agent)) end)
    end

    test "to end holds up no other, and one that is started again waits for it", context do
      {session, tool} = start_stubborn(context)
      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      # Its supervisor has begun to end it.
      await(fn -> pid(context) == nil end)
      other_comes_and_goes(context)
      assert Process.alive?(session)

      options = [id: context.id, tape: context.storage, plugins: [Finisher]]
      starting = Task.async(fn -> Shifu.start_session(options) end)
      waits(context, 1)
      Process.exit(tool, :kill)
      assert Task.await(closing) == :ok
      refute Process.alive?(session)

      assert {:ok, agent} = Task.await(starting)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.close_session(context.id) == :ok
      assert Shifu.close_session(context.id) == {:error, :not_found}
    end

    test "to end may break meanwhile", context do
      {session, tool} = start_stubborn(context)
      closing = Task.async(fn -> Shifu.close_session(context.id) end)
      await(fn -> pid(context) == nil end)

      Process.exit(session, :kill)
      assert Task.await(closing) == :ok
      Process.exit(tool, :kill)
    end

    defp slow(test) do
      fn ->
        send(test, {:starting, self()})

        receive do
          :go_on -> Elixir.Agent.start_link(fn -> nil end)
          {:fail, reason} -> {:error, reason}
        end
      end
    end

    defp other_comes_and_goes(context) do
      other = %{context | id: context.id <> " 2"}
      start(other, plugins: [Finisher])
      assert Shifu.close_session(other.id) == :ok
    end

    # Until that many starts and closes of this Session wait for the one that runs.
    defp waits(context, many) do
      await(fn ->
        queue = :sys.get_state(Turns).waiting[context.id]
        queue && :queue.len(queue) == many
      end)
    end

    # With a tool that doesn't end when it is asked to.
    defp start_stubborn(context) do
      test = self()

      run = fn _args, _context ->
        Process.flag(:trap_exit, true)
        send(test, {:running, self()})
        receive(do: (:never -> :ok))
      end

      once = fn session ->
        if session.position == 0, do: {:ok, [Shifu.Plugin.call("wait", %{})]}, else: :pass
      end

      init = fn _agent -> %{tools: [%Shifu.Tool{name: "wait", run: run, internal: true}]} end
      start(context, plugins: [{First, init: init, propose: once}])
      assert_receive {:running, tool}
      {Names.whereis({:session, context.id}), tool}
    end
  end

  describe "a plugin with processes" do
    test "has its tools run and is asked only once all of them are there", context do
      test = self()

      tool = %Shifu.Tool{
        name: "look",
        internal: true,
        run: fn _args, _context ->
          {:ok, is_pid(Names.whereis({:plugin, context.id, Starting}))}
        end
      }

      once = fn session ->
        send(test, {:asked, session.position})
        if session.position == 1, do: {:ok, [Shifu.Plugin.call("look", %{})]}, else: :pass
      end

      init = fn _agent -> %{tools: [tool]} end

      agent =
        start(context, plugins: [{First, init: init, propose: once}, {Starting, fun: slow(test)}])

      assert_receive {:starting, one}
      # A process may send something while it starts. That is written.
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      # The next agent has to wait as well.
      crash(context)
      assert %{position: 1} = rest(context).runtime.kernel.session
      refute_received {:asked, _position}

      send(one, :go_on)
      await(fn -> length(types(context)) == 3 end)

      assert %Entry{type: :call_finished, data: %{outcome: :ok, value: true}} =
               List.last(entries(context))

      # From then on an agent doesn't wait when it restarts.
      assert_receive {:asked, 3}
      crash(context)
      assert_receive {:asked, 3}
    end

    test "has a Run stopped before all of them are there", context do
      agent = start(context, plugins: [Echo])
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.close_session(context.id) == :ok

      start(context, plugins: [Echo, {Starting, fun: slow(self())}])
      assert_receive {:starting, one}
      assert Shifu.stop(agent, "s1", :run) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
      assert %{plugins: %{Starting => :starting}} = Shifu.status(agent)
      send(one, :go_on)
    end

    test "doesn't have to be there under a supervisor of the application", context do
      once = fn session ->
        if session.position == 0, do: {:ok, [Shifu.Plugin.custom("asked", nil)]}, else: :pass
      end

      plugins = [{First, propose: once}, Echo]
      start_supervised!({Shifu, id: context.id, tape: context.storage, plugins: plugins})
      await(fn -> types(context) == [:custom] end)
    end

    test "has nobody wait until they are there", context do
      plugins = [{Starting, fun: slow(self())}, Echo, Finisher]
      start_supervised!({Shifu, id: context.id, tape: context.storage, plugins: plugins})
      agent = Shifu.agent(context.id)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert %{plugins: plugins} = Shifu.status(agent)
      assert plugins == %{Starting => :starting, Echo => :starting, Finisher => :no_processes}

      assert Shifu.subscribe(agent) == :ok
      assert_receive {:starting, one}
      send(one, :go_on)
      assert_receive {:shifu, _id, {:notice, {:plugin_processes_started, Starting}}}
      assert_receive {:shifu, _id, {:notice, {:plugin_processes_started, Echo}}}
      await(fn -> types(context) == [:input_received, :run_finished] end)
      assert %{plugins: plugins} = Shifu.status(agent)
      assert plugins == %{Starting => :running, Echo => :running, Finisher => :no_processes}
    end

    test "goes on without them if one doesn't start, and says so", context do
      fail = {Starting, fun: slow(self())}
      agent = start(context, plugins: [Finisher, fail, Echo])
      assert Shifu.subscribe(agent) == :ok
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert_receive {:starting, one}
      send(one, {:fail, :no_network})

      assert_receive {:shifu, _id, {:notice, notice}}
      assert notice == {:plugin_processes_failed, Starting, :no_network}
      await(fn -> types(context) == [:input_received, :run_finished] end)
      assert %{plugins: plugins} = Shifu.status(agent)
      assert %{Starting => :stopped, Echo => :running, Finisher => :no_processes} = plugins
      assert Names.whereis({:plugin, context.id, Starting}) == nil

      # The next agent knows as well.
      crash(context)
      await(fn -> match?(%{plugins: ^plugins}, Shifu.status(agent)) end)
      assert_received {:shifu, _id, {:notice, {:plugin_processes_started, Echo}}}
      refute_received {:shifu, _id, {:notice, _notice}}
    end

    test "doesn't take the process of another Session for its own", context do
      pid = start_supervised!({Agent, fn -> nil end})
      taken = fn -> {:error, {:already_started, pid}} end
      agent = start(context, plugins: [{Starting, fun: taken}])
      await(fn -> same?(%{Starting => :stopped}, Shifu.status(agent).plugins) end)
      assert Process.alive?(pid)
    end

    test "ends the others if one doesn't start, and tells why even if that breaks", context do
      # Its supervisor is killed while it ends this one.
      stubborn = fn ->
        supervisor = self()

        started =
          Task.start_link(fn ->
            Process.flag(:trap_exit, true)
            send(supervisor, :ready)
            receive(do: ({:EXIT, _supervisor, _reason} -> Process.exit(supervisor, :kill)))
          end)

        receive(do: (:ready -> started))
      end

      agent = start(context, plugins: [{Starting, fun: [stubborn, slow(self())]}])
      assert Shifu.subscribe(agent) == :ok
      assert_receive {:starting, one}
      send(one, {:fail, :no_network})

      assert_receive {:shifu, _id, {:notice, notice}}
      assert notice == {:plugin_processes_failed, Starting, :no_network}
      assert Names.whereis({:plugin, context.id, Starting}) == nil
    end

    test "tells why one didn't start, but no options", context do
      # No clause takes that, and the stacktrace shows the arguments.
      wrong = fn -> :lists.nth(0, ["secret option"]) end

      log =
        capture_log(fn ->
          agent = start(context, plugins: [{Starting, fun: wrong}])
          await(fn -> same?(%{Starting => :stopped}, Shifu.status(agent).plugins) end)
        end)

      assert log =~ "plugin_processes_failed"
      assert log =~ ":function_clause"
      refute log =~ "secret"
    end

    test "goes on without those whose supervisor is gone", context do
      fail = {Starting, fun: slow(self())}
      agent = start(context, plugins: [fail, Echo])
      assert_receive {:starting, _one}
      for plugin <- [Echo, Starting], do: kill({:plugin, context.id, plugin})

      stopped = %{Starting => :stopped, Echo => :stopped}
      await(fn -> same?(stopped, Shifu.status(agent).plugins) end)
    end

    test "gets the missing ones if what starts them breaks", context do
      agent = start(context, plugins: [Echo, {Starting, fun: slow(self())}])
      assert_receive {:starting, one}
      echo = Names.whereis({:plugin, context.id, Echo})
      kill({:plugins, context.id})
      await(fn -> Names.whereis({:plugins, context.id}) end)

      send(one, :go_on)
      running = %{Starting => :running, Echo => :running}
      await(fn -> same?(running, Shifu.status(agent).plugins) end)
      assert Names.whereis({:plugin, context.id, Echo}) == echo
      refute_received {:starting, _again}
    end

    test "gets all of them again if the supervisor of all breaks", context do
      agent = start(context, plugins: [Echo, {Starting, fun: slow(self())}])
      assert_receive {:starting, one}
      send(one, {:fail, :no_network})
      await(fn -> same?(%{Starting => :stopped}, Shifu.status(agent).plugins) end)
      assert Shifu.subscribe(agent) == :ok

      session = Names.whereis({:session, context.id})
      [{_id, plugins, _type, _modules} | _core] = Supervisor.which_children(session)
      Supervisor.stop(plugins, :shutdown)

      # No tool runs until they are there again.
      assert_receive {:starting, two}
      assert same?(%{Starting => :starting, Echo => :running}, Shifu.status(agent).plugins)
      send(two, :go_on)
      await(fn -> same?(%{Starting => :running}, Shifu.status(agent).plugins) end)

      notices = [:plugin_processes_stopped, :plugin_processes_started]
      for what <- notices, do: assert_received({:shifu, _id, {:notice, {^what, Echo}}})
    end

    test "hears of a new supervisor before the end of the one before it", context do
      agent = start(context, plugins: [Echo])
      await(fn -> same?(%{Echo => :running}, Shifu.status(agent).plugins) end)
      assert Shifu.subscribe(agent) == :ok
      supervisor = Names.whereis({:plugin, context.id, Echo})

      # From a starter that was started again alone. Nothing has changed.
      GenServer.cast(agent, {:plugin, Echo, :restarted, supervisor})
      GenServer.cast(agent, {:plugin, Echo, :started, supervisor})
      assert same?(%{Echo => :running}, Shifu.status(agent).plugins)
      refute_received {:shifu, _id, {:notice, _notice}}

      GenServer.cast(agent, {:plugin, Echo, :restarted, self()})
      assert same?(%{Echo => :starting}, Shifu.status(agent).plugins)
      assert_received {:shifu, _id, {:notice, {:plugin_processes_stopped, Echo}}}
      GenServer.cast(agent, {:plugin, Echo, :started, self()})
      assert same?(%{Echo => :running}, Shifu.status(agent).plugins)
      assert_received {:shifu, _id, {:notice, {:plugin_processes_started, Echo}}}
    end

    # Besides those of the test there is the one that `start/2` adds.
    defp same?(some, plugins), do: Map.take(plugins, Map.keys(some)) == some

    defp kill(name) do
      pid = Names.whereis(name)
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
    end
  end

  describe "sending" do
    test "answers once the entry is written, and writes it once", context do
      agent = start(context)

      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.append(agent, "m1", custom("paused", nil)) == :ok

      assert {:ok, [input, custom]} = Tape.read(context.tape)
      assert %Entry{position: 1, data: %{input_id: "m1", content: "hi"}} = input
      assert %Entry{position: 2, data: %{entry_id: "m1", by: :app, name: "paused"}} = custom
    end

    test "tells the sender why a plugin refused", context do
      deny = [check_entry: fn _session, _entry -> {:deny, :closed} end]
      agent = start(context, plugins: [{First, deny}])

      assert Shifu.send_input(agent, "m1", "hi") == {:rejected, :closed}
      assert types(context) == []
    end

    test "can be tried again after a plugin broke", context do
      broken = start_supervised!({Agent, fn -> true end})

      flaky = fn _session, _entry ->
        if Agent.get(broken, & &1), do: raise("oops"), else: :ok
      end

      agent = start(context, plugins: [{First, check_entry: flaky}])

      assert {:error, %PluginCrash{plugin: First}} = Shifu.send_input(agent, "m1", "hi")
      Agent.update(broken, &not/1)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
    end
  end

  describe "a mistake in the kernel" do
    test "is logged without the Session, the options of plugins and the message", context do
      keep = &Shifu.Plugin.assign(&1, :last, &2.data.content)
      plugins = [{First, apply_entry: keep, key: "secret option"}]
      agent = start(context, plugins: plugins)
      assert Shifu.send_input(agent, "m1", "secret input") == :ok
      _state = rest(context)

      log =
        capture_log(fn ->
          # No clause takes that, and the stacktrace shows the arguments.
          {{:function_clause, stacktrace}, _call} =
            catch_exit(GenServer.call(agent, {:unknown, "secret result"}))

          refute inspect(stacktrace, limit: :infinity) =~ "secret"
          await(fn -> match?(%{state: :ready}, Shifu.status(agent)) end)
        end)

      assert log =~ "Shifu.Kernel.Agent.request/3"
      assert log =~ "Last message"
      assert log =~ "position: 1"
      refute log =~ "secret"
    end

    test "can be looked for without them, also while the Tape can't be read", context do
      agent = start(context, plugins: [{First, key: "secret option"}])
      _state = rest(context)
      assert inspect(:sys.get_status(pid(context))) =~ "position: 0"

      for _try <- 1..20, do: FaultyTape.break(context.faults, :read, :error)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, _reason} = Shifu.send_input(agent, "m1", "hi")
      await(fn -> match?(%{state: :rebuilding}, Shifu.status(agent)) end)

      status = inspect(:sys.get_status(pid(context)), limit: :infinity)
      assert status =~ "position: :rebuilding"
      refute status =~ "secret"
    end
  end

  describe "what to do next" do
    test "is asked after every entry", context do
      agent = start(context, plugins: [Finisher])
      assert Shifu.subscribe(agent) == :ok
      assert Shifu.send_input(agent, "m1", "hi") == :ok

      id = context.id
      assert_receive {:shifu, ^id, {:entry, %Entry{position: 1, type: :input_received}}}
      assert_receive {:shifu, ^id, {:entry, %Entry{position: 2, type: :run_finished}}}
      assert %{run: nil, wait: nil, held: []} = Shifu.status(agent)
    end

    test "comes after what has already arrived", context do
      agent = start(context, plugins: [Finisher])
      suspend(context)
      tasks = for id <- 1..3, do: Task.async(fn -> Shifu.send_input(agent, id, "hi") end)

      await(fn ->
        match?(
          {:messages, [_first, _second, _third | _rest]},
          Process.info(pid(context), :messages)
        )
      end)

      :sys.resume(agent)

      assert Task.await_many(tasks) == [:ok, :ok, :ok]
      await(fn -> length(types(context)) == 4 end)
      assert List.last(types(context)) == :run_finished
    end

    test "is asked again after the time a plugin gave, or when the application says so",
         context do
      test = self()

      step = fn session ->
        send(test, {:asked, session.position})
        if session.position == 0, do: {:wait, :backoff, after: 20}, else: {:wait, :never}
      end

      agent = start(context, plugins: [{First, propose: step}])
      assert_receive {:asked, 0}
      assert_receive {:asked, 0}
      # The test hears of it before the agent has the answer.
      await(fn -> match?(%{wait: :backoff}, Shifu.status(agent)) end)

      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert_receive {:asked, 1}
      refute_receive {:asked, 1}, 50
      assert Shifu.ask_again(agent) == :ok
      assert_receive {:asked, 1}
      await(fn -> match?(%{wait: :never}, Shifu.status(agent)) end)
    end

    test "is not asked for ever", context do
      endless = [propose: fn _session -> {:ok, [custom("again", nil)]} end]
      agent = start(context, plugins: [{First, endless}])
      await(fn -> match?(%{wait: {:too_many_steps, 100}}, Shifu.status(agent)) end)
      assert %{position: 100} = Shifu.status(agent)
      assert Shifu.subscribe(agent) == :ok
      id = context.id

      # Refused messages don't write anything, and so don't start it again.
      Process.sleep(20)
      assert length(types(context)) == 100
      assert Shifu.ask_again(agent) == :ok
      assert_receive {:shifu, ^id, {:notice, {:too_many_steps, 100}}}
      assert length(types(context)) == 200
    end

    test "is asked as often as the application allows", context do
      count = fn session ->
        if session.position < 250, do: {:ok, [custom("more", 1)]}, else: :pass
      end

      for {max, written, wait} <- [
            {3, 3, {:too_many_steps, 3}},
            {250, 250, {:too_many_steps, 250}},
            {251, 250, nil},
            {:infinity, 250, nil}
          ] do
        context = %{context | id: "#{context.id} #{max}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        agent = start(context, plugins: [{First, propose: count}], max_proposals: max)

        await(fn ->
          status = Shifu.status(agent)
          status.position == written and status.wait == wait
        end)
      end
    end

    test "can be stopped even if nothing limits it", context do
      endless = fn
        %{run: nil} -> :pass
        _session -> {:ok, [custom("again", nil)]}
      end

      agent = start(context, plugins: [{First, propose: endless}], max_proposals: :infinity)
      :ok = Shifu.send_input(agent, "m1", "hi")
      await(fn -> Shifu.status(agent).position > 150 end)
      assert Shifu.stop(agent, "s1", :run) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
    end

    test "is not asked at all if the limit makes no sense", context do
      for max <- [0, "100", nil] do
        options = [id: context.id, tape: context.storage, max_proposals: max]
        assert Shifu.start_session(options) == {:error, {:invalid_option, {:max_proposals, max}}}
      end
    end

    test "shows the calls that a plugin holds", context do
      hold = [check_entry: fn _session, _entry -> {:hold, :approval} end]
      call = Shifu.Plugin.call("deploy", %{to: "prod"})

      agent =
        start(context,
          plugins: [{First, [propose: fn _session -> {:ok, [call]} end] ++ hold}],
          toolbox: %{"deploy" => [run: fn _args, _context -> {:ok, nil} end]}
        )

      await(fn -> Shifu.status(agent).held != [] end)

      assert [%{plugin: First, reason: :approval, entry: entry}] = Shifu.status(agent).held
      assert %{tool: "deploy", args: %{to: "prod"}} = entry.data
    end
  end

  test "what the application says about an input and a stop is written with them", context do
    trim = fn _session, entry -> update_in(entry.data.meta, &Map.delete(&1, :token)) end
    remember = fn session, entry -> put_in(session.assigns[entry.type], entry.data.meta) end
    agent = start(context, plugins: [{First, prepare_entry: trim, apply_entry: remember}])

    :ok = Shifu.send_input(agent, "m1", "hi", %{channel: "C1", token: "sk-1"})
    # The ID alone says that it is the same.
    :ok = Shifu.send_input(agent, "m1", "hi", %{channel: "C2"})
    :ok = Shifu.stop(agent, "s1", :run, %{user: "U7"})
    await(fn -> length(types(context)) == 3 end)

    metas = for entry <- entries(context), do: {entry.type, entry.data.meta}

    assert metas == [
             input_received: %{channel: "C1"},
             stop_requested: %{user: "U7"},
             run_finished: %{}
           ]

    # Plugins see what the kernel wrote in the round after that.
    _state = rest(context)
    assert Shifu.status(agent).assigns == Map.new(metas)
  end

  test "a stop ends the Run, and does no harm twice", context do
    agent = start(context)
    :ok = Shifu.send_input(agent, "m1", "hi")
    assert Shifu.stop(agent, "s1", :run) == :ok
    await(fn -> types(context) == [:input_received, :stop_requested, :run_finished] end)
    assert Shifu.stop(agent, "s1", :run) == :ok
    assert length(entries(context)) == 3
    assert %{run: nil} = Shifu.status(agent)
  end

  describe "a subscriber" do
    test "gets every entry once, from the position it asks for", context do
      agent = start(context)
      for id <- 1..3, do: assert(Shifu.send_input(agent, id, "hi") == :ok)

      assert Shifu.subscribe(agent, 2) == :ok
      assert Shifu.send_input(agent, 4, "hi") == :ok

      positions =
        for _time <- 1..3 do
          assert_receive {:shifu, _id, {:entry, entry}}
          entry.position
        end

      assert positions == [2, 3, 4]
      refute_received {:shifu, _id, {:entry, _entry}}
    end

    test "can ask for entries that are not there yet", context do
      agent = start(context)
      assert Shifu.subscribe(agent, 3) == :ok
      for id <- 1..3, do: assert(Shifu.send_input(agent, id, "hi") == :ok)

      assert_receive {:shifu, _id, {:entry, %Entry{position: 3}}}
      refute_received {:shifu, _id, {:entry, _entry}}
    end

    test "that is gone is forgotten", context do
      agent = start(context)
      task = Task.async(fn -> Shifu.subscribe(agent) end)
      assert Task.await(task) == :ok

      await(fn ->
        %Shifu.Kernel.Agent{runtime: %Runtime{subscribers: %Subscribers{next: next}}} =
          :sys.get_state(agent)

        next == %{}
      end)
    end

    test "is told when a plugin breaks, and the log says where", context do
      break = [propose: fn _session -> raise "oops" end]

      log =
        capture_log(fn ->
          agent = start(context, plugins: [{First, break}])
          assert Shifu.subscribe(agent) == :ok
          assert Shifu.ask_again(agent) == :ok

          assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %PluginCrash{} = crash}}}
          assert crash.plugin == First
          assert [%PluginCrash{plugin: First}] = Shifu.status(agent).broken
        end)

      assert log =~ "SessionProcessTest.First.propose broke"
      assert log =~ "session_process_test.exs"
    end

    test "is told once if a plugin changes what is the kernel's, and it has no effect", context do
      meddle = fn session, entry ->
        if entry.position < 3,
          do: %{session | run: :mine},
          else: %{session | calls: %{}, run: nil}
      end

      add = fn session, _entry -> %{session | assigns: %{added: session.position}, tools: nil} end
      fine = fn session, entry -> put_in(session.private[:last], entry.position) end

      plugins = [
        {First, apply_entry: meddle},
        {Second, apply_entry: add},
        {Third, apply_entry: fine}
      ]

      agent = start(context, plugins: plugins)
      assert Shifu.subscribe(agent) == :ok

      for id <- 1..4, do: assert(Shifu.send_input(agent, id, "hi") == :ok)
      assert %{run: %{started_at: 1}, assigns: %{added: 4}} = Shifu.status(agent)

      assert_receive {:shifu, _id, {:notice, {:ignored_change, First, [:run]}}}
      assert_receive {:shifu, _id, {:notice, {:ignored_change, Second, [:tools]}}}
      refute_received {:shifu, _id, {:notice, _notice}}

      # Not for what was there before.
      :ok = Shifu.close_session(context.id)

      log =
        capture_log(fn ->
          agent = start_again(context, plugins: plugins)
          await(fn -> match?(%{behind: 0}, Shifu.status(agent)) end)
        end)

      refute log =~ "{:ignored_change, Shifu.SessionProcessTest.First"
    end

    test "is told which of several with the same module broke", context do
      # The first input breaks the one, and leaves the other alone.
      break = fn _session, _entry -> raise "oops" end
      count = fn session, _entry -> update_in(session.private[:count], &((&1 || 0) + 1)) end

      plugins = [
        {First, apply_entry: count},
        {First, as: :docs, on_crash: :skip, apply_entry: break}
      ]

      log =
        capture_log(fn ->
          agent = start(context, plugins: plugins)
          assert Shifu.subscribe(agent) == :ok
          assert Shifu.send_input(agent, "m1", "hi") == :ok
          assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %PluginCrash{} = crash}}}
          assert crash.plugin == {First, :docs}
          assert [%PluginCrash{plugin: {First, :docs}}] = Shifu.status(agent).broken
          assert Shifu.send_input(agent, "m2", "hi") == :ok
          refute_received {:shifu, _id, {:notice, _notice}}
        end)

      assert log =~ "{Shifu.SessionProcessTest.First, :docs}.apply_entry broke"
    end

    test "is told of a proposal that isn't allowed, and the log says less", context do
      wrong = Entry.call_deferred(7, %{note: "hunter2"})

      log =
        capture_log(fn ->
          agent = start(context, plugins: [{First, propose: fn _session -> {:ok, [wrong]} end}])
          assert Shifu.subscribe(agent) == :ok
          assert Shifu.ask_again(agent) == :ok

          assert_receive {:shifu, _id, {:notice, notice}}
          assert notice == {:invalid_proposal, First, :not_open, wrong}

          # Nothing is held up by that.
          assert Shifu.status(agent).broken == []
          assert Shifu.send_input(agent, "m1", "hi") == :ok
        end)

      assert log =~ "{:invalid_proposal, Shifu.SessionProcessTest.First, :not_open}"
      refute log =~ "hunter2"
    end
  end

  describe "a storage" do
    test "that fails has the Session computed again, and the sender try again", context do
      for {fault, id} <- [error: 1, exit: 2, lost_answer: 3] do
        agent = if id == 1, do: start(context), else: Shifu.agent(context.id)
        FaultyTape.break(context.faults, :append, fault)

        assert {:error, _reason} = Shifu.send_input(agent, id, "hi")
        await(fn -> Shifu.status(agent).state == :ready end)
        assert Shifu.send_input(agent, id, "hi") == :ok
      end

      assert {:ok, entries} = Tape.read(context.tape)
      assert Enum.map(entries, & &1.data.input_id) == [1, 2, 3]
    end

    test "that somebody else writes to is read again", context do
      agent = start(context)

      other = Entry.put_position(custom("other", nil), 1, DateTime.utc_now())

      write = fn _id, _expected, _entries, opts ->
        FaultyTape.append(context.id, 0, [other], opts)
      end

      FaultyTape.break(context.faults, :append, write)
      assert Shifu.send_input(agent, "m1", "hi") == {:error, :conflict}
      await(fn -> Shifu.status(agent).state == :ready end)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert types(context) == [:custom, :input_received]
    end

    test "that is down for a while doesn't end the Session", context do
      for _time <- 1..4, do: FaultyTape.break(context.faults, :read, :error)

      agent = start(context)
      pid = pid(context)
      assert Shifu.subscribe(agent) == :ok
      await(fn -> match?(%{state: :rebuilding}, Shifu.status(agent)) end)
      assert Shifu.send_input(agent, "m1", "hi") == {:error, :rebuilding}
      # Left over from before the storage failed.
      send(pid, :advance)

      await(fn -> Shifu.send_input(agent, "m1", "hi") == :ok end)
      assert pid(context) == pid
      assert_receive {:shifu, _id, {:entry, %Entry{position: 1}}}
    end

    test "with an entry of a newer Shifu isn't used, and nothing is written", context do
      {_adapter, opts} = context.storage
      input = Entry.input_received("m1", "hi")
      newer = Entry.put_position(%{input | version: 2}, 1, DateTime.utc_now())
      # Past the check in Shifu.Tape, as the newer one would.
      assert Tape.Memory.append(context.id, 0, [newer], opts) == :ok

      log =
        capture_log(fn ->
          agent = start(context)
          assert match?(%{state: :rebuilding}, Shifu.status(agent))
          assert Shifu.send_input(agent, "m2", "hi") == {:error, :rebuilding}
        end)

      assert log =~ "can't read the Tape"
      assert log =~ "{:unknown_version, 1, 2}"
      assert entries(context) == [newer]
    end

    test "that loses the answer still gets the entry to the subscribers", context do
      agent = start(context)
      assert Shifu.subscribe(agent) == :ok
      FaultyTape.break(context.faults, :append, :lost_answer)
      FaultyTape.break(context.faults, :read, fn _id, _from, _opts -> :ok end)
      FaultyTape.break(context.faults, :read, :error)

      assert {:error, {:exit, :timeout}} = Shifu.send_input(agent, "m1", "hi")
      assert_receive {:shifu, _id, {:entry, %Entry{position: 1}}}
      refute_receive {:shifu, _id, {:entry, _entry}}, 20
    end

    test "that fails on what a plugin proposes gets it again", context do
      agent = start(context, plugins: [Finisher])
      FaultyTape.break(context.faults, :append, fn _id, _position, _entries, _opts -> :ok end)
      FaultyTape.break(context.faults, :append, :error)

      assert Shifu.send_input(agent, "m1", "hi") == :ok
      await(fn -> types(context) == [:input_received, :run_finished] end)
    end

    test "gets a snapshot now and then, and can do without", context do
      agent = start(context, snapshot_every: 2)

      assert Shifu.send_input(agent, 1, "hi") == :ok
      assert Tape.load_snapshot(context.tape) == {:ok, nil}
      assert Shifu.send_input(agent, 2, "hi") == :ok
      assert {:ok, %{session: %{position: 2}}} = Tape.load_snapshot(context.tape)

      FaultyTape.break(context.faults, :save_snapshot, :error)
      assert Shifu.send_input(agent, 3, "hi") == :ok
      assert Shifu.send_input(agent, 4, "hi") == :ok
      assert {:ok, %{session: %{position: 2}}} = Tape.load_snapshot(context.tape)

      crash(context)
      assert %{position: 4} = Shifu.status(agent)
    end
  end

  describe "a crash of the agent" do
    test "after any entry leads to the same Session", context do
      count = [
        apply_entry: fn session, entry ->
          Shifu.Plugin.assign(session, :seen, [entry.data | session.assigns[:seen] || []])
        end
      ]

      agent = start(context, plugins: [{First, count}, Finisher])

      for {entry, position} <- [{"m1", 2}, {"m2", 4}] do
        assert Shifu.send_input(agent, entry, "hi") == :ok
        await(fn -> Shifu.status(agent).position == position end)
        before = Shifu.status(agent)
        crash(context)
        await(fn -> Shifu.status(agent) == before end)
      end
    end

    test "in between is made up for", context do
      agent = start(context, plugins: [Finisher])
      # The input is written, but the agent is gone before it goes on.
      FaultyTape.break(context.faults, :append, fn id, expected, entries, opts ->
        FaultyTape.append(id, expected, entries, opts)
        Process.exit(self(), :kill)
      end)

      assert {:error, {:no_reply, _reason}} = Shifu.send_input(agent, "m1", "hi")
      await(fn -> types(context) == [:input_received, :run_finished] end)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert length(types(context)) == 2
    end
  end

  describe "a Session without messages" do
    test "doesn't keep in memory what earlier ones left there", context do
      setup = [id: context.id, plugins: [{First, propose: fn _session -> :pass end}], tools: %{}]
      {:ok, %{state: state}} = Setup.new(setup)
      options = [state: state, tape: context.tape, snapshot_every: 100, max_proposals: 100]
      start_supervised!({Task.Supervisor, name: Names.via({:rounds, context.id})})
      start_supervised!({DynamicSupervisor, name: Names.via({:workers, context.id})})
      pid = start_supervised!({Shifu.Kernel.Agent, [hibernate_after: 50] ++ options})
      agent = Shifu.agent(context.id)

      memory = fn -> pid |> Process.info(:memory) |> elem(1) end

      busy =
        for n <- 1..200 do
          :ok = Shifu.send_input(agent, n, Enum.to_list(1..1_000))
          memory.()
        end

      # It gets no message, so nothing else would have it collect its garbage.
      await(fn -> memory.() < Enum.max(busy) / 2 end)
      assert %{position: 200} = Shifu.status(agent)
    end
  end

  describe "the processes of a plugin" do
    defp child(context) do
      with pid when pid != nil <- Names.whereis({:plugin, context.id, Echo}),
           [{_id, child, _type, _modules}] when is_pid(child) <- Supervisor.which_children(pid),
           do: child
    catch
      :exit, _gone -> nil
    end

    test "get the name of the agent and the options, and outlive the agent", context do
      agent = start(context, plugins: [First, {Echo, channel: "#dev"}])
      child = await(fn -> child(context) end)
      assert Agent.get(child, & &1) == {agent, [channel: "#dev"]}

      crash(context)
      assert child(context) == child
    end

    test "are there for each of several with the same module", context do
      agent = start(context, plugins: [Echo, {Echo, as: :docs, channel: "#docs"}])
      running = %{Echo => :running, {Echo, :docs} => :running}
      await(fn -> same?(running, Shifu.status(agent).plugins) end)

      for {plugin, opts} <- [{Echo, []}, {{Echo, :docs}, channel: "#docs"}] do
        supervisor = Names.whereis({:plugin, context.id, plugin})
        assert [{_id, child, _type, _modules}] = Supervisor.which_children(supervisor)
        assert Agent.get(child, & &1) == {agent, opts}
      end

      assert Shifu.subscribe(agent) == :ok
      Process.exit(Names.whereis({:plugin, context.id, {Echo, :docs}}), :kill)
      assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, {Echo, :docs}}}}
      assert Names.whereis({:plugin, context.id, Echo})
    end

    test "are given up after too many crashes, and the Session goes on", context do
      agent = start(context, plugins: [Echo])
      await(fn -> match?(%{plugins: %{Echo => :running}}, Shifu.status(agent)) end)
      # The one that is running now also looks for them after a restart.
      crash(context)
      assert Shifu.subscribe(agent) == :ok
      pid = pid(context)

      for _time <- 1..4 do
        with child when is_pid(child) <- child(context) do
          monitor = Process.monitor(child)
          Process.exit(child, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^child, _reason}
          await(fn -> child(context) != child end)
        end
      end

      assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, Echo}}}
      assert %{plugins: %{Echo => :stopped}} = Shifu.status(agent)
      assert pid(context) == pid
      assert Shifu.send_input(agent, "m1", "hi") == :ok

      # The next agent knows as well.
      crash(context)
      await(fn -> match?(%{plugins: %{Echo => :stopped}}, Shifu.status(agent)) end)
    end
  end

  test "values for assigns in another version don't get to the Session", context do
    agent = start(context)
    newer = %{Entry.assigned(mode: :plan) | version: 2}

    assert_raise ArgumentError, ~r/:assigned can't have another version/, fn ->
      Shifu.append(agent, "a1", newer)
    end

    assert Shifu.append(agent, "a1", %{newer | version: 1}) == :ok
  end

  test "a late answer to the agent is ignored", context do
    agent = start(context)
    send(pid(context), {make_ref(), :ok})
    assert Shifu.append(agent, "a1", custom("note", 1, version: 2)) == :ok
  end
end
