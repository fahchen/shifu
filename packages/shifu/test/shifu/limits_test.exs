defmodule Shifu.LimitsTest do
  # Every retry has a limit, and somebody learns of it.
  use Shifu.SessionCase, async: true

  import ExUnit.CaptureLog
  import Shifu.Plugin, only: [call: 2, custom: 2]

  alias Shifu.Caller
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
    start_supervised!({Agent, fn -> on? end}, id: make_ref())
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

  # Proposes the call until it is written.
  defp once(tool) do
    fn session ->
      if session.run != nil and session.calls == %{},
        do: {:ok, [call(tool, %{})]},
        else: :pass
    end
  end

  # The answer comes as a message.
  defp delete(session, id) do
    test = self()

    spawn_link(fn ->
      send(test, {:reply, id, push_and_wait(session, {:call, "delete_files", %{}}, id: id)})
    end)

    assert_receive {:shifu, _id, {:notice, {:plugin_crashed, _crash}}}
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

  defp ended(context),
    do:
      for(
        %{type: :run_finished, data: data} <- entries(context),
        do: Map.take(data, [:status, :reason])
      )

  describe "a plugin that keeps breaking" do
    test "is skipped after five more tries, if it may be", context do
      session = guarded(context, :skip, switch(true))
      :ok = send_and_wait(session, "m1", "clean up")
      more_tries(context, 4)
      # Whatever was told before that is here then.
      assert [%PluginCrash{plugin: Guard}] = Shifu.status(session).broken
      assert [%PluginCrash{about: {:call_requested, "delete_files"}} | _more] = crashes(notices())
      refute_received :ran

      _state = next_try(context)
      assert_receive :ran
      await(fn -> ended(context) == [%{status: :completed, reason: nil}] end)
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
      more_tries(context)

      failed = %{status: :failed, reason: {:plugin_crashed, Guard}}
      await(fn -> ended(context) == [failed] end)
      assert types(context) == [:run_started, :input_received, :run_finished]
      told = notices()
      assert {:plugin_failed, Guard} in told
      assert length(crashes(told)) == 6
      assert %{state: :ready, run: nil} = Shifu.status(session)
      refute_received :ran

      # It still breaks, and gets all of its tries once more.
      :ok = send_and_wait(session, "m2", "again")
      more_tries(context, 4)
      assert ended(context) == [failed]
      _state = next_try(context)
      await(fn -> ended(context) == [failed, failed] end)

      set(switch, false)
      :ok = send_and_wait(session, "m3", "once more")
      assert_receive :ran
      await(fn -> match?([_first, _second, %{status: :completed}], ended(context)) end)
      assert Shifu.status(session).broken == []
    end

    test "on the calls of one tool is given up for those only", context do
      switch = switch(true)
      on = &call_of?(&1, "delete_files")
      plugins = [{Guard, on_crash: :fail_run, check_entry: breaks(switch, on)}]
      session = start(context, plugins: plugins, toolbox: tools(self()))
      :ok = Shifu.subscribe(session)

      delete(session, "d1")
      more_tries(context)
      assert_receive {:reply, "d1", {:error, %PluginCrash{about: {:call_requested, _tool}}}}
      assert {:plugin_failed, Guard} in notices()

      # Whatever else is sent goes well, and what broke gets all of its tries again.
      assert send_and_wait(session, "m1", "hi") == :ok
      assert push_and_wait(session, {:call, "lint", %{}}, id: "l1") == :ok
      assert Shifu.status(session).broken == []

      delete(session, "d2")
      more_tries(context, 4)
      refute_received {:reply, "d2", _error}
      set(switch, false)
      _state = next_try(context)
      assert_receive {:reply, "d2", :ok}
      assert length(crashes(notices())) == 4
    end

    test "gets no try taken away by what is sent before the next one is due", context do
      plugins = [{Guard, on_crash: :skip, check_entry: breaks(switch(true), &input?/1)}]
      session = start(context, plugins: plugins)
      :ok = Shifu.subscribe(session)

      inputs =
        for n <- 1..20 do
          {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m#{n}")
          input
        end

      more_tries(context, 4)
      assert %{queue: 20} = Shifu.status(session)
      told = notices()
      assert length(crashes(told)) == 5
      refute {:plugin_failed, Guard} in told

      _state = next_try(context)
      for input <- inputs, do: assert(Shifu.await_reply(input) == :ok)
      told = notices()
      assert length(crashes(told)) == 1
      assert {:plugin_failed, Guard} in told
    end

    test "has no Run to fail without one, and whoever sends something is told", context do
      switch = switch(true)
      plugins = [{Guard, on_crash: :fail_run, check_entry: breaks(switch, &input?/1)}]
      session = start(context, plugins: plugins)
      :ok = Shifu.subscribe(session)

      {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
      more_tries(context)
      assert {:error, %PluginCrash{} = crash} = Shifu.await_reply(input)
      assert Enum.count(notices(), &(&1 == {:plugin_failed, Guard})) == 1
      assert types(context) == []
      assert Shifu.status(session).broken == [crash]

      set(switch, false)
      assert send_and_wait(session, "m2", "hi") == :ok
    end

    test "on what to do next without a Run isn't asked until something happens", context do
      switch = switch(false)

      propose = fn _session ->
        if Agent.get(switch, & &1), do: raise("oops"), else: :pass
      end

      wait = fn _args, _context ->
        receive(do: (:go_on -> {:ok, :fine}))
      end

      plugins = [{Guard, on_crash: :fail_run, propose: propose}]
      session = start(context, plugins: plugins, toolbox: %{"wait" => [run: wait]})
      :ok = Shifu.subscribe(session)
      :ok = push_and_wait(session, {:call, "wait", %{}}, id: "c1", background: true)
      _state = rest(context)
      %{calls: calls} = Shifu.status(session)
      [id] = Map.keys(calls)
      set(switch, true)

      happens = [
        fn -> :ok = Shifu.append(session, "a1", custom("note", 1)) end,
        fn -> send(worker(context, id), :go_on) end,
        fn -> send(thread(context), :wake) end,
        fn -> :ok = Shifu.ask_again(session) end
      ]

      for happen <- happens do
        happen.()
        assert_receive {:shifu, _id, {:notice, {:plugin_crashed, _crash}}}
        more_tries(context)
        assert {:plugin_failed, Guard} in notices()
        assert [%PluginCrash{callback: :propose}] = Shifu.status(session).broken
        # Nobody asks it again by itself.
        send(thread(context), :advance)
        _state = rest(context)
        assert notices() == []
      end

      set(switch, false)
      :ok = Shifu.append(session, "a2", custom("note", 2))
      _state = rest(context)
      assert Shifu.status(session).broken == []
    end

    test "on a result makes the Run fail, which says that there was one", context do
      session = guarded(context, :fail_run, switch(true), &(&1.type == :call_finished))
      :ok = send_and_wait(session, "m1", "clean up")
      assert_receive :ran
      more_tries(context)
      await(fn -> match?([%{status: :failed}], ended(context)) end)
      denied = Enum.find(entries(context), &(&1.type == :call_finished))
      assert %{outcome: :result_denied, value: %{was: :ok}} = denied.data
      assert Enum.any?(notices(), &match?({:unchecked_result, _id, {:ok, :fine}}, &1))
      assert Enum.take(types(context), -2) == [:call_finished, :run_finished]
    end

    test "on one result fails the Run before the others get all of their tries", context do
      done = [run: fn _args, _context -> {:ok, :fine} end]
      break = breaks(switch(true), &(&1.type == :call_finished))

      plugins = [
        {Guard, on_crash: :fail_run, check_entry: break},
        {Caller, calls: [{"a", %{}, []}, {"b", %{}, []}]}
      ]

      session = start(context, plugins: plugins, toolbox: %{"a" => done, "b" => done})
      :ok = Shifu.subscribe(session)
      :ok = send_and_wait(session, "m1", "go")
      more_tries(context)
      await(fn -> match?([%{status: :failed}], ended(context)) end)

      outcomes = for %{type: :call_finished, data: data} <- entries(context), do: data.outcome
      assert outcomes == [:result_denied, :result_denied]
      told = notices()
      # Six for the one, and one for the other, which is being stopped by then.
      assert length(crashes(told)) == 7
      assert Enum.count(told, &(&1 == {:plugin_failed, Guard})) == 1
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
      more_tries(context)
      # more_tries only starts the next try. The stop and the end of the Run can
      # be written in either order, so the other plugin has caught up once it has
      # seen whichever of them came last.
      await(fn ->
        status = Shifu.status(session)

        status.behind == 0 and status.assigns[:seen] in [:stop_requested, :run_finished] and
          Enum.any?(status.broken, &(&1.plugin == Guard))
      end)

      assert send_and_wait(session, "m2", "hi") == :ok
    end

    test "on what is on the Tape already makes the Run fail, if it guards something", context do
      at = DateTime.utc_now()
      run = Entry.put_position(Entry.run_started(:model, true), {"main", 1}, at)
      input = Entry.put_position(Entry.input_received("m1", "hi"), {"main", 2}, at)

      :ok = Tape.append(context.tape, "main", 0, [run, input])
      switch = switch(true)

      apply = fn session, entry ->
        if input?(entry) and Agent.get(switch, & &1), do: raise("oops"), else: session
      end

      session =
        start(context,
          plugins: [{Guard, on_crash: :fail_run, apply_entry: apply}]
        )

      :ok = Shifu.subscribe(session)
      _state = rest(context)
      # What is sent meanwhile waits.
      input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
      more_tries(context, 4)
      assert [%PluginCrash{callback: :apply_entry}] = Shifu.status(session).broken
      assert types(context) == [:run_started, :input_received, :run_restarted]
      assert Task.yield(input, 0) == nil

      :ok = try_now(thread(context))
      assert {:error, %PluginCrash{plugin: Guard}} = Task.await(input)
      await(fn -> match?([%{status: :failed}], ended(context)) end)
      _state = rest(context)
      assert %{run: nil, position: {"main", 5}, behind: 5} = Shifu.status(session)
      assert Enum.count(notices(), &(&1 == {:plugin_failed, Guard})) == 1

      # It has one try for each thing that happens, and nobody waits for more.
      assert {:error, %PluginCrash{}} = send_and_wait(session, "m3", "hi")
      # One that goes on would answer the next message, too.
      _state = rest(context)
      set(switch, false)
      assert send_and_wait(session, "m4", "hi") == :ok
      assert %{behind: 0, broken: []} = Shifu.status(session)
    end

    test "stays skipped when the Tape is read again, until it is configured anew", context do
      switch = switch(true)
      session = guarded(context, :skip, switch, &input?/1)

      {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m7")
      more_tries(context)
      assert {:plugin_failed, Guard} in notices()
      assert Shifu.await_reply(input) == :ok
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
      {:ok, _input} = Shifu.push(session, {:user, "hi"}, id: "m10")

      assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %PluginCrash{plugin: Guard}}}}
    end
  end

  describe "a plugin that keeps breaking on a fork" do
    defp forking(context, on) do
      plugins = [{Guard, on_crash: :fail_run, check_entry: breaks(switch(true), on)}]

      session =
        start(context, plugins: plugins ++ Forked.plugins(), toolbox: Forked.toolbox(self()))

      :ok = fork_and_wait(session, "run delete_files", id: "f1")
      await(fn -> Forked.name(context, "f1") end)
      %{context | id: Names.line(context.id, Forked.name(context, "f1"))}
    end

    for {what, type} <- [{"its Run", :call_requested}, {"what it is told", :input_received}] do
      test "on #{what} has the call that opened it fail", context do
        line =
          forking(context, fn entry ->
            entry.type == unquote(type) and entry.data[:tool] != "fork"
          end)

        more_tries_on_fork(line)
        await(fn -> Forked.outcome(context, "f1") end)
        assert Forked.outcome(context, "f1") == {:error, {:plugin_crashed, Guard}}
        assert %{state: :ready} = Shifu.status(Shifu.thread(context.id))
      end
    end
  end

  test "a fork whose plugin can't be had after a restart has its call fail", context do
    switch = switch(false)
    opts = [plugins: Forked.plugins(), toolbox: Forked.toolbox(self()), plugin_restart_delay: 0]
    session = start(context, opts)
    guard = {Guard, on_crash: :fail_run, init: init(switch)}
    toolbox = {Shifu.Toolbox, tools: Forked.toolbox(self())}
    own = Held.name([guard, Shifu.SmallLoop, toolbox])
    :ok = fork_and_wait(session, "wait here", id: "f1", plugins: own)
    assert_receive {:waiting, "here", _model, _context}

    :ok = Shifu.close_session(context.id)
    set(switch, true)
    start_again(context, opts)
    await(fn -> Forked.outcome(context, "f1") end)
    assert Forked.outcome(context, "f1") == {:error, {:plugin_crashed, Guard}}
  end

  describe "a storage that doesn't work" do
    # As if that went on for so long already.
    defp earlier(context, ms) do
      down = fn {since, last} -> {since - ms, last - 10} end
      :sys.replace_state(thread(context), &update_in(&1.runtime.news.down, down))
    end

    defp keep_breaking(context, callback, fault \\ :error),
      do: for(_time <- 1..200, do: FaultyTape.break(context.faults, callback, fault))

    test "with an exception shows only its message in the log", context do
      session = start(context)
      :ok = Shifu.subscribe(session)

      raises = fn _id, _line, _expected, _entries, _opts ->
        raise Shifu.Whisper, seen: "whisper of a storage"
      end

      log =
        capture_log(fn ->
          keep_breaking(context, :append, raises)
          assert {:error, _broken} = send_and_wait(session, "m1", "hi")
          _down = earlier(context, 60_000)
          await(fn -> send_and_wait(session, "m1", "hi") not in [{:error, :storage_down}] end)
          assert_receive {:shifu, _id, {:notice, {:session_failed, {:storage, _reason}}}}
        end)

      broke = "{:error, ** (Shifu.Whisper) it broke}"
      assert log =~ "can't write to the Tape of #{context.id}: #{broke}"
      assert log =~ "#{context.id} is given up: {:storage, #{broke}}"
      refute log =~ "whisper of a storage"
    end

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
          await(fn -> send_and_wait(session, "m1", "hi") not in [{:error, :storage_down}] end)
          assert_receive {:shifu, _id, {:notice, {:session_failed, {:storage, :broken}}}}
          assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}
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
      assert_receive {:shifu, _id, {:notice, {:session_failed, {:storage, _reason}}}}
    end

    test "works again once a group is written, or after a while without an error", context do
      session = start(context)
      FaultyTape.break(context.faults, :append, :error)
      assert {:error, :broken} = send_and_wait(session, "m1", "hi")
      assert {_since, _last} = :sys.get_state(thread(context)).runtime.news.down
      await(fn -> send_and_wait(session, "m1", "hi") == :ok end)
      assert rest(context).runtime.news.down == nil

      FaultyTape.break(context.faults, :append, :error)
      assert {:error, :broken} = send_and_wait(session, "m2", "hi")
      _state = rest(context)

      FaultyTape.break(context.faults, :append, :error)

      # Longer than one request may take, and 15 seconds.
      down = fn {since, last} -> {since - 100_000, last - 21_000} end
      :sys.replace_state(thread(context), &update_in(&1.runtime.news.down, down))

      await(fn -> send_and_wait(session, "m2", "hi") == {:error, :broken} end)
      {since, last} = :sys.get_state(thread(context)).runtime.news.down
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
      down = fn {since, last} -> {since - 21_000, last - 21_000} end
      :sys.replace_state(thread(context), &update_in(&1.runtime.news.down, down))

      await(fn -> send_and_wait(session, "m1", "hi") == {:error, :broken} end)
      {since, last} = :sys.get_state(thread(context)).runtime.news.down
      assert last - since >= 21_000
    end

    test "is noticed also if it may take as long as it wants", context do
      {FaultyTape, opts} = context.storage
      session = start(%{context | storage: {FaultyTape, [timeout: :infinity] ++ opts}})

      for _time <- 1..2 do
        FaultyTape.break(context.faults, :append, :error)
        await(fn -> send_and_wait(session, "m1", "hi") == {:error, :broken} end)
      end

      assert {_since, _last} = :sys.get_state(thread(context)).runtime.news.down
    end
  end

  test "a Session that ends says so once, whatever else goes wrong meanwhile", context do
    session = start(context)
    :ok = Shifu.subscribe(session, %{"main" => 1})
    now = System.monotonic_time(:millisecond)

    :sys.replace_state(thread(context), fn state ->
      put_in(%{state | given_up?: true}.runtime.news.down, {now - 60_000, now})
    end)

    GenServer.cast(thread(context), {:storage_failed, :broken})
    assert %{state: :ready} = Shifu.status(session)
    refute_received {:shifu, _id, _any}
  end

  describe "init that keeps breaking after a restart" do
    # Works at the start of the Session, and as long as the switch is off.
    defp init(switch) do
      fn _thread -> if Agent.get(switch, & &1), do: raise("no connection"), else: %{} end
    end

    defp restart_line(context) do
      old = thread(context)
      Process.exit(old, :kill)
      await(fn -> thread(context) not in [nil, old] end)
    end

    defp broken(context, plugins, switch) do
      session = start(context, plugins: plugins, plugin_restart_delay: 0)
      {:ok, ref} = Shifu.monitor_session(context.id)
      set(switch, true)
      # `init` waits until somebody follows, who has to do so again with the next thread.
      :ok = :sys.suspend(switch)
      restart_line(context)
      :ok = Shifu.subscribe(session)
      :ok = :sys.resume(switch)
      {session, ref}
    end

    test "is told each time, and the Session goes on without the plugin", context do
      switch = switch(false)
      {session, _ref} = broken(context, [{Guard, init: init(switch)}, {Bot, []}], switch)
      assert_receive {:shifu, _id, {:notice, {:plugin_failed, Guard}}}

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
      assert_receive {:shifu, _id, {:notice, ^failed}}
      assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}
      assert {:plugin_failed, Guard} in notices()
    end

    test "ends the Session if another plugin can't do without it", context do
      switch = switch(false)
      tool = %Shifu.Tool{name: "t", input_schema: %{}, run: fn _args, _context -> {:ok, 1} end}
      brings = fn thread -> Map.put(init(switch).(thread), :tools, [tool]) end
      needs = fn _thread -> %{required_tools: ["t"]} end
      plugins = [{Guard, init: brings}, {Bot, init: needs}]
      {_session, _ref} = broken(context, plugins, switch)
      assert_receive {:shifu, _id, {:notice, {:plugin_failed, Guard}}}
      failed = {:session_failed, {:missing_tool, "t", Bot}}
      assert_receive {:shifu, _id, {:notice, ^failed}}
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
