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
  alias Shifu.Starting
  alias Shifu.Tape

  defmodule Step do
    use Shifu.Scripted
  end

  defmodule Brings do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(thread, opts), do: opts[:parts].(thread)
  end

  defmodule Echo do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{children: [{Agent, fn -> nil end}]}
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
      session = running(context, [{Step, []}])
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
      assert List.last(lists(context)) == [Step, Brings, Counter]
    end

    test "another one breaks, and the change goes on", context do
      _next = crash_plugin(context, Step)
      send(context.init, :go_on)
      assert Task.await(context.adding) == :ok
      settled(context, context.session)
      assert lists(context) == [[Step], [Step, Brings]]
    end

    test "the line has to go on without another one, and whoever waits hears that", context do
      last_try(context, Step)
      Process.exit(plugin(context, Step), :kill)
      assert Task.await(context.adding) == {:error, :restarted}
      settled(context, context.session)
      assert lists(context) == [[Step]]
      assert [%PluginCrash{plugin: Step}] = Shifu.status(context.session).broken
    end

    test "the process of the new plugin breaks, which is an error of the change", context do
      Process.exit(plugin(context, Brings), :kill)
      crash = {:error, %PluginCrash{plugin: Brings, callback: :init, reason: {:exit, :killed}}}
      assert Task.await(context.adding) == crash
      settled(context, context.session)
      assert lists(context) == [[Step]]
      assert Shifu.add_plugin(context.session, Counter) == :ok
    end

    test "a new branch keeps the old list, and whoever waits hears that", context do
      monitor = Process.monitor(context.init)
      kill(context, :branch)
      assert {:error, _reason} = Task.await(context.adding)
      # Nobody needs that any more.
      assert_receive {:DOWN, ^monitor, :process, _init, _reason}
      assert %{plugins: plugins} = settled(context, context.session)
      assert Map.keys(plugins) == [Step]
      assert lists(context) == [[Step]]
      await(fn -> plugin(context, Brings) == nil end)
      assert Shifu.add_plugin(context.session, Counter) == :ok
    end
  end

  test "a change that waits until plugins have caught up is over if they start over", context do
    test = self()
    {:ok, way} = Agent.start_link(fn -> :break end)

    apply_entry = fn state, entry ->
      case entry.type == :stop_requested and Agent.get(way, & &1) do
        :break ->
          raise "oops"

        :wait ->
          send(test, {:catches_up, self()})
          receive(do: (:go_on -> state))

        false ->
          state
      end
    end

    guard = {Step, on_crash: :fail_run, apply_entry: apply_entry}
    session = running(context, [guard, Counter])
    plugin = gated()
    adding = Task.async(fn -> Shifu.add_plugin(session, plugin) end)
    assert_receive {:init, init}

    # Step stays behind, as the line doesn't go on without it.
    :ok = send_and_wait(session, "m1", "hi")
    :ok = Shifu.stop(session, "s1", :run)
    %{runtime: %{group: nil, behind: {_seen, _entries}}} = more_tries(context)

    :ok = Agent.update(way, fn _break -> :wait end)
    send(init, :go_on)
    assert_receive {:catches_up, first}
    assert %{runtime: %{change: %{}}} = :sys.get_state(branch(context))

    last_try(context, Counter)
    Process.exit(plugin(context, Counter), :kill)
    assert Task.await(adding) == {:error, :restarted}
    assert_receive {:catches_up, second}
    assert second != first
    send(second, :go_on)

    assert %{behind: 0} = settled(context, session)
    assert lists(context) == [[Step, Counter]]
  end

  describe "a change that is ready while something else goes on" do
    setup context do
      test = self()

      hold = fn
        _session, %{data: %{name: "hold"}} ->
          send(test, {:holds, self()})
          receive(do: (:go_on -> :ok))

        _session, _entry ->
          :ok
      end

      session = running(context, [{Step, check_entry: hold}, Counter, {Counter, as: :b}])
      plugin = gated()
      adding = Task.async(fn -> Shifu.add_plugin(session, plugin) end)
      assert_receive {:init, init}
      %{session: session, adding: adding, init: init}
    end

    test "waits until the one before it has been read", context do
      %{session: session} = context

      # Nobody has to be asked or told about these.
      removing =
        for {id, count} <- [{Counter, 1}, {{Counter, :b}, 2}] do
          task = Task.async(fn -> Shifu.remove_plugin(session, id) end)
          await(fn -> :queue.len(:sys.get_state(branch(context)).plugins.queue) == count end)
          task
        end

      test = self()
      # That of the change before them, and of the first.
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)

      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
        send(test, {:reading, self()})
        receive(do: (:go_on -> :ok))
      end)

      send(context.init, :go_on)
      assert Task.await(context.adding) == :ok
      assert_receive {:reading, reader}
      # The second one is ready, too. What plugins say now would wait for the Tape.
      assert %{put_off: put_off, runtime: %{group: nil}} = :sys.get_state(branch(context))
      assert :queue.any(&match?({:change, _change}, &1), put_off)
      send(reader, :go_on)
      assert Task.await_many(removing) == [:ok, :ok]
      assert List.last(lists(context)) == [Step, Brings]
      assert send_and_wait(session, "m1", "hi") == :ok
    end

    test "waits for a plugin that broke, and for what that was asked", context do
      %{session: session} = context

      asked =
        Task.async(fn -> Shifu.append(session, "a1", Entry.custom_recorded("hold", nil)) end)

      assert_receive {:holds, _task}
      Process.exit(plugin(context, Step), :kill)
      await(fn -> match?(%{state: :starting}, Shifu.status(session)) end)
      before = branch(context)

      send(context.init, :go_on)

      await(fn ->
        waiting = :sys.get_state(before).put_off
        :queue.any(&match?({:change, _change}, &1), waiting)
      end)

      # What was going on starts over once that one is back.
      assert_receive {:holds, task}
      send(task, :go_on)
      assert Task.await(asked) == :ok
      assert Task.await(context.adding) == :ok
      assert List.last(lists(context)) == [Step, Counter, {Counter, :b}, Brings]
      assert branch(context) == before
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

    test "the plugin is there also if its process breaks meanwhile", context do
      Process.exit(plugin(context, Counter), :kill)
      send(context.writer, :go_on)
      assert Task.await(context.adding) == :ok
      settled(context, context.session)
      assert lists(context) == [[], [Counter]]
      # It has no processes that the line would wait for.
      assert await(fn -> plugin(context, Counter) end)
      assert send_and_wait(context.session, "m1", "hi") == :ok
      assert Shifu.status(context.session).assigns == %{counted: 1}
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

  # Whether it waits for its next start or is about to be started when that is written.
  for {what, wait} <- [{"waits", 0}, {"starts", 300}] do
    test "a plugin that #{what} again as its removal is written stays away", context do
      session = running(context, [{Step, []}, Counter])
      hold_append(context)
      removing = Task.async(fn -> Shifu.remove_plugin(session, Counter) end)
      assert_receive {:writing, writer}
      plugins = Names.whereis({:plugins, context.id})
      :ok = :sys.suspend(plugins)
      Process.exit(plugin(context, Counter), :kill)
      await(fn -> match?(%{state: :starting}, Shifu.status(session)) end)
      Process.sleep(unquote(wait))
      send(writer, :go_on)
      assert Task.await(removing) == :ok
      :ok = :sys.resume(plugins)

      assert Map.keys(settled(context, session).plugins) == [Step]

      await(fn ->
        match?([Step], Map.keys(:sys.get_state(branch(context)).plugins.processes)) and
          plugin(context, Counter) == nil
      end)
    end
  end

  test "a state that was read for the list from before is read again", context do
    test = self()
    session = running(context, [{Step, []}])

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

    # The plugins start over because the line has to go on without one of them. The new list
    # is read for that, and `init` is asked while the Tape is read for the old one.
    last_try(context, Step)
    Process.exit(plugin(context, Step), :kill)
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
    private = rest(context).runtime.kernel.session.private
    assert private == %{Brings => %{count: 0}, Step => %{}}
  end

  test "a line that goes on without a plugin while it writes does so once that is done",
       context do
    test = self()
    session = running(context, [{Step, []}, Counter])
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    line = branch(context)
    state = fn -> :sys.get_state(line) end

    # The stop is asked for while the list is read, so it is written right after that.
    hold_read(context)
    last_try(context, Step)
    Process.exit(plugin(context, Step), :kill)
    assert_receive {:reading, writer}, 2_000
    hold_append(context, test)
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run) end)
    await(fn -> state.().runtime.storing end)
    send(writer, :go_on)
    assert_receive {:writing, ^writer}, 2_000

    await(fn ->
      is_map_key(state.().plugins.without, step(state.())) and state.().plugins.at == nil
    end)

    assert state.().runtime.storing
    send(writer, :go_on)

    assert Task.await(stop) == :ok
    assert %{broken: [%PluginCrash{plugin: Step}]} = settled(context, session)
    assert branch(context) == line
    assert List.last(types(context)) == :run_finished
    assert Map.keys(rest(context).runtime.kernel.skipped) == [Step]
  end

  defp step(state),
    do: Enum.find(state.plugins.setup.state.config.plugins, &(&1.module == Step))

  defp hold_read(context, test \\ self()) do
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reading, self()})
      receive(do: (:go_on -> :ok))
    end)
  end

  test "a state that was read before the line went on without a plugin is read again", context do
    session = running(context, [{Step, []}, Counter])
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)
    line = branch(context)

    hold_read(context)
    last_try(context, Step)
    Process.exit(plugin(context, Step), :kill)
    assert_receive {:reading, writer}, 2_000

    # The line reads its state as well, with what it knows of its plugins by now.
    GenServer.cast(line, {:storage_failed, :broken})

    await(fn ->
      asked = :gen_server.reqids_to_list(:sys.get_state(line).runtime.requests.asked)
      Enum.any?(asked, &match?({_request, {:storing, _ref}}, &1))
    end)

    send(writer, :go_on)
    settled(context, session)
    assert send_and_wait(session, "m2", "hi") == :ok
    assert branch(context) == line
    assert Map.keys(rest(context).runtime.kernel.skipped) == [Step]
  end

  test "another list that is found while processes start leaves nothing to wait for", context do
    session = running(context, [Counter])
    _state = rest(context)
    slow = Held.name({Starting, fun: Starting.waits(self())})
    assert Shifu.add_plugin(session, slow) == :ok
    assert_receive {:starting, child}

    [_first, list] = changes(context)
    entry = Entry.plugins_changed(%{list | plugins: [{Counter, []}]})
    at = {"main", 3}

    :ok =
      Tape.append(context.tape, "main", 2, [Entry.put_position(entry, at, DateTime.utc_now())])

    # Now the Tape is read again.
    FaultyTape.break(context.faults, :append, :error)
    assert {:error, _reason} = send_and_wait(session, "m1", "hi")

    await(fn -> not is_map_key(:sys.get_state(branch(context)).plugins.has, Starting) end)
    send(child, :go_on)
    adding = Task.async(fn -> Shifu.add_plugin(session, Echo) end)
    assert Task.yield(adding, 2_000) == {:ok, :ok}
    assert %{plugins: %{Echo => :running}} = settled(context, session)
    assert plugin(context, Starting) == nil
  end

  test "another list that is found on the Tape is the one that counts", context do
    session = running(context, [Counter])
    [list] = changes(context)

    # As if it had still been on its way when the list was read.
    entry = Entry.plugins_changed(%{list | plugins: [{Counter, [as: :b]}]})
    {:ok, %{"main" => [_first]}} = Tape.read(context.tape)
    at = {"main", 2}

    :ok =
      Tape.append(context.tape, "main", 1, [Entry.put_position(entry, at, DateTime.utc_now())])

    # Now the Tape is read again.
    FaultyTape.break(context.faults, :append, :error)
    assert {:error, _reason} = send_and_wait(session, "m1", "hi")
    await(fn -> Map.keys(Shifu.status(session).plugins) == [{Counter, :b}] end)
    settled(context, session)
    assert send_and_wait(session, "m1", "hi") == :ok
    assert plugin(context, Counter) == nil
  end

  test "a plugin that breaks on the Tape keeps the list as it is", context do
    broken = :counters.new(1, [])

    break = fn state, entry ->
      if entry.type == :input_received and :counters.get(broken, 1) == 1, do: raise("oops")
      state
    end

    session = running(context, [Held.name({Step, on_crash: :fail_run, apply_entry: break})])
    :ok = send_and_wait(session, "m1", "hi")
    :counters.add(broken, 1, 1)
    kill(context, :branch)
    await(fn -> match?(%{broken: [_one]}, Shifu.status(session)) end)

    adding = Task.async(fn -> Shifu.add_plugin(session, Counter) end)
    for _try <- 1..5, do: next_try(context)
    assert {:error, %PluginCrash{plugin: Step}} = Task.await(adding)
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
        killer = spawn_link(fn -> kill_at_random(context, 5) end)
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

    # The supervisors give up after more than 3 restarts in 5 seconds, and a plugin is
    # started again up to 5 times in a row.
    defp kill_at_random(context, kills) do
      [:agent, :agent, :plugin, :plugin, :branch, :branch]
      |> Enum.shuffle()
      |> Enum.take(kills)
      |> Enum.each(fn part ->
        Process.sleep(:rand.uniform(12) - 1)
        pid = await(fn -> part(context, part) end)
        Process.exit(pid, :kill)
        await(fn -> part(context, part) != pid end)
      end)
    end

    defp part(context, :plugin), do: plugin(context, Counter)
    defp part(context, part), do: Names.whereis({part, context.id})
  end
end
