defmodule Shifu.GroupsInSessionTest do
  use Shifu.SessionCase, async: true

  import Shifu.Plugin, only: [assign: 3, call: 1, custom: 2]

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Kernel.Names
  alias Shifu.PluginCrash

  defmodule Bad do
    use Shifu.Scripted
  end

  defmodule Last do
    use Shifu.Scripted
  end

  @callbacks [:propose, :prepare_entry, :revise_entry, :check_entry, :apply_entry]
  @ways [:raise, :throw, :exit, :kill, :loop, :wait, :die_with]

  # Only what hangs has to wait for it.
  defp timeout(way) when way in [:loop, :wait], do: 100
  defp timeout(_way), do: 5_000

  # What a callback does without breaking anything.
  defp fine(:propose), do: :pass
  defp fine(:prepare_entry), do: nil
  defp fine(:revise_entry), do: nil
  defp fine(:check_entry), do: :ok
  defp fine(:apply_entry), do: nil

  # Breaks on the first entry it sees while it is told to, and is fine afterwards.
  defp script(callback, break?, way) do
    fun = fn entry ->
      if break?.(), do: misbehave(way)
      fine(callback) || entry
    end

    case callback do
      :propose ->
        [propose: fn session -> if session.number == 1, do: :pass, else: fun.(nil) end]

      :apply_entry ->
        [apply_entry: fn session, _entry -> fun.(session) end]

      callback ->
        [{callback, fn _session, entry -> fun.(entry) end}]
    end
  end

  defp misbehave(:raise), do: raise("oops")
  defp misbehave(:throw), do: throw(:oops)
  defp misbehave(:exit), do: exit(:oops)
  defp misbehave(:kill), do: Process.exit(self(), :kill)
  defp misbehave(:loop), do: misbehave(:loop)
  defp misbehave(:wait), do: receive(do: (:never -> :ok))

  defp misbehave(:die_with) do
    spawn_link(fn -> exit(:oops) end)
    misbehave(:wait)
  end

  defp switch(on?) do
    {:ok, switch} = Agent.start_link(fn -> on? end)
    switch
  end

  defp on?(switch), do: Agent.get(switch, & &1)
  defp set(switch, on?), do: Agent.update(switch, fn _before -> on? end)

  defp crash_notice do
    assert_receive {:shifu, _id, {:notice, {:plugin_crashed, %PluginCrash{} = crash}}}, 2_000
    crash
  end

  # Hangs until it is told to go on, and tells the test when it starts.
  defp hangs(test, on?) do
    fn entry ->
      if on?.(entry) do
        send(test, {:hanging, self()})
        receive(do: (:go_on -> :ok))
      end
    end
  end

  defp hanging do
    assert_receive {:hanging, pid}, 2_000
    pid
  end

  defp seen(context),
    do: for(%{type: :input_received, data: data} <- entries(context), do: data.input_id)

  describe "a process that a plugin leaves linked" do
    for callback <- @callbacks do
      test "in #{callback} is ended, and the answer counts", context do
        test = self()

        leave = fn answer ->
          send(test, {:left, spawn_link(fn -> misbehave(:wait) end)})
          answer
        end

        # Not before the test listens.
        propose = fn session -> if session.number == 1, do: :pass, else: leave.(:pass) end

        script =
          case unquote(callback) do
            :propose -> [propose: propose]
            :check_entry -> [check_entry: fn _session, _entry -> leave.(:ok) end]
            :apply_entry -> [apply_entry: fn session, _entry -> leave.(session) end]
            other -> [{other, fn _session, entry -> leave.(entry) end}]
          end

        session = start(context, run: :stays_open, plugins: [{Bad, script}, Last])
        :ok = Shifu.subscribe(session)

        for id <- ["m1", "m2"], do: assert(send_and_wait(session, id, "hi") == :ok)
        assert seen(context) == ["m1", "m2"]
        assert_receive {:shifu, _id, {:notice, {:left_processes, Bad, unquote(callback)}}}

        assert_receive {:left, pid}
        await(fn -> not Process.alive?(pid) end)
        assert Shifu.status(session).broken == []

        # Once is enough.
        assert_receive {:left, _another}
        refute_received {:shifu, _id, {:notice, _notice}}
      end
    end
  end

  describe "a plugin that breaks" do
    for callback <- @callbacks, way <- @ways do
      test "in #{callback} with a #{way} takes nothing with it", context do
        switch = switch(true)
        script = script(unquote(callback), fn -> on?(switch) end, unquote(way))

        session =
          start(context, plugins: [Last, {Bad, [timeout: timeout(unquote(way))] ++ script}])

        pid = thread(context)
        :ok = Shifu.subscribe(session)

        input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)
        crash = crash_notice()
        assert %PluginCrash{plugin: Bad, callback: unquote(callback)} = crash

        # Nothing was written, and it gets another chance.
        set(switch, false)
        _state = next_try(context)
        assert Task.await(input) == :ok
        assert seen(context) == ["m1"]
        await(fn -> Shifu.status(session).broken == [] end)
        assert thread(context) == pid
        tasks = Names.via({:workers, context.id})
        await(fn -> Task.Supervisor.children(tasks) == [] end)
      end
    end

    test "is not blamed for messages it gets or sends", context do
      talk = fn _session, entry ->
        send(self(), {:stray, 1})
        send(Names.whereis({:thread, context.id}), {:stray, 2})
        entry
      end

      session = start(context, plugins: [{Bad, prepare_entry: talk}])
      assert send_and_wait(session, "m1", "hi") == :ok
      assert send_and_wait(session, "m2", "hi") == :ok
      assert Shifu.status(session).broken == []
    end

    test "is told at once that it can't call its own Session", context do
      call = fn _session, _entry -> Shifu.status(Shifu.thread(context.id)) end
      session = start(context, plugins: [{Bad, check_entry: call}])
      :ok = Shifu.subscribe(session)
      {:ok, _ref} = Shifu.push(session, {:user, "hi"}, id: "m1")
      assert %PluginCrash{reason: %RuntimeError{message: message}} = crash_notice()
      assert message =~ "waits for it"
    end

    test "is skipped in the end, also after it took its process down", context do
      for {way, index} <- Enum.with_index([:raise, :kill, :loop]), callback <- @callbacks do
        context = %{context | id: "#{context.id} #{index} #{callback}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        script = script(callback, fn -> true end, way)

        session =
          start(context, plugins: [{Bad, [on_crash: :skip, timeout: timeout(way)] ++ script}])

        {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
        more_tries(context)
        assert [%PluginCrash{plugin: Bad}] = Shifu.status(session).broken
        assert Shifu.await_reply(input) == :ok
        assert seen(context) == ["m1"]
      end
    end

    test "on a stop only holds up what is not a stop, until it works again", context do
      broken = switch(true)

      break = fn state, entry ->
        if entry.type == :stop_requested and on?(broken), do: Process.exit(self(), :kill)
        assign(state, :seen, entry.number)
      end

      session = start(context, run: :stays_open, plugins: [{Bad, apply_entry: break}])
      :ok = send_and_wait(session, "m1", "hi")
      assert Shifu.stop(session, "s1", :run) == :ok

      await(fn ->
        types(context) == [:run_started, :input_received, :stop_requested, :run_finished]
      end)

      await(fn ->
        match?(
          [%PluginCrash{plugin: Bad, reason: {:exit, :killed}}],
          Shifu.status(session).broken
        )
      end)

      input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
      assert Shifu.stop(session, "s2", :run) == :ok
      assert Shifu.status(session).assigns == %{seen: 3}
      assert Task.yield(input, 0) == nil

      # Nothing happens, it is just asked again after a while.
      set(broken, false)
      assert Task.await(input) == :ok
      assert %{assigns: %{seen: 8}, behind: 0, broken: []} = Shifu.status(session)
      assert Enum.take(types(context), -3) == [:stop_requested, :run_started, :input_received]
    end

    test "is asked again by itself, wherever it broke", context do
      broken = switch(false)
      agent_of_break = fn -> if on?(broken), do: raise("oops") end

      scripts = [
        propose: fn session ->
          if session.number == 3, do: agent_of_break.()
          :pass
        end,
        check_entry: fn _session, entry ->
          if entry.type == :call_finished, do: agent_of_break.()
          :ok
        end
      ]

      for {callback, _fun} = script <- scripts do
        id = "#{context.id} #{callback}"
        on_exit(fn -> Shifu.close_session(id) end)
        set(broken, true)

        session =
          start(%{context | id: id},
            plugins: [{Bad, [script]}, {Caller, calls: [{"a", %{}, []}]}],
            toolbox: %{"a" => [run: fn _args, _context -> {:ok, 1} end]}
          )

        :ok = Shifu.subscribe(session)
        :ok = send_and_wait(session, "m1", "hi")
        crash_notice()
        set(broken, false)
        await(fn -> List.last(types(%{context | id: id})) == :run_finished end)
      end
    end
  end

  test "a plugin that broke is asked again even if nothing happens", context do
    broken = switch(true)
    propose = fn state -> if state.run && on?(broken), do: raise("oops"), else: :pass end
    session = start(context, plugins: [{Bad, propose: propose}])
    :ok = Shifu.subscribe(session)
    :ok = send_and_wait(session, "m1", "hi")
    crash_notice()
    set(broken, false)
    await(fn -> Shifu.status(session).broken == [] end)
  end

  describe "a process for plugins" do
    defmodule Proposer do
      use Shifu.Scripted, only: [:propose]
    end

    defmodule Preparer do
      use Shifu.Scripted, only: [:prepare_entry]
    end

    defmodule Reviser do
      use Shifu.Scripted, only: [:revise_entry]
    end

    defmodule Checker do
      use Shifu.Scripted, only: [:check_entry]
    end

    defmodule Keeper do
      use Shifu.Scripted, only: [:apply_entry]
    end

    # How many processes it takes until the Session is done with an input.
    defp processes(context, plugins) do
      id = "#{context.id} #{inspect(plugins)}"
      on_exit(fn -> Shifu.close_session(id) end)
      context = %{context | id: id}
      session = start(context, plugins: plugins)
      :ok = Shifu.subscribe(session)
      _state = rest(context)

      groups = Names.whereis({:workers, id})
      1 = :erlang.trace(groups, true, [:procs])
      :ok = send_and_wait(session, "m1", "hi")
      assert_receive {:shifu, ^id, {:entry, %Entry{number: 2}}}, 2_000
      _state = rest(context)
      1 = :erlang.trace(groups, false, [:procs])
      _delivered = :erlang.trace_delivered(groups)
      assert_receive {:trace_delivered, ^groups, _ref}
      spawned(0)
    end

    defp spawned(count) do
      receive do
        {:trace, _pid, :spawn, _child, _mfa} -> spawned(count + 1)
        {:trace, _pid, _event, _more} -> spawned(count)
      after
        0 -> count
      end
    end

    test "is started only if one has something to say", context do
      # The line has three things done: to take the input, to find out what to do next, which is
      # to end the Run, and to find that nothing is left.
      assert processes(context, []) == 3
      # One for each callback besides that.
      assert processes(context, [Preparer]) == 3 + 1
      assert processes(context, [Reviser]) == 3 + 1
      assert processes(context, [Checker]) == 3 + 1
      assert processes(context, [Keeper]) == 3 + 3
      assert processes(context, [Proposer]) == 3 + 2
      assert processes(context, [Checker, Keeper, Proposer]) == 3 + 1 + 3 + 2
      assert processes(context, [Bad]) == 3 + 1 + 1 + 1 + 3 + 2
    end

    test "is not started for one that is skipped either", context do
      check = fn _session, _entry -> raise "oops" end
      session = start(context, plugins: [{Checker, on_crash: :skip, check_entry: check}])

      {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
      more_tries(context)
      assert Shifu.await_reply(input) == :ok
      groups = Names.whereis({:workers, context.id})
      1 = :erlang.trace(groups, true, [:procs])
      :ok = send_and_wait(session, "m2", "hi")
      _delivered = :erlang.trace_delivered(groups)
      assert_receive {:trace_delivered, ^groups, _ref}
      # What takes three without plugins, too.
      assert spawned(0) == 3
      assert seen(context) == ["m1", "m2"]
    end
  end

  describe "while a group waits for a plugin" do
    test "the other lines write, and the application can have it asked again", context do
      switch = switch(true)

      check = fn %{line: line}, entry ->
        if line == "main" and entry.type == :custom_recorded and on?(switch), do: raise("oops")
        :ok
      end

      session =
        start(context,
          plugins: [{Bad, check_entry: check} | Forked.plugins()],
          toolbox: Forked.toolbox(self())
        )

      :ok = fork_and_wait(session, "wait here", id: "f1")
      assert_receive {:waiting, "here", _model, _context}, 2_000
      _state = rest(context)

      note = Task.async(fn -> Shifu.append(session, "a1", custom("note", 1)) end)
      # Then the next pause is longer than an answer may take.
      await(fn -> retrying?(context) end)
      more_tries(context, 4)
      assert [%PluginCrash{plugin: Bad}] = Shifu.status(session).broken

      fork = Forked.name(context, "f1")
      assert Shifu.append(session, "a2", custom("note", 2), line: fork) == :ok
      assert Task.yield(note, 0) == nil

      set(switch, false)
      assert Shifu.ask_again(session) == :ok
      assert Task.await(note) == :ok
      assert Shifu.status(session).broken == []
    end

    test "whose process breaks, it is asked anew", context do
      hang = hangs(self(), &(&1.type == :input_received))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      session = start(context, plugins: [{Bad, check_entry: check}])
      :ok = Shifu.subscribe(session)
      {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
      first = hanging()
      _next = crash_plugin(context, Bad)
      assert %PluginCrash{callback: nil} = crash_notice()
      await(fn -> not Process.alive?(first) end)
      send(hanging(), :go_on)
      assert Shifu.await_reply(input) == :ok
    end

    test "whose process keeps breaking, it goes on without that one", context do
      hang = hangs(self(), &(&1.type == :input_received))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      session = start(context, plugins: [{Bad, on_crash: :skip, check_entry: check}])
      {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
      hanging()
      :ok = last_try(context, Bad)
      Process.exit(plugin(context, Bad), :kill)
      assert Shifu.await_reply(input) == :ok
      assert [%PluginCrash{plugin: Bad, callback: nil}] = Shifu.status(session).broken
    end

    test "nobody is blamed if the supervisor of the tasks is gone for a moment", context do
      hang = hangs(self(), &(&1.type == :input_received))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      session = start(context, plugins: [{Bad, check_entry: check}])
      :ok = Shifu.subscribe(session)
      {:ok, input} = Shifu.push(session, {:user, "hi"}, id: "m1")
      first = hanging()
      :ok = Supervisor.stop(Names.whereis({:workers, context.id}), :shutdown)
      refute Process.alive?(first)
      send(hanging(), :go_on)
      assert Shifu.await_reply(input) == :ok
      refute_received {:shifu, _id, {:notice, {:plugin_crashed, _crash}}}
    end
  end

  describe "while a group goes on" do
    test "a stop and the status don't wait, and the message is asked about again", context do
      test = self()
      hang = hangs(test, &(&1.data[:input_id] == "m2"))

      check = fn state, entry ->
        hang.(entry)
        send(test, {:checked, entry.data[:input_id], state.assigns})
        :ok
      end

      note = fn state, entry -> assign(state, :last, entry.type) end

      session =
        start(context, run: :stays_open, plugins: [{Bad, check_entry: check, apply_entry: note}])

      :ok = send_and_wait(session, "m1", "hi")
      assert_receive {:checked, "m1", _assigns}

      input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
      first = hanging()
      assert %{position: {"main", 3}, state: :ready} = Shifu.status(session)

      # Nothing asks the plugin here.
      assert Shifu.stop(session, "s1", :run) == :ok
      assert types(context) == [:run_started, :input_received, :stop_requested]
      await(fn -> not Process.alive?(first) end)

      # It has seen the stop by now.
      send(hanging(), :go_on)
      assert_receive {:checked, "m2", %{last: :stop_requested}}
      assert Task.await(input) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
      assert seen(context) == ["m1", "m2"]
    end

    test "a stop cuts off a second look, which starts over with the first", context do
      hang = hangs(self(), &(&1.data[:input_id] == "m2"))

      add = fn text ->
        fn _session, entry ->
          if text == "r", do: hang.(entry)
          if entry.data[:content], do: update_in(entry.data.content, &(&1 <> text)), else: entry
        end
      end

      plugins = [{Bad, prepare_entry: add.("p"), revise_entry: add.("r")}]
      session = start(context, run: :stays_open, plugins: plugins)
      :ok = send_and_wait(session, "m1", "")
      input = Task.async(fn -> send_and_wait(session, "m2", "") end)
      first = hanging()
      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> not Process.alive?(first) end)
      assert types(context) == [:run_started, :input_received, :stop_requested]

      send(hanging(), :go_on)
      assert Task.await(input) == :ok
      contents = fn -> for %{data: %{content: text}} <- entries(context), do: text end
      assert contents.() == ["pr", "pr"]

      # What is on the Tape is applied after a restart, and not revised again.
      Process.exit(thread(context), :kill)
      await(fn -> match?(%{state: :ready, behind: 0}, Shifu.status(session)) end)
      assert contents.() == ["pr", "pr"]
      refute_received {:hanging, _pid}
    end

    test "messages keep their order", context do
      hang = hangs(self(), &(&1.data[:input_id] == 1))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      session = start(context, plugins: [{Bad, check_entry: check}])
      _state = rest(context)

      inputs =
        for id <- 1..5 do
          task = Task.async(fn -> send_and_wait(session, id, "hi") end)
          if id == 1, do: send(test_pid(), {:first, hanging()})
          waiting = id - 1

          await(fn -> put_off(context) == waiting end)

          task
        end

      assert_received {:first, group}
      send(group, :go_on)
      assert Task.await_many(inputs) == List.duplicate(:ok, 5)
      assert seen(context) == [1, 2, 3, 4, 5]
    end

    defp test_pid, do: self()

    defp put_off(context), do: :queue.len(:sys.get_state(thread(context)).runtime.asked)

    # Those that the thread didn't take from its mailbox yet.
    test "a result is not lost, and a stop ends other calls at once", context do
      hang = hangs(self(), &(&1.type == :call_finished))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      test = self()

      wait = fn _args, _context ->
        send(test, {:tool, self()})
        receive(do: (result -> result))
      end

      session =
        start(context,
          plugins: [{Bad, check_entry: check}, {Caller, calls: [{"a", %{}, []}, {"b", %{}, []}]}],
          toolbox: %{"a" => [run: wait], "b" => [run: fn _args, _context -> {:ok, "b"} end]}
        )

      :ok = send_and_wait(session, "m1", "hi")
      assert_receive {:tool, a}
      hanging()
      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> not Process.alive?(a) end)

      # The result of b was there before the stop.
      send(hanging(), :go_on)
      await(fn -> List.last(types(context)) == :run_finished end)
      finished = for %{type: :call_finished, data: data} <- entries(context), do: data

      assert [
               %{call_id: {"main", 4}, outcome: :cancelled},
               %{call_id: {"main", 5}, outcome: :ok, value: "b"}
             ] =
               Enum.sort_by(finished, & &1.call_id)
    end

    test "a stop takes a result that waits for its turn", context do
      test = self()
      hang = hangs(test, &(&1.data[:input_id] == "m2"))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      wait = fn _args, _context ->
        send(test, {:tool, self()})
        receive(do: (result -> result))
      end

      session =
        start(context,
          plugins: [{Bad, check_entry: check}, {Caller, calls: [{"a", %{}, []}]}],
          toolbox: %{"a" => [run: wait]}
        )

      :ok = send_and_wait(session, "m1", "hi")
      assert_receive {:tool, a}
      spawn(fn -> send_and_wait(session, "m2", "hi") end)
      group = hanging()
      send(a, {:ok, "a"})

      await(fn ->
        [call] = Map.values(:sys.get_state(thread(context)).runtime.calls.open)
        call.status == :finished
      end)

      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> not Process.alive?(group) end)
      send(hanging(), :go_on)
      await(fn -> :run_finished in types(context) end)
      finished = for %{type: :call_finished, data: data} <- entries(context), do: data
      assert [%{call_id: {"main", 4}, outcome: :ok, value: "a"}] = finished
    end

    test "a stop ends a call that is written, but didn't start yet", context do
      test = self()
      hang = hangs(test, &(&1.data[:input_id] == "m2"))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      session =
        start(context,
          plugins: [{Bad, check_entry: check}, {Caller, calls: [{"a", %{}, []}]}],
          toolbox: %{"a" => [run: fn _args, %{call_id: id} -> send(test, {:started, id}) end]}
        )

      # The input arrives while the call is being written.
      send_input = fn _id, _line, _expected, _entries, _opts ->
        meanwhile(fn -> send_and_wait(session, "m2", "hi") end)
      end

      FaultyTape.break(context.faults, :append, fn _id, _line, _expected, _entries, _opts ->
        :ok
      end)

      FaultyTape.break(context.faults, :append, send_input)
      :ok = send_and_wait(session, "m1", "hi")
      hanging()
      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> length(entries(context)) == 5 end)
      assert %{data: %{call_id: {"main", 4}, outcome: :cancelled}} = List.last(entries(context))

      send(hanging(), :go_on)
      await(fn -> :run_finished in types(context) end)
      refute_received {:started, {"main", 4}}
    end

    test "a crash of the thread ends it", context do
      hang = hangs(self(), fn _entry -> true end)

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      session = start(context, plugins: [{Bad, check_entry: check}])
      spawn(fn -> send_and_wait(session, "m1", "hi") end)
      first = hanging()
      crash(context)
      assert %{position: {"main", 1}} = Shifu.status(session)
      await(fn -> not Process.alive?(first) end)
      refute_received {:hanging, _pid}
    end

    test "the Tape may fail, and then it starts over once that works", context do
      hang = hangs(self(), &(&1.data[:input_id] == "m2"))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      session = start(context, run: :stays_open, plugins: [{Bad, check_entry: check}])
      :ok = send_and_wait(session, "m1", "hi")

      input = Task.async(fn -> send_and_wait(session, "m2", "hi") end)
      hanging()
      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.stop(session, "s1", :run) == {:error, :broken}
      send(hanging(), :go_on)
      assert Task.await(input) == :ok

      assert Shifu.stop(session, "s1", :run) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
      assert [:run_started, :input_received, :stop_requested | _later] = types(context)
    end
  end

  describe "a stop while a result is being checked" do
    # Calls a tool with this result, and waits until the plugin is asked about it.
    defp check_result(context, id, tool, broken) do
      hang = hangs(self(), &(&1.type in [:call_finished, :call_deferred]))
      on_exit(fn -> Shifu.close_session(id) end)

      check = fn _session, entry ->
        hang.(entry)
        if on?(broken) and entry.type == :call_finished, do: raise("oops")
        :ok
      end

      session =
        start(%{context | id: id},
          plugins: [{Bad, check_entry: check}, {Caller, calls: [{"a", %{}, []}]}],
          toolbox: %{"a" => tool}
        )

      :ok = Shifu.subscribe(session, %{"main" => 3})
      :ok = send_and_wait(session, "m1", "hi")
      hanging()
      session
    end

    defp returns(result), do: [run: fn _args, _context -> result end]

    defp ended(context) do
      await(fn -> List.last(types(context)) == :run_finished end)
      for %{type: :call_finished, data: data} <- entries(context), do: {data.outcome, data.value}
    end

    test "writes that there was one, if the plugin breaks on it after that", context do
      session = check_result(context, context.id, returns({:ok, "secret"}), switch(true))
      assert Shifu.stop(session, "s1", :run) == :ok
      send(hanging(), :go_on)
      denied = %{was: :ok, reason: {:plugin_crashed, Bad}}
      assert ended(context) == [result_denied: denied]
      assert_receive {:shifu, _id, {:notice, {:unchecked_result, {"main", 4}, {:ok, "secret"}}}}
    end

    test "tries that again if the Tape fails", context do
      broken = switch(true)
      session = check_result(context, context.id, returns({:ok, "secret"}), broken)
      assert Shifu.stop(session, "s1", :run) == :ok
      group = hanging()

      FaultyTape.break(context.faults, :append, :error)
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> set(broken, false) end)

      send(group, :go_on)

      # The result was there first, so it is still known.
      send(hanging(), :go_on)
      assert ended(context) == [ok: "secret"]
    end
  end

  describe "after a restart" do
    test "a stop doesn't wait until plugins have seen the whole Tape", context do
      hang = hangs(self(), fn _entry -> :persistent_term.get({context.id, :hang}, false) end)

      apply = fn state, entry ->
        hang.(entry)
        assign(state, :seen, entry.number)
      end

      session = start(context, run: :stays_open, plugins: [{Bad, apply_entry: apply}])
      for id <- 1..3, do: :ok = send_and_wait(session, id, "hi")

      :persistent_term.put({context.id, :hang}, true)
      on_exit(fn -> :persistent_term.erase({context.id, :hang}) end)
      crash(context)
      hanging()
      assert %{position: {"main", 5}, behind: 5, assigns: %{}} = Shifu.status(session)

      # A Tape that fails meanwhile is read again.
      input = Task.async(fn -> send_and_wait(session, 4, "hi") end)
      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.stop(session, "s1", :run) == {:error, :broken}
      hanging()

      :persistent_term.put({context.id, :hang}, false)
      assert Shifu.stop(session, "s1", :run) == :ok
      assert Task.await(input) in [:ok, {:error, :storage_down}]
      await(fn -> :run_finished in types(context) end)
      await(fn -> Shifu.status(session).assigns == %{seen: length(types(context)) + 1} end)
    end

    test "a plugin that breaks on the Tape holds up everything but a stop", context do
      session = start(context, run: :stays_open)
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.close_session(context.id)

      break = [apply_entry: fn _session, _entry -> Process.exit(self(), :kill) end]
      propose = [propose: fn _session -> {:ok, [call("a")]} end]
      session = start(context, run: :stays_open, plugins: [{Bad, break}, {Last, propose}])
      await(fn -> match?([%PluginCrash{plugin: Bad}], Shifu.status(session).broken) end)
      assert Shifu.stop(session, "s1", :run) == :ok

      await(fn ->
        types(context) == [:run_started, :input_received, :stop_requested, :run_finished]
      end)
    end

    test "a plugin that broke is asked again at once if the application says so", context do
      session = start(context)
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.close_session(context.id)

      broken = switch(true)
      apply = fn session, _entry -> if on?(broken), do: raise("oops"), else: session end
      session = start(context, plugins: [{Bad, apply_entry: apply}])
      # Then the next pause is longer than this test may take.
      more_tries(context, 4)
      set(broken, false)
      asked = System.monotonic_time(:millisecond)
      assert Shifu.ask_again(session) == :ok
      await(fn -> match?(%{behind: 0, broken: []}, Shifu.status(session)) end)
      assert System.monotonic_time(:millisecond) - asked < 2_000
    end

    test "nobody is blamed if the supervisor of the tasks is gone for a moment", context do
      session = start(context)
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.close_session(context.id)

      hang = hangs(self(), &(&1.type == :input_received))

      apply = fn session, entry ->
        hang.(entry)
        session
      end

      session = start(context, plugins: [{Bad, apply_entry: apply}])
      :ok = Shifu.subscribe(session)
      first = hanging()
      :ok = Supervisor.stop(Names.whereis({:workers, context.id}), :shutdown)
      await(fn -> not Process.alive?(first) end)
      send(hanging(), :go_on)
      await(fn -> match?(%{state: :ready, behind: 0}, Shifu.status(session)) end)
      refute_received {:shifu, _id, {:notice, {:plugin_crashed, _crash}}}
    end
  end

  test "a stop that can't be written ends the group, too", context do
    hang = hangs(self(), fn _session -> true end)
    propose = fn state -> if state.run, do: hang.(state), else: :pass end
    session = start(context, plugins: [{Bad, propose: propose}])
    :ok = send_and_wait(session, "m1", "hi")
    first = hanging()
    FaultyTape.break(context.faults, :append, :error)
    assert Shifu.stop(session, "s1", :run) == {:error, :broken}
    await(fn -> not Process.alive?(first) end)

    await(fn ->
      types(context) == [:run_started, :input_received, :stop_requested, :run_finished]
    end)

    assert Shifu.stop(session, "s1", :run) == :ok
    refute_received {:hanging, _pid}
  end

  test "a group that writes comes back to what was asked after a stop", context do
    hang = hangs(self(), &(&1.type == :custom_recorded))

    prepare = fn _session, entry ->
      hang.(entry)
      entry
    end

    propose = fn state ->
      if state.run != nil and state.number < 4,
        do: {:ok, [custom("note", nil)]},
        else: :pass
    end

    session = start(context, plugins: [{Bad, prepare_entry: prepare}, {Last, propose: propose}])
    :ok = send_and_wait(session, "m1", "hi")
    hanging()
    assert Shifu.stop(session, "s1", :run) == :ok

    await(fn ->
      types(context) == [:run_started, :input_received, :stop_requested, :run_finished]
    end)

    assert %Entry{data: %{status: :cancelled}} = List.last(entries(context))
    refute_received {:hanging, _pid}
  end
end
