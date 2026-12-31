defmodule Shifu.LimitsTest do
  # Every retry has a limit, and somebody learns of it.
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog
  import Shifu.Plugin, only: [call: 2]

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.PluginCrash
  alias Shifu.Tape

  defmodule Guard do
    use Shifu.Scripted
  end

  defmodule Bot do
    use Shifu.Scripted, only: [:propose]
  end

  defmodule Unmarked do
    use Shifu.Plugin

    @impl Shifu.Plugin
    def check_entry(_session, _entry), do: :ok
  end

  defp switch(on?) do
    {:ok, switch} = Agent.start_link(fn -> on? end)
    switch
  end

  defp set(switch, on?), do: Agent.update(switch, fn _before -> on? end)

  # Breaks on what `on` says, as long as the switch is on.
  defp breaks(switch, on) do
    fn _session, entry ->
      if on.(entry) and Agent.get(switch, & &1), do: raise("oops")
      :ok
    end
  end

  defp call_of?(entry, tool), do: entry.type == :call_requested and entry.data.tool == tool
  defp input?(entry), do: entry.type == :input_received

  # Proposes the call until it is written, and ends the Run once it is done.
  defp once(tool) do
    fn session ->
      cond do
        session.run == nil or Shifu.Plugin.busy?(session) -> :pass
        session.calls == %{} -> {:ok, [call(tool, %{})]}
        true -> {:ok, [Shifu.Plugin.run_finished()]}
      end
    end
  end

  defp tools(test) do
    run = fn _args, _context ->
      send(test, :ran)
      {:ok, :fine}
    end

    %{"delete_files" => [run: run], "lint" => [run: run]}
  end

  defp guarded(context, mark, switch, on \\ &call_of?(&1, "delete_files")) do
    plugins = [
      {Guard, on_crash: mark, check_entry: breaks(switch, on)},
      {Bot, propose: once("delete_files")}
    ]

    session = start(context, plugins: plugins, toolbox: tools(self()))
    :ok = Shifu.subscribe(session)
    session
  end

  defp notices do
    receive do
      {:shifu, _id, {:notice, notice}} -> [notice | notices()]
      {:shifu, _id, {:entry, _entry}} -> notices()
    after
      0 -> []
    end
  end

  defp crashes(notices), do: for({:plugin_crashed, crash} <- notices, do: crash)
  defp ended(context), do: for(%{type: :run_finished, data: data} <- entries(context), do: data)

  # As many as there are, after the first one.
  defp all_tries(context), do: for(_try <- 1..5, do: next_try(context))

  describe "a plugin that keeps breaking" do
    test "is skipped after five more tries, if it may be", context do
      session = guarded(context, :skip, switch(true))
      :ok = send_and_wait(session, "m1", "clean up")
      _state = rest(context)

      for _try <- 1..4, do: next_try(context)
      # Whatever was told before that is here then.
      assert [%PluginCrash{plugin: Guard}] = Shifu.status(session).broken
      assert [%PluginCrash{about: {:call_requested, "delete_files"}} | _more] = crashes(notices())
      refute_received :ran

      _state = next_try(context)
      assert_receive :ran
      await(fn -> ended(context) == [%{reason: :done, meta: %{}}] end)
      told = notices()
      assert length(crashes(told)) == 1
      assert {:plugin_failed, Guard} in told
      assert [%PluginCrash{plugin: Guard}] = Shifu.status(session).broken

      # Nobody asks it any more.
      assert send_and_wait(session, "m2", "again") == :ok
      assert_receive :ran
      assert crashes(notices()) == []
    end

    test "makes the Run fail, if it guards something, and is asked again after that", context do
      switch = switch(true)
      session = guarded(context, :fail_run, switch)
      :ok = send_and_wait(session, "m1", "clean up")
      _state = rest(context)
      all_tries(context)

      failed = %{reason: :plugin_failed, meta: %{error: {:plugin_crashed, Guard}}}
      await(fn -> ended(context) == [failed] end)
      assert types(context) == [:input_received, :stop_requested, :run_finished]
      assert {:plugin_failed, Guard} in notices()
      assert %{state: :ready, run: nil} = Shifu.status(session)
      refute_received :ran

      # It still breaks, and gets all of its tries once more.
      :ok = send_and_wait(session, "m2", "again")
      _state = rest(context)
      for _try <- 1..4, do: next_try(context)
      assert ended(context) == [failed]
      _state = next_try(context)
      await(fn -> ended(context) == [failed, failed] end)

      set(switch, false)
      :ok = send_and_wait(session, "m3", "once more")
      assert_receive :ran
      await(fn -> match?([_first, _second, %{reason: :done}], ended(context)) end)
      assert Shifu.status(session).broken == []
    end

    test "is asked again with growing pauses, for about six seconds", context do
      session = guarded(context, :fail_run, switch(true))
      started = System.monotonic_time(:millisecond)
      :ok = send_and_wait(session, "m1", "clean up")
      assert_receive {:shifu, _id, {:notice, {:plugin_failed, Guard}}}, 10_000
      assert System.monotonic_time(:millisecond) - started >= 6_200
      assert length(crashes(notices())) == 6
    end

    test "is counted for each kind of entry by itself", context do
      switch = switch(true)
      broken = fn entry -> call_of?(entry, "delete_files") or input?(entry) end
      plugins = [{Guard, on_crash: :fail_run, check_entry: breaks(switch, broken)}]
      session = start(context, plugins: plugins, toolbox: tools(self()))
      :ok = Shifu.subscribe(session)

      for n <- 1..5 do
        assert {:error, %PluginCrash{}} = send_and_wait(session, "m#{n}", "hi")
        assert {:error, %PluginCrash{}} = Shifu.call(session, "delete_files", %{}, id: "d#{n}")
        # Whatever else goes well changes nothing.
        assert Shifu.call(session, "lint", %{}, id: "l#{n}") == :ok
        _state = next_try(context)
      end

      assert length(crashes(notices())) == 10
      set(switch, false)
      assert send_and_wait(session, "m6", "hi") == :ok
      set(switch, true)
      _state = next_try(context)
      # The input had worked, so this is the first time again.
      assert {:error, %PluginCrash{}} = send_and_wait(session, "m7", "hi")
      assert [%PluginCrash{about: :input_received}] = crashes(notices())
      assert {:error, %PluginCrash{}} = Shifu.call(session, "delete_files", %{}, id: "d6")
      assert {:plugin_failed, Guard} in notices()
    end

    test "gets no try taken away by what happens before the next one is due", context do
      plugins = [{Guard, on_crash: :skip, check_entry: breaks(switch(true), &input?/1)}]
      session = start(context, plugins: plugins)
      :ok = Shifu.subscribe(session)

      for n <- 1..20,
          do: assert({:error, %PluginCrash{}} = send_and_wait(session, "m#{n}", "hi"))

      told = notices()
      assert length(crashes(told)) == 20
      refute {:plugin_failed, Guard} in told
    end

    test "has no Run to fail without one, and whoever sends something is told", context do
      switch = switch(true)
      plugins = [{Guard, on_crash: :fail_run, check_entry: breaks(switch, &input?/1)}]
      session = start(context, plugins: plugins)
      :ok = Shifu.subscribe(session)

      for n <- 1..8 do
        assert {:error, %PluginCrash{}} = send_and_wait(session, "m#{n}", "hi")
        _state = next_try(context)
      end

      assert Enum.count(notices(), &(&1 == {:plugin_failed, Guard})) == 1
      assert types(context) == []
      # Nobody is asked again by itself.
      assert rest(context).runtime.later == nil

      set(switch, false)
      assert send_and_wait(session, "m9", "hi") == :ok
    end

    test "on a result makes the Run fail, which says that there was one", context do
      session = guarded(context, :fail_run, switch(true), &(&1.type == :call_finished))
      :ok = send_and_wait(session, "m1", "clean up")
      assert_receive :ran
      _state = rest(context)
      all_tries(context)
      await(fn -> match?([%{reason: :plugin_failed}], ended(context)) end)
      denied = Enum.find(entries(context), &(&1.type == :call_finished))
      assert %{outcome: :result_denied, value: %{was: :ok}} = denied.data
      assert Enum.any?(notices(), &match?({:unchecked_result, _id, {:ok, :fine}}, &1))
    end

    test "on what is on the Tape already is skipped, and the others catch up", context do
      break = fn state, entry ->
        if entry.type == :stop_requested, do: raise("oops"), else: state
      end

      plugins = [
        {Guard, on_crash: :skip, apply_entry: break},
        {Guard, as: :seen, apply_entry: &Shifu.Plugin.assign(&1, :seen, &2.type)}
      ]

      session = start(context, plugins: plugins)
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.stop(session, "s1", :run)
      _state = rest(context)
      assert %{behind: behind} = Shifu.status(session)
      assert behind > 0
      all_tries(context)

      await(fn ->
        match?(%{behind: 0, assigns: %{seen: :run_finished}}, Shifu.status(session))
      end)

      assert send_and_wait(session, "m2", "hi") == :ok
    end

    test "on what is on the Tape already makes the Run fail, if it guards something", context do
      input =
        Entry.put_position(Entry.input_received("m1", "hi"), {"main", 1}, DateTime.utc_now())

      :ok = Tape.append(context.tape, "main", 0, [input])
      switch = switch(true)

      apply = fn session, entry ->
        if input?(entry) and Agent.get(switch, & &1), do: raise("oops"), else: session
      end

      session = start(context, plugins: [{Guard, on_crash: :fail_run, apply_entry: apply}])
      :ok = Shifu.subscribe(session)
      _state = rest(context)
      # What is sent meanwhile waits.
      input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
      for _try <- 1..4, do: next_try(context)
      assert [%PluginCrash{callback: :apply_entry}] = Shifu.status(session).broken
      assert types(context) == [:input_received]
      assert Task.yield(input, 0) == nil

      :ok = try_now(branch(context))
      assert {:error, %PluginCrash{plugin: Guard}} = Task.await(input)
      await(fn -> match?([%{reason: :plugin_failed}], ended(context)) end)
      _state = rest(context)
      assert %{run: nil, position: {"main", 4}, behind: 4} = Shifu.status(session)
      assert Enum.count(notices(), &(&1 == {:plugin_failed, Guard})) == 1

      # It has one try for each thing that happens, and nobody waits for more.
      assert {:error, %PluginCrash{}} = send_and_wait(session, "m3", "hi")
      set(switch, false)
      assert send_and_wait(session, "m4", "hi") == :ok
      assert %{behind: 0, broken: []} = Shifu.status(session)
    end

    test "stays skipped when the Tape is read again, until it is configured anew", context do
      switch = switch(true)
      session = guarded(context, :skip, switch, &input?/1)

      for n <- 1..6 do
        assert {:error, %PluginCrash{}} = send_and_wait(session, "m#{n}", "hi")
        _state = next_try(context)
      end

      assert {:plugin_failed, Guard} in notices()
      assert send_and_wait(session, "m7", "hi") == :ok
      await(fn -> ended(context) != [] end)

      # The storage fails once.
      _state = rest(context)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, _reason} = send_and_wait(session, "m8", "hi")
      await(fn -> send_and_wait(session, "m8", "hi") == :ok end)

      # Its process starts again.
      _next = crash_plugin(context, Guard)
      await(fn -> send_and_wait(session, "m9", "hi") == :ok end)
      assert [%PluginCrash{callback: nil}] = crashes(notices())
      assert [%PluginCrash{plugin: Guard}] = Shifu.status(session).broken

      # Another plugin comes along.
      :ok = Shifu.add_plugin(session, {Bot, as: :new})
      assert send_and_wait(session, "m9b", "hi") == :ok
      assert [%PluginCrash{plugin: Guard}] = Shifu.status(session).broken

      set(switch, false)

      :ok =
        Shifu.update_plugin(
          session,
          Guard,
          Held.name(check_entry: breaks(switch, &(&1.type == :input_received)))
        )

      await(fn -> Shifu.status(session)[:broken] == [] end)
      set(switch, true)
      await(fn -> match?({:error, %PluginCrash{}}, send_and_wait(session, "m10", "hi")) end)
    end

    test "fails the Run also after a restart in between", context do
      at = DateTime.utc_now()
      input = Entry.put_position(Entry.input_received("m1", "hi"), {"main", 1}, at)
      stop = Entry.put_position(Entry.stop_failed(Guard), {"main", 2}, at)
      :ok = Tape.append(context.tape, "main", 0, [input, stop])
      start(context)
      await(fn -> ended(context) != [] end)

      assert [%{reason: :plugin_failed, meta: %{error: {:plugin_crashed, Guard}}}] =
               ended(context)
    end
  end

  describe "a plugin that keeps breaking on a fork" do
    defp forking(context, on) do
      plugins = [{Guard, on_crash: :fail_run, check_entry: breaks(switch(true), on)}]

      session =
        start(context, plugins: plugins ++ Forked.plugins(), toolbox: Forked.toolbox(self()))

      :ok = Shifu.fork(session, "run delete_files", id: "f1")
      await(fn -> Forked.name(context, "f1") end)
      %{context | id: Names.line(context.id, Forked.name(context, "f1"))}
    end

    defp try_on_fork(line) do
      await(fn -> branch(line) != nil end)
      await(fn -> :sys.get_state(branch(line)).runtime.tries != %{} end)

      # It is gone after the last one.
      for _try <- 1..5, pid = branch(line) do
        try_now(pid)
        Process.sleep(20)
      end
    end

    for {what, type} <- [{"its Run", :call_requested}, {"what it is told", :input_received}] do
      test "on #{what} has the call that opened it fail", context do
        line =
          forking(context, fn entry ->
            entry.type == unquote(type) and entry.data[:tool] != "fork"
          end)

        try_on_fork(line)
        await(fn -> Forked.outcome(context, "f1") end)
        assert Forked.outcome(context, "f1") == {:error, {:plugin_crashed, Guard}}
        assert %{state: :ready} = Shifu.status(Shifu.thread(context.id))
      end
    end
  end

  test "a fork whose plugin can't be had after a restart has its call fail", context do
    switch = switch(false)
    opts = [plugins: Forked.plugins(), toolbox: Forked.toolbox(self())]
    session = start(context, opts)
    guard = {Guard, on_crash: :fail_run, init: init(switch)}
    toolbox = {Shifu.Toolbox, tools: Forked.toolbox(self())}
    own = Held.name([guard, Shifu.DefaultLoop, toolbox])
    :ok = Shifu.fork(session, "wait here", id: "f1", plugins: own)
    assert_receive {:waiting, "here", _model, _context}, 2_000

    :ok = Shifu.close_session(context.id)
    set(switch, true)
    start_again(context, opts)
    await(fn -> Forked.outcome(context, "f1") end, 1_200)
    assert Forked.outcome(context, "f1") == {:error, {:plugin_crashed, Guard}}
  end

  describe "a storage that doesn't work" do
    # As if that went on for so long already.
    defp earlier(context, ms) do
      :sys.replace_state(pid(context), fn %{down: {since, last}} = agent ->
        %{agent | down: {since - ms, last - 10}}
      end)
    end

    defp keep_breaking(context, callback),
      do: for(_time <- 1..200, do: FaultyTape.break(context.faults, callback, :error))

    test "for a minute ends the Session, and whoever follows it hears why", context do
      session = start(context)
      :ok = Shifu.subscribe(session)
      {:ok, ref} = Shifu.monitor_session(context.id)

      log =
        capture_log(fn ->
          keep_breaking(context, :append)
          assert {:error, :broken} = send_and_wait(session, "m1", "hi")
          _down = earlier(context, 59_000)
          await(fn -> match?({:error, _reason}, send_and_wait(session, "m1", "hi")) end)
          assert Process.alive?(Names.whereis({:session, context.id}))
          refute_received {:shifu, _id, {:notice, {:session_failed, _reason}}}

          _down = earlier(context, 1_000)
          await(fn -> send_and_wait(session, "m1", "hi") not in [{:error, :rebuilding}] end)
          assert_receive {:shifu, _id, {:notice, {:session_failed, {:storage, :broken}}}}, 2_000
          assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}, 2_000
        end)

      assert log =~ "is given up: {:storage, :broken}"
      assert Shifu.monitor_session(context.id) == {:error, :not_found}
    end

    test "is one that can't be read, too", context do
      session = start(context)
      :ok = Shifu.subscribe(session)
      keep_breaking(context, :read)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, :broken} = send_and_wait(session, "m1", "hi")
      _down = earlier(context, 60_000)
      assert_receive {:shifu, _id, {:notice, {:session_failed, {:storage, _reason}}}}, 2_000
    end

    test "works again once a group is written, or after a while without an error", context do
      session = start(context)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, :broken} = send_and_wait(session, "m1", "hi")
      assert {_since, _last} = :sys.get_state(pid(context)).down
      await(fn -> send_and_wait(session, "m1", "hi") == :ok end)
      assert :sys.get_state(pid(context)).down == nil

      FaultyTape.break(context.faults, :append, :error)
      assert {:error, :broken} = send_and_wait(session, "m2", "hi")
      _state = rest(context)

      FaultyTape.break(context.faults, :append, :error)

      # Longer than one request may take, and 15 seconds.
      :sys.replace_state(pid(context), fn %{down: {since, last}} = agent ->
        %{agent | down: {since - 100_000, last - 21_000}}
      end)

      await(fn -> send_and_wait(session, "m2", "hi") == {:error, :broken} end)
      {since, last} = :sys.get_state(pid(context)).down
      assert last - since < 1_000
      await(fn -> send_and_wait(session, "m2", "hi") == :ok end)
    end

    test "hasn't worked in between if it takes as long as it may for one request", context do
      {FaultyTape, opts} = context.storage
      session = start(%{context | storage: {FaultyTape, [timeout: 10_000] ++ opts}})

      FaultyTape.break(context.faults, :append, :error)
      assert {:error, :broken} = send_and_wait(session, "m1", "hi")
      _state = rest(context)
      FaultyTape.break(context.faults, :append, :error)

      # More than 15 seconds, but not more than that and what the adapter may take.
      :sys.replace_state(pid(context), fn %{down: {since, last}} = agent ->
        %{agent | down: {since - 21_000, last - 21_000}}
      end)

      await(fn -> send_and_wait(session, "m1", "hi") == {:error, :broken} end)
      {since, last} = :sys.get_state(pid(context)).down
      assert last - since >= 21_000
    end

    test "is noticed also if it may take as long as it wants", context do
      {FaultyTape, opts} = context.storage
      session = start(%{context | storage: {FaultyTape, [timeout: :infinity] ++ opts}})

      for _time <- 1..2 do
        FaultyTape.break(context.faults, :append, :error)
        await(fn -> send_and_wait(session, "m1", "hi") == {:error, :broken} end)
      end

      assert {_since, _last} = :sys.get_state(pid(context)).down
    end
  end

  describe "init that keeps breaking after a restart" do
    # Works at the start of the Session, and as long as the switch is off.
    defp init(switch) do
      fn _thread -> if Agent.get(switch, & &1), do: raise("no connection"), else: %{} end
    end

    defp restart_line(context) do
      line = Names.whereis({:branch_supervisor, context.id})
      Process.exit(line, :kill)
      await(fn -> Names.whereis({:branch_supervisor, context.id}) not in [nil, line] end)
    end

    defp broken(context, plugins, switch) do
      session = start(context, plugins: plugins)
      :ok = Shifu.subscribe(session)
      {:ok, ref} = Shifu.monitor_session(context.id)
      set(switch, true)
      restart_line(context)
      {session, ref}
    end

    test "is told each time, and the Session goes on without the plugin", context do
      switch = switch(false)
      {session, _ref} = broken(context, [{Guard, init: init(switch)}, {Bot, []}], switch)
      assert_receive {:shifu, _id, {:notice, {:plugin_failed, Guard}}}, 10_000

      told = notices()
      crash = %PluginCrash{plugin: Guard, callback: :init, reason: nil}
      assert [_1, _2, _3, _4, _5, _6] = crashes(told)
      assert Enum.all?(crashes(told), &(%{&1 | reason: nil, stacktrace: []} == crash))

      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert send_and_wait(session, "m1", "hi") == :ok
      assert [%PluginCrash{plugin: Guard, callback: :init}] = Shifu.status(session).broken

      # The next start of the line asks it again.
      set(switch, false)
      restart_line(context)
      await(fn -> match?(%{state: :ready, broken: []}, Shifu.status(session)) end)
    end

    test "ends the Session if the plugin guards something", context do
      switch = switch(false)
      plugins = [{Guard, on_crash: :fail_run, init: init(switch)}]
      {_session, ref} = broken(context, plugins, switch)
      failed = {:session_failed, {:plugin_crashed, Guard}}
      assert_receive {:shifu, _id, {:notice, ^failed}}, 10_000
      assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}, 2_000
      assert {:plugin_failed, Guard} in notices()
    end

    test "ends the Session also if the agent is gone just then", context do
      session = start(context)
      _state = rest(context)

      # As it is after the last try, with what it said then lost.
      :sys.replace_state(branch(context), fn branch ->
        put_in(branch.plugins.given_up, {:gone, {:plugin_crashed, Guard}})
      end)

      {:ok, ref} = Shifu.monitor_session(session)
      log = capture_log(fn -> lost_agent(context, ref) end)
      assert log =~ "is given up: {:plugin_crashed, #{inspect(Guard)}}"
    end

    defp lost_agent(context, ref) do
      Process.exit(pid(context), :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}, 2_000
    end

    test "ends the Session if another plugin can't do without it", context do
      switch = switch(false)
      tool = %Shifu.Tool{name: "t", input_schema: %{}, run: fn _args, _context -> {:ok, 1} end}
      brings = fn thread -> Map.put(init(switch).(thread), :tools, [tool]) end
      needs = fn _thread -> %{required_tools: ["t"]} end
      plugins = [{Guard, init: brings}, {Bot, init: needs}]
      {_session, _ref} = broken(context, plugins, switch)
      assert_receive {:shifu, _id, {:notice, {:plugin_failed, Guard}}}, 10_000
      failed = {:session_failed, {:missing_tool, "t", Bot}}
      assert_receive {:shifu, _id, {:notice, ^failed}}, 10_000
    end

    test "doesn't count a Tape that can't be read, which has a limit of its own", context do
      switch = switch(false)
      session = start(context, plugins: [{Guard, init: init(switch)}])
      for _time <- 1..3, do: FaultyTape.break(context.faults, :read, :error)
      restart_line(context)
      await(fn -> match?(%{state: :ready}, Shifu.status(session)) end)
      assert send_and_wait(session, "m1", "hi") == :ok
    end
  end

  test "a plugin that checks entries says whether it may be skipped, or there is a warning",
       context do
    log = fn plugins -> capture_log(fn -> start(context, plugins: plugins) end) end
    assert log.([Unmarked]) =~ "Unmarked checks or revises entries"
    :ok = Shifu.close_session(context.id)
    refute log.([{Unmarked, on_crash: :skip}]) =~ "LimitsTest.Unmarked checks"
    :ok = Shifu.close_session(context.id)
    refute log.([Guard]) =~ "LimitsTest.Guard checks"

    session = context.id
    added = capture_log(fn -> :ok = Shifu.add_plugin(session, {Unmarked, as: :new}) end)
    assert added =~ "Unmarked, :new} checks or revises entries"
  end
end
