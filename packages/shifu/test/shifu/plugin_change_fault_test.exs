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

    test "a new thread keeps the old list, and whoever waits hears that", context do
      monitor = Process.monitor(context.init)
      kill(context, :thread)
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
    way = start_supervised!({Agent, fn -> :break end}, id: make_ref())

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
    await(fn -> not :queue.is_empty(:sys.get_state(thread(context)).runtime.asked) end)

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
          await(fn -> :queue.len(:sys.get_state(thread(context)).plugins.queue) == count end)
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
      assert %{runtime: %{group: nil, asked: asked}} = :sys.get_state(thread(context))
      assert :queue.any(&match?(%{about: {:change, _change}}, &1), asked)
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
      before = thread(context)

      send(context.init, :go_on)

      await(fn ->
        waiting = :sys.get_state(before).runtime.asked
        :queue.any(&match?(%{about: {:change, _change}}, &1), waiting)
      end)

      # What was going on starts over once that one is back.
      assert_receive {:holds, task}
      send(task, :go_on)
      assert Task.await(asked) == :ok
      assert Task.await(context.adding) == :ok
      assert List.last(lists(context)) == [Step, Counter, {Counter, :b}, Brings]
      assert thread(context) == before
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

    test "a new thread doesn't know whether it is there", context do
      kill(context, :thread)
      assert {:error, _reason} = Task.await(context.adding)
      status = settled(context, context.session)
      assert Map.keys(status.plugins) == List.last(lists(context))
    end
  end

  test "a new thread goes by the Tape, which has the new list", context do
    session = running(context, [])
    FaultyTape.after_group(context.faults, 1, fn -> Process.exit(self(), :kill) end)
    assert {:error, _reason} = Shifu.add_plugin(session, Counter)
    assert lists(context) == [[], [Counter]]

    await(fn -> match?(%{plugins: %{Counter => :no_processes}}, Shifu.status(session)) end)
    assert Shifu.add_plugin(session, {Counter, as: :b}) == :ok
    assert length(lists(context)) == 3
  end

  test "a call is denied if its tool is gone by the time that it can start", context do
    run = fn _args, _context -> {:ok, "ran"} end
    tools = {Shifu.Toolbox, tools: %{"a" => [run: run]}}
    session = running(context, [Shifu.StaysOpen, Held.name(tools)])
    :ok = send_and_wait(session, "m1", "hi")
    _state = rest(context)

    # As while processes change: no call starts. Whether that or the change of the tools is
    # through first is up to chance otherwise.
    :sys.replace_state(thread(context), &put_in(&1.runtime.holding?, true))
    :ok = push_and_wait(session, {:call, "a", %{}}, id: "c1")
    assert outcomes(context) == []

    :sys.replace_state(thread(context), fn state ->
      state = put_in(state.runtime.calls.config.tools, %{})
      put_in(state.runtime.holding?, false)
    end)

    :ok = Shifu.append(session, "n1", Entry.custom_recorded("note", nil))
    await(fn -> match?([{_id, :denied, :not_registered}], outcomes(context)) end)
  end

  test "a plugin that breaks as its removal is written stays away", context do
    session = running(context, [{Step, []}, Counter])
    hold_append(context)
    removing = Task.async(fn -> Shifu.remove_plugin(session, Counter) end)
    assert_receive {:writing, line}
    plugins = Names.whereis({:plugins, context.id})
    :ok = :sys.suspend(plugins)
    Process.exit(plugin(context, Counter), :kill)
    await_mail(line)
    send(line, :go_on)
    assert Task.await(removing) == :ok
    :ok = :sys.resume(plugins)

    assert Map.keys(settled(context, session).plugins) == [Step]

    await(fn ->
      match?([Step], Map.keys(:sys.get_state(thread(context)).plugins.processes)) and
        plugin(context, Counter) == nil
    end)
  end

  test "a list that was written though nobody heard of it counts for a plugin less", context do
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
      :ok = Tape.Memory.append(id, line, expected, entries, Keyword.take(opts, [:server]))
      exit(:timeout)
    end)

    # Nor does the line find it before the plugins start over.
    hold_read(context)

    # They do because the line has to go on without one of them.
    last_try(context, Step)
    send(first, :go_on)
    assert_receive {:writing, writer}
    Process.exit(plugin(context, Step), :kill)
    send(writer, :go_on)
    assert_receive {:reading, reader}
    assert {:error, _reason} = Task.await(adding)
    send(reader, :go_on)
    assert_receive {:init, second}
    send(second, :go_on)

    settled(context, session)
    private = rest(context).runtime.kernel.session.private
    assert private == %{Brings => %{count: 0}, Step => %{}}
  end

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
    line = thread(context)

    hold_read(context)
    last_try(context, Step)
    Process.exit(plugin(context, Step), :kill)
    assert_receive {:reading, list}

    # The line reads its state as well, with what it knows of its plugins by now.
    hold_read(context)
    :ok = outdate(context)
    assert_receive {:reading, state}
    send(list, :go_on)
    await(fn -> :sys.get_state(line).runtime.outdated? end)

    send(state, :go_on)
    settled(context, session)
    assert send_and_wait(session, "m2", "hi") == :ok
    assert thread(context) == line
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
    :ok = outdate(context)

    await(fn -> not is_map_key(:sys.get_state(thread(context)).plugins.has, Starting) end)
    send(child, :go_on)
    settled(context, session)
    adding = Task.async(fn -> Shifu.add_plugin(session, Echo) end)
    assert Task.yield(adding, 2_000) == {:ok, :ok}
    # The list is on the Tape before the processes of the new plugin are up.
    # The Session stays :ready meanwhile, so wait for the plugin itself.
    await(fn -> match?(%{plugins: %{Echo => :running}}, Shifu.status(session)) end)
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
    kill(context, :thread)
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
        session = running(context, [Counter])
        :ok = send_and_wait(session, "m1", "hi")
        killer = spawn_link(fn -> kill_at_random(context, 5) end)
        monitor = Process.monitor(killer)

        for change <- @changes do
          Process.sleep(:rand.uniform(8) - 1)
          _reply = make(session, change)
        end

        assert_receive {:DOWN, ^monitor, :process, ^killer, _reason}, 1_000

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

    # The supervisors give up after more than 10 restarts in 5 seconds, and a plugin is
    # started again up to 5 times in a row.
    defp kill_at_random(context, kills) do
      [:plugin, :plugin, :thread, :thread, :thread, :thread]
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
