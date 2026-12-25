defmodule Shifu.RoundsTest do
  use Shifu.SessionCase, async: true

  import Shifu.Plugin, only: [assign: 3, call: 1, custom: 2]

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.PluginCrash

  defmodule Bad do
    use Shifu.Scripted
  end

  defmodule Last do
    use Shifu.Scripted
  end

  @callbacks [:propose, :prepare_entry, :check_entry, :apply_entry]
  @ways [:raise, :throw, :exit, :kill, :loop, :wait, :die_with, :leave_behind]

  # Only what hangs has to wait for it.
  defp timeout(way) when way in [:loop, :wait], do: 100
  defp timeout(_way), do: 5_000

  # What a callback does without breaking anything.
  defp fine(:propose), do: :pass
  defp fine(:prepare_entry), do: nil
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
        [propose: fn session -> if session.position == 0, do: :pass, else: fun.(nil) end]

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

  defp misbehave(:leave_behind), do: spawn_link(fn -> misbehave(:wait) end)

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

  defp seen(context), do: for(%{data: data} <- entries(context), do: data[:input_id])

  describe "a plugin that breaks" do
    for callback <- @callbacks, way <- @ways do
      test "in #{callback} with a #{way} takes nothing with it", context do
        switch = switch(true)
        script = script(unquote(callback), fn -> on?(switch) end, unquote(way))
        agent = start(context, plugins: [Last, {Bad, [timeout: timeout(unquote(way))] ++ script}])
        pid = pid(context)
        :ok = Shifu.subscribe(agent)

        first = Shifu.send_input(agent, "m1", "hi")
        crash = crash_notice()
        assert %PluginCrash{plugin: Bad, callback: unquote(callback)} = crash

        if unquote(callback) == :propose,
          do: assert(first == :ok),
          else: assert(first == {:error, crash})

        # Nothing was written, so it gets another chance.
        set(switch, false)
        assert Shifu.send_input(agent, "m1", "hi") == :ok
        assert seen(context) == ["m1"]
        await(fn -> Shifu.status(agent).broken == [] end)
        assert pid(context) == pid
        workers = Names.via({:workers, context.id})
        await(fn -> DynamicSupervisor.which_children(workers) == [] end)
      end
    end

    test "is not blamed for messages it gets or sends", context do
      talk = fn _session, entry ->
        send(self(), {:stray, 1})
        send(Names.whereis({:agent, context.id}), {:stray, 2})
        entry
      end

      agent = start(context, plugins: [{Bad, prepare_entry: talk}])
      assert Shifu.send_input(agent, "m1", "hi") == :ok
      assert Shifu.send_input(agent, "m2", "hi") == :ok
      assert Shifu.status(agent).broken == []
    end

    test "is told at once that it can't call its own Session", context do
      call = fn _session, _entry -> Shifu.status(Shifu.agent(context.id)) end
      agent = start(context, plugins: [{Bad, check_entry: call}])

      assert {:error, %PluginCrash{reason: %RuntimeError{message: message}}} =
               Shifu.send_input(agent, "m1", "hi")

      assert message =~ "waits for it"
    end

    test "is skipped if it may be, also after it took its process down", context do
      for {way, index} <- Enum.with_index([:raise, :kill, :loop]), callback <- @callbacks do
        context = %{context | id: "#{context.id} #{index} #{callback}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        script = script(callback, fn -> true end, way)

        agent =
          start(context, plugins: [{Bad, [on_crash: :skip, timeout: timeout(way)] ++ script}])

        assert Shifu.send_input(agent, "m1", "hi") == :ok
        await(fn -> match?([%PluginCrash{plugin: Bad}], Shifu.status(agent).broken) end)
        assert Shifu.send_input(agent, "m2", "hi") == :ok
      end
    end

    test "on a stop only holds up what is not a stop, until it works again", context do
      broken = switch(true)

      break = fn session, entry ->
        if entry.type == :stop_requested and on?(broken), do: Process.exit(self(), :kill)
        assign(session, :seen, entry.position)
      end

      agent = start(context, plugins: [{Bad, apply_entry: break}])
      :ok = Shifu.send_input(agent, "m1", "hi")
      assert Shifu.stop(agent, "s1", :run) == :ok
      await(fn -> types(context) == [:input_received, :stop_requested, :run_finished] end)

      await(fn ->
        match?([%PluginCrash{plugin: Bad, reason: {:exit, :killed}}], Shifu.status(agent).broken)
      end)

      assert {:error, %PluginCrash{}} = Shifu.send_input(agent, "m2", "hi")
      assert Shifu.stop(agent, "s2", :run) == :ok
      assert Shifu.status(agent).assigns == %{seen: 1}

      # Nothing happens, it is just asked again after a while.
      set(broken, false)
      await(fn -> Shifu.status(agent).assigns == %{seen: 4} end)
      assert Shifu.status(agent).broken == []
      assert Shifu.send_input(agent, "m2", "hi") == :ok
    end
  end

  test "a plugin that broke is asked again even if nothing happens", context do
    broken = switch(true)
    propose = fn session -> if session.run && on?(broken), do: raise("oops"), else: :pass end
    agent = start(context, plugins: [{Bad, propose: propose}])
    :ok = Shifu.subscribe(agent)
    :ok = Shifu.send_input(agent, "m1", "hi")
    crash_notice()
    set(broken, false)
    await(fn -> Shifu.status(agent).broken == [] end)
  end

  describe "a process for plugins" do
    defmodule Proposer do
      use Shifu.Scripted, only: [:propose]
    end

    defmodule Preparer do
      use Shifu.Scripted, only: [:prepare_entry]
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
      agent = start(%{context | id: id}, plugins: plugins)
      :ok = Shifu.subscribe(agent)
      _state = :sys.get_state(agent)

      workers = Names.whereis({:workers, id})
      1 = :erlang.trace(workers, true, [:procs])
      :ok = Shifu.send_input(agent, "m1", "hi")
      assert_receive {:shifu, ^id, {:entry, %Entry{position: 1}}}, 2_000
      await(fn -> not :sys.get_state(agent).runtime.advancing? end)
      1 = :erlang.trace(workers, false, [:procs])
      _delivered = :erlang.trace_delivered(workers)
      assert_receive {:trace_delivered, ^workers, _ref}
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
      # One for the input, one for what to do next.
      assert processes(context, [Bad]) == 2
      assert processes(context, [Preparer]) == 1
      assert processes(context, [Checker]) == 1
      assert processes(context, [Keeper]) == 1
      assert processes(context, [Proposer]) == 1
      assert processes(context, [Checker, Keeper, Proposer]) == 2
      # The plugin that brings the tools is always there.
      assert processes(context, []) == 0
    end

    test "is not started for one that is skipped either", context do
      check = fn _session, _entry -> raise "oops" end
      agent = start(context, plugins: [{Checker, on_crash: :skip, check_entry: check}])
      :ok = Shifu.send_input(agent, "m1", "hi")
      workers = Names.whereis({:workers, context.id})
      1 = :erlang.trace(workers, true, [:procs])
      :ok = Shifu.send_input(agent, "m2", "hi")
      _delivered = :erlang.trace_delivered(workers)
      assert_receive {:trace_delivered, ^workers, _ref}
      assert spawned(0) == 0
      assert seen(context) == ["m1", "m2"]
    end
  end

  describe "while a round goes on" do
    test "a stop and the status don't wait, and the message is asked about again", context do
      test = self()
      hang = hangs(test, &(&1.data[:input_id] == "m2"))

      check = fn session, entry ->
        hang.(entry)
        send(test, {:checked, entry.data[:input_id], session.assigns})
        :ok
      end

      note = fn session, entry -> assign(session, :last, entry.type) end
      agent = start(context, plugins: [{Bad, check_entry: check, apply_entry: note}])
      :ok = Shifu.send_input(agent, "m1", "hi")
      assert_receive {:checked, "m1", _assigns}

      input = Task.async(fn -> Shifu.send_input(agent, "m2", "hi") end)
      first = hanging()
      assert %{position: 1, state: :ready} = Shifu.status(agent)

      # Nothing asks the plugin here.
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert types(context) == [:input_received, :stop_requested]
      refute Process.alive?(first)

      # It has seen the stop by now.
      send(hanging(), :go_on)
      assert_receive {:checked, "m2", %{last: :stop_requested}}
      assert Task.await(input) == :ok
      await(fn -> List.last(types(context)) == :run_finished end)
      assert seen(context) == ["m1", nil, "m2", nil]
    end

    test "messages keep their order", context do
      hang = hangs(self(), &(&1.data[:input_id] == 1))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      agent = start(context, plugins: [{Bad, check_entry: check}])

      inputs =
        for id <- 1..5 do
          task = Task.async(fn -> Shifu.send_input(agent, id, "hi") end)
          if id == 1, do: send(test_pid(), {:first, hanging()})
          waiting = id - 1

          await(fn -> waiting_calls(context) == waiting end)

          task
        end

      assert_received {:first, round}
      send(round, :go_on)
      assert Task.await_many(inputs) == List.duplicate(:ok, 5)
      assert seen(context) == [1, 2, 3, 4, 5]
    end

    defp test_pid, do: self()

    defp waiting_calls(context) do
      {:messages, messages} = Process.info(pid(context), :messages)
      Enum.count(messages, &match?({:"$gen_call", _from, _request}, &1))
    end

    test "the Tape may fail, and then nothing comes of it", context do
      hang = hangs(self(), &(&1.data[:input_id] == "m2"))

      check = fn _session, entry ->
        hang.(entry)
        :ok
      end

      agent = start(context, plugins: [{Bad, check_entry: check}])
      :ok = Shifu.send_input(agent, "m1", "hi")

      input = Task.async(fn -> Shifu.send_input(agent, "m2", "hi") end)
      hanging()
      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.stop(agent, "s1", :run) == {:error, :broken}
      assert Task.await(input) == {:error, :rebuilding}

      await(fn -> Shifu.stop(agent, "s1", :run) == :ok end)
      await(fn -> List.last(types(context)) == :run_finished end)
    end
  end

  describe "after a restart" do
    test "a stop doesn't wait until plugins have seen the whole Tape", context do
      hang = hangs(self(), fn _entry -> :persistent_term.get({context.id, :hang}, false) end)

      apply = fn session, entry ->
        hang.(entry)
        assign(session, :seen, entry.position)
      end

      agent = start(context, plugins: [{Bad, apply_entry: apply}])
      for id <- 1..3, do: :ok = Shifu.send_input(agent, id, "hi")

      :persistent_term.put({context.id, :hang}, true)
      on_exit(fn -> :persistent_term.erase({context.id, :hang}) end)
      crash(context)
      hanging()
      assert %{position: 3, behind: 3, assigns: %{}} = Shifu.status(agent)

      # A Tape that fails meanwhile is read again.
      input = Task.async(fn -> Shifu.send_input(agent, 4, "hi") end)
      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.stop(agent, "s1", :run) == {:error, :broken}
      hanging()

      :persistent_term.put({context.id, :hang}, false)
      assert Shifu.stop(agent, "s1", :run) == :ok
      assert Task.await(input) in [:ok, {:error, :rebuilding}]
      await(fn -> :run_finished in types(context) end)
      await(fn -> Shifu.status(agent).assigns == %{seen: length(types(context))} end)
    end

    test "a plugin that breaks on the Tape holds up everything but a stop", context do
      agent = start(context)
      :ok = Shifu.send_input(agent, "m1", "hi")
      :ok = Shifu.close_session(context.id)

      break = [apply_entry: fn _session, _entry -> Process.exit(self(), :kill) end]
      propose = [propose: fn _session -> {:ok, [call("a")]} end]
      agent = start(context, plugins: [{Bad, break}, {Last, propose}])
      await(fn -> match?([%PluginCrash{plugin: Bad}], Shifu.status(agent).broken) end)
      assert Shifu.stop(agent, "s1", :run) == :ok
      await(fn -> types(context) == [:input_received, :stop_requested, :run_finished] end)
    end
  end

  test "a stop that can't be written ends the round, too", context do
    hang = hangs(self(), fn _session -> true end)
    propose = fn session -> if session.run, do: hang.(session), else: :pass end
    agent = start(context, plugins: [{Bad, propose: propose}])
    :ok = Shifu.send_input(agent, "m1", "hi")
    first = hanging()
    FaultyTape.break(context.faults, :append, :error)
    assert Shifu.stop(agent, "s1", :run) == {:error, :broken}
    refute Process.alive?(first)
    hanging()
    assert Shifu.stop(agent, "s1", :run) == :ok
    await(fn -> List.last(types(context)) == :run_finished end)
  end

  test "a round that writes comes back to what was asked after a stop", context do
    hang = hangs(self(), &(&1.type == :custom))

    prepare = fn _session, entry ->
      hang.(entry)
      entry
    end

    propose = fn session ->
      if session.run != nil and session.position < 3,
        do: {:ok, [custom("note", nil)]},
        else: :pass
    end

    agent = start(context, plugins: [{Bad, prepare_entry: prepare}, {Last, propose: propose}])
    :ok = Shifu.send_input(agent, "m1", "hi")
    hanging()
    assert Shifu.stop(agent, "s1", :run) == :ok
    await(fn -> types(context) == [:input_received, :stop_requested, :run_finished] end)
    assert %Entry{data: %{reason: :stopped}} = List.last(entries(context))
    refute_received {:hanging, _pid}
  end
end
