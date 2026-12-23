defmodule Shifu.SessionProcessTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Shifu.Plugin, only: [custom: 2, custom: 3]

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Subscribers
  alias Shifu.PluginCrash
  alias Shifu.Tape

  @moduletag :capture_log

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  # Finishes the Run as soon as it opens.
  defmodule Finisher do
    use Shifu.Plugin

    def next_step(%{run: nil}), do: :pass
    def next_step(_session), do: {:propose, [run_finished()]}
  end

  defmodule Echo do
    use Shifu.Plugin

    def child_specs(agent, opts), do: [{Elixir.Agent, fn -> {agent, opts} end}]
  end

  defmodule NoChildren do
    use Shifu.Plugin

    def child_specs(_agent, _opts), do: raise("no processes today")
  end

  setup context do
    faults = start_supervised!(FaultyTape)
    server = start_supervised!(Tape.Memory)
    id = "#{context.module}.#{context.test}"
    storage = {FaultyTape, server: server, faults: faults}

    on_exit(fn -> Shifu.close_session(id) end)
    %{id: id, faults: faults, storage: storage, tape: Tape.new(id, storage)}
  end

  defp start(context, opts \\ []) do
    assert {:ok, agent} = Shifu.start_session([id: context.id, tape: context.storage] ++ opts)

    agent
  end

  defp pid(context), do: Names.whereis({:agent, context.id})

  # Kills the agent and waits for the next one.
  defp crash(context) do
    pid = pid(context)
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    await(fn -> pid(context) not in [nil, pid] end)
  end

  defp await(fun, left \\ 200)
  defp await(_fun, 0), do: flunk("waited for too long")

  defp await(fun, left) do
    if fun.() do
      :ok
    else
      Process.sleep(5)
      await(fun, left - 1)
    end
  end

  defp types(context) do
    {:ok, entries} = Tape.read(context.tape)
    Enum.map(entries, & &1.type)
  end

  describe "starting" do
    test "needs a valid configuration", context do
      assert {:error, {:not_a_plugin, Tape}} =
               Shifu.start_session(id: context.id, tape: context.storage, plugins: [Tape])

      assert {:error, %PluginCrash{plugin: NoChildren, callback: :child_specs}} =
               Shifu.start_session(id: context.id, tape: context.storage, plugins: [NoChildren])
    end

    test "a Session that is running already is an error", context do
      agent = start(context)
      assert agent == Shifu.agent(context.id)

      assert {:error, {:already_started, _pid}} =
               Shifu.start_session(id: context.id, tape: context.storage)
    end

    test "under a supervisor of the application", context do
      start_supervised!({Shifu, id: context.id, tape: context.storage})
      assert Shifu.send_input(Shifu.agent(context.id), "m1", "hi") == :ok
      stop_supervised!({Shifu, context.id})
      assert Shifu.close_session(context.id) == {:error, :not_found}
    end

    test "again goes on where the Tape ends", context do
      agent = start(context)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.close_session(context.id) == :ok

      assert {:error, {:no_reply, _reason}} = Shifu.send_input(agent, "m2", "hi")

      assert %{state: :ready, position: 1, run: %{started_at: 1}} = Shifu.status(start(context))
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
      deny = [before_append: fn _session, _entry -> {:deny, :closed} end]
      agent = start(context, plugins: [{First, deny}])

      assert Shifu.send_input(agent, "m1", "hi") == {:rejected, :closed}
      assert types(context) == []
    end

    test "can be tried again after a plugin broke", context do
      broken = start_supervised!({Agent, fn -> true end})

      flaky = fn _session, entry ->
        if Agent.get(broken, & &1), do: raise("oops"), else: {:ok, entry}
      end

      agent = start(context, plugins: [{First, before_append: flaky}])

      assert {:error, %PluginCrash{plugin: First}} = Shifu.send_input(agent, "m1", "hi")
      Agent.update(broken, &not/1)
      assert Shifu.send_input(agent, "m1", "hi") == :ok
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
      :sys.suspend(agent)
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

      agent = start(context, plugins: [{First, next_step: step}])
      assert_receive {:asked, 0}
      assert_receive {:asked, 0}
      assert %{wait: :backoff} = Shifu.status(agent)

      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert_receive {:asked, 1}
      refute_receive {:asked, 1}, 50
      assert Shifu.ask_again(agent) == :ok
      assert_receive {:asked, 1}
      assert %{wait: :never} = Shifu.status(agent)
    end

    test "is not asked for ever", context do
      endless = [next_step: fn _session -> {:propose, [custom("again", nil)]} end]
      agent = start(context, plugins: [{First, endless}])
      assert Shifu.subscribe(agent) == :ok
      id = context.id

      assert_receive {:shifu, ^id, {:notice, {:too_many_steps, 100}}}, 1_000
      assert %{position: 100, wait: {:too_many_steps, 100}} = Shifu.status(agent)

      # Refused messages don't write anything, and so don't start it again.
      Process.sleep(20)
      assert length(types(context)) == 100
      assert Shifu.ask_again(agent) == :ok
      assert_receive {:shifu, ^id, {:notice, {:too_many_steps, 100}}}, 1_000
      assert length(types(context)) == 200
    end

    test "shows the calls that a plugin holds", context do
      hold = [before_append: fn _session, _entry -> {:hold, :approval} end]
      call = Shifu.Plugin.call("deploy", %{to: "prod"})

      agent =
        start(context,
          plugins: [{First, [next_step: fn _session -> {:propose, [call]} end] ++ hold}]
        )

      await(fn -> Shifu.status(agent).held != [] end)

      assert [%{plugin: First, reason: :approval, entry: entry}] = Shifu.status(agent).held
      assert %{executor: "deploy", args: %{to: "prod"}} = entry.data
    end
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
        match?(
          %Shifu.Kernel.Agent{subscribers: %Subscribers{next: next}} when next == %{},
          :sys.get_state(agent)
        )
      end)
    end

    test "is told when a plugin breaks, and the log says where", context do
      break = [next_step: fn _session -> raise "oops" end]

      log =
        capture_log(fn ->
          agent = start(context, plugins: [{First, break}])
          assert Shifu.subscribe(agent) == :ok
          assert Shifu.ask_again(agent) == :ok

          assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %PluginCrash{} = crash}}}
          assert crash.plugin == First
          assert Shifu.status(agent).broken == []
        end)

      assert log =~ "SessionProcessTest.First.next_step broke"
      assert log =~ "session_process_test.exs"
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
      await(fn -> Shifu.status(agent) == %{state: :rebuilding} end)
      assert Shifu.send_input(agent, "m1", "hi") == {:error, :rebuilding}
      # Left over from before the storage failed.
      send(pid, :advance)

      await(fn -> Shifu.send_input(agent, "m1", "hi") == :ok end)
      assert pid(context) == pid
      assert_receive {:shifu, _id, {:entry, %Entry{position: 1}}}
    end

    test "that loses the answer still gets the entry to the subscribers", context do
      agent = start(context)
      assert Shifu.subscribe(agent) == :ok
      FaultyTape.break(context.faults, :append, :lost_answer)
      FaultyTape.break(context.faults, :read, fn _id, _from, _opts -> :ok end)
      FaultyTape.break(context.faults, :read, :error)

      assert {:error, {:exit, :timeout}} = Shifu.send_input(agent, "m1", "hi")
      assert_receive {:shifu, _id, {:entry, %Entry{position: 1}}}, 1_000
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
        assert Shifu.status(agent) == before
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
      assert %{state: :ready} = Shifu.status(agent)
      child = child(context)
      assert Agent.get(child, & &1) == {agent, [channel: "#dev"]}

      crash(context)
      assert child(context) == child
    end

    test "are given up after too many crashes, and the Session goes on", context do
      agent = start(context, plugins: [Echo])
      assert %{state: :ready} = Shifu.status(agent)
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

      assert_receive {:shifu, _id, {:notice, {:plugin_processes_stopped, Echo}}}, 1_000
      assert pid(context) == pid
      assert Shifu.send_input(agent, "m1", "hi") == :ok
    end
  end

  test "a late answer to the agent is ignored", context do
    agent = start(context)
    send(pid(context), {make_ref(), :ok})
    assert Shifu.append(agent, "a1", custom("note", 1, version: 2)) == :ok
  end
end
