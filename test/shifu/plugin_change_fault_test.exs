defmodule Shifu.PluginChangeFaultTest do
  @moduledoc """
  Changes of the list of plugins while something breaks. The Tape has either the old
  list or the new one, and the Session goes by it. The seed of a random failure is in
  its message.
  """

  use Shifu.SessionCase, async: true

  import Shifu.Listed

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.Listed.Counter
  alias Shifu.PluginCrash
  alias Shifu.Tape

  defmodule Step do
    use Shifu.Scripted
  end

  defmodule Brings do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(thread, opts), do: opts[:parts].(thread)
  end

  defp running(context, plugins) do
    {:ok, session} = open(context, plugins: plugins)
    await(fn -> lists(context) != [] end)
    _state = rest(context)
    session
  end

  defp kill(context, part) do
    pid = Names.whereis({part, context.id})
    Process.exit(pid, :kill)
    await(fn -> Names.whereis({part, context.id}) not in [nil, pid] end)
  end

  # An `init` that waits for the test.
  defp gated(test \\ self()) do
    Held.name(
      {Brings,
       parts: fn _thread ->
         send(test, {:init, self()})
         receive(do: (:go_on -> %{}))
       end}
    )
  end

  defp hold_append(context, test \\ self()) do
    FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
      send(test, {:writing, self()})
      receive(do: (:go_on -> :ok))
    end)
  end

  defp settled(context, session) do
    await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
    _state = rest(context)
    Shifu.status(session)
  end

  describe "while init of the new plugin is asked" do
    setup context do
      session = running(context, [])
      plugin = gated()
      adding = Task.async(fn -> Shifu.add_plugin(session, plugin) end)
      assert_receive {:init, init}
      %{session: session, adding: adding, init: init}
    end

    test "the Session goes on, and the next change waits", context do
      :ok = send_and_wait(context.session, "m1", "hi")
      next = Task.async(fn -> Shifu.add_plugin(context.session, Counter) end)
      assert Task.yield(next, 20) == nil
      assert Shifu.stop(context.session, "s1", :run) == :ok

      send(context.init, :go_on)
      assert Task.await(context.adding) == :ok
      # A change is made on the list that is there then.
      assert Task.await(next) == :ok
      assert List.last(lists(context)) == [Brings, Counter]
    end

    test "a new manager keeps the old list, and says so to who waits", context do
      kill(context, :plugin_manager)
      assert Task.await(context.adding) == {:error, :restarted}
      settled(context, context.session)
      assert lists(context) == [[]]
      assert Shifu.add_plugin(context.session, Counter) == :ok
    end

    test "a new branch gets the change", context do
      kill(context, :branch)
      assert {:error, _reason} = Task.await(context.adding)
      send(context.init, :go_on)
      await(fn -> lists(context) == [[], [Brings]] end)
      assert %{plugins: %{Brings => :no_processes}} = settled(context, context.session)
    end
  end

  describe "while the new list is written" do
    setup context do
      session = running(context, [])
      hold_append(context)
      adding = Task.async(fn -> Shifu.add_plugin(session, Counter) end)
      assert_receive {:writing, writer}
      %{session: session, adding: adding, writer: writer}
    end

    test "a new manager finds what the Tape has", context do
      kill(context, :plugin_manager)
      assert Task.await(context.adding) == {:error, :restarted}
      send(context.writer, :go_on)
      await(fn -> lists(context) == [[], [Counter]] end)

      await(fn ->
        match?(%{plugins: %{Counter => :no_processes}}, Shifu.status(context.session))
      end)
    end

    test "a new branch goes by the Tape", context do
      kill(context, :branch)
      assert {:error, _reason} = Task.await(context.adding)
      send(context.writer, :go_on)
      await(fn -> lists(context) == [[], [Counter]] end)

      await(fn ->
        match?(%{plugins: %{Counter => :no_processes}}, Shifu.status(context.session))
      end)

      assert Shifu.add_plugin(context.session, {Counter, as: :b}) == :ok
      assert length(lists(context)) == 3
    end

    test "a new agent doesn't know whether it is there", context do
      kill(context, :agent)
      assert {:error, _reason} = Task.await(context.adding)
      send(context.writer, :go_on)
      status = settled(context, context.session)
      assert Map.keys(status.plugins) == List.last(lists(context))
    end
  end

  test "a state that was read for the list from before is read again", context do
    test = self()
    session = running(context, [])

    init = fn _thread ->
      send(test, {:init, self()})
      receive(do: (:go_on -> %{private: %{count: 0}}))
    end

    adding = Task.async(fn -> Shifu.add_plugin(session, Held.name({Brings, parts: init})) end)
    assert_receive {:init, first}

    # The list is written, but whoever asked for that doesn't hear of it.
    FaultyTape.break(context.faults, :append, fn id, line, expected, entries, opts ->
      send(test, {:writing, self()})
      receive(do: (:go_on -> :ok))
      :ok = Tape.Memory.append(id, line, expected, entries, opts)
      exit(:timeout)
    end)

    send(first, :go_on)
    assert_receive {:writing, writer}

    for _read <- 1..3 do
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
        send(test, {:reading, self()})
        receive(do: (:go_on -> :ok))
      end)
    end

    # The next manager reads the new list, and is at `init` while the branch has the
    # Tape read for the old one.
    kill(context, :plugin_manager)
    assert Task.await(adding) == {:error, :restarted}
    send(writer, :go_on)
    assert_receive {:reading, writer}, 2_000
    send(writer, :go_on)
    assert_receive {:init, second}, 2_000
    assert_receive {:reading, writer}, 2_000
    send(writer, :go_on)
    assert_receive {:reading, writer}, 2_000
    send(second, :go_on)
    line = Names.whereis({:branch, context.id})
    await(fn -> :sys.get_state(line).answered? end)
    send(writer, :go_on)

    settled(context, session)
    assert rest(context).runtime.kernel.session.private == %{Brings => %{count: 0}}
  end

  test "a change that the kernel isn't there for is refused", context do
    session = running(context, [])
    plugins = Names.whereis({:plugins, context.id})
    :ok = :sys.suspend(plugins)
    manager = Names.whereis({:plugin_manager, context.id})
    monitor = Process.monitor(manager)
    Process.exit(manager, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^manager, _reason}
    await(fn -> Names.whereis({:plugin_manager, context.id}) == nil end)

    assert Shifu.add_plugin(session, Counter) == {:error, :restarting}
    :ok = :sys.resume(plugins)
  end

  test "a manager that hears of another list on the Tape starts over", context do
    _session = running(context, [Counter])
    pid = Names.whereis({:plugin_manager, context.id})
    monitor = Process.monitor(pid)
    GenServer.cast(pid, {:tape_has, %{}})
    assert_receive {:DOWN, ^monitor, :process, ^pid, {:shutdown, :another_list_on_the_tape}}
  end

  test "a plugin that breaks on the Tape keeps the list as it is", context do
    broken = :counters.new(1, [])

    break = fn state, entry ->
      if entry.type == :input_received and :counters.get(broken, 1) == 1, do: raise("oops")
      state
    end

    session = running(context, [Held.name({Step, apply_entry: break})])
    :ok = send_and_wait(session, "m1", "hi")
    :counters.add(broken, 1, 1)
    kill(context, :branch)
    await(fn -> match?(%{broken: [_one]}, Shifu.status(session)) end)

    assert {:error, %PluginCrash{plugin: Step}} = Shifu.add_plugin(session, Counter)
    assert lists(context) == [[Step]]
  end

  test "no plugin can propose a list", context do
    list = %{plugins: [], tools: %{}, forks: %{}, given: nil}

    proposes = fn state ->
      if state.run, do: {:ok, [Entry.plugins_changed(list)]}, else: :pass
    end

    session = running(context, [Held.name({Step, propose: proposes})])
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")

    assert_receive {:shifu, _id, {:notice, {:invalid_proposal, Step, :only_the_kernel, _entry}}}
  end

  describe "the processes of a plugin whose options change" do
    test "are replaced where their specification changed, and only there", context do
      parts = fn names ->
        Held.name(fn thread ->
          %{
            children:
              for {key, value} <- names do
                name = Shifu.Plugin.name(thread, key)

                %{
                  id: key,
                  start: {Agent, :start_link, [Function, :identity, [value], [name: name]]}
                }
              end
          }
        end)
      end

      session = running(context, [{Brings, parts: parts.(same: 1, other: 1)}])
      await(fn -> match?(%{plugins: %{Brings => :running}}, Shifu.status(session)) end)
      same = whereis(session, :same)
      other = whereis(session, :other)

      assert Shifu.update_plugin(session, Brings, parts: parts.(same: 1, other: 2)) == :ok
      await(fn -> whereis(session, :other) not in [nil, other] end)
      await(fn -> match?(%{plugins: %{Brings => :running}}, Shifu.status(session)) end)
      assert whereis(session, :same) == same
      assert Agent.get(whereis(session, :other), & &1) == 2

      assert Shifu.update_plugin(session, Brings, parts: parts.([])) == :ok
      await(fn -> whereis(session, :same) == nil end)
    end
  end

  defp whereis(session, key),
    do: session |> Shifu.thread() |> Shifu.Plugin.name(key) |> GenServer.whereis()

  describe "a long Tape" do
    test "is read for its list from the last snapshot on", context do
      {:ok, session} = open(context, plugins: [Counter], snapshot_every: 2)
      for id <- 1..3, do: :ok = send_and_wait(session, id, "hi")
      _state = rest(context)
      assert {:ok, %{number: _last}} = Tape.load_snapshot(context.tape, "main")
      :ok = Shifu.close_session(context.id)

      FaultyTape.break(context.faults, :read, :error)
      assert open(context) == {:error, :broken}

      FaultyTape.break(context.faults, :load_snapshot, :error)
      {:ok, session} = open(context)
      assert %{plugins: %{Counter => :no_processes}} = settled(context, session)
      assert length(lists(context)) == 1
    end
  end

  describe "whatever is killed, and whenever" do
    @moduletag :random

    @seeds 5
    @changes [
      {:add, {Counter, as: :a}},
      {:add, {Counter, as: :b, step: 3}},
      {:remove, {Counter, :a}},
      {:update, Counter},
      {:add, {Counter, as: :a, step: 5}},
      {:remove, {Counter, :b}}
    ]

    for round <- 1..@seeds do
      test "the list is one that was asked for, round #{round}", context do
        seed = :erlang.phash2({ExUnit.configuration()[:seed], unquote(round)})
        :rand.seed(:exsss, seed)
        # A failure has to be reproducible also if it ends the test run.
        # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
        IO.puts("changes under kills, round #{unquote(round)}: seed #{seed}")

        session = running(context, [Counter])
        :ok = send_and_wait(session, "m1", "hi")
        killer = spawn_link(fn -> kill_at_random(context, 4) end)
        monitor = Process.monitor(killer)

        for change <- @changes do
          Process.sleep(:rand.uniform(8) - 1)
          _reply = make(session, change)
        end

        assert_receive {:DOWN, ^monitor, :process, ^killer, _reason}, 30_000

        await(fn -> send_and_wait(session, "m2", "hi") == :ok end, 2_000)
        status = settled(context, session)
        message = "seed #{seed}: #{inspect(lists(context))}"

        asked_for = context |> lists() |> List.last() |> Enum.sort()
        assert status.plugins |> Map.keys() |> Enum.sort() == asked_for, message

        # The state is what a start with that list makes of the Tape.
        :ok = Shifu.close_session(context.id)
        {:ok, again} = open(context)
        assert settled(context, again).assigns == status.assigns, message
      end
    end

    defp make(session, {:add, plugin}), do: Shifu.add_plugin(session, plugin)
    defp make(session, {:remove, id}), do: Shifu.remove_plugin(session, id)
    defp make(session, {:update, id}), do: Shifu.update_plugin(session, id, step: 2)

    # The supervisors give up after more than 3 restarts in 5 seconds.
    defp kill_at_random(context, kills) do
      [:agent, :agent, :plugin_manager, :branch, :branch]
      |> Enum.shuffle()
      |> Enum.take(kills)
      |> Enum.each(fn part ->
        Process.sleep(:rand.uniform(12) - 1)
        pid = await(fn -> Names.whereis({part, context.id}) end)
        Process.exit(pid, :kill)
        await(fn -> Names.whereis({part, context.id}) != pid end)
      end)
    end
  end
end
