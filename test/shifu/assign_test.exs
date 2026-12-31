defmodule Shifu.AssignTest do
  use Shifu.SessionCase, async: true

  import Shifu.Plugin, only: [assign: 2, assign: 3, custom: 2, input: 1, put_private: 3]

  alias Shifu.Caller
  alias Shifu.Entry
  alias Shifu.PluginCrash

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  defp assigned(context),
    do:
      for(%{type: :assigns_changed, data: data} <- entries(context), do: {data.by, data.assigns})

  defp assigns(context), do: Shifu.status(Shifu.thread(context.id)).assigns

  # Has the calls made, and waits for the end of the Run.
  defp run(context, calls, toolbox, plugins \\ []) do
    calls = for {name, opts} <- calls, do: {name, %{}, opts}

    session =
      start(context, plugins: Enum.concat(plugins, [{Caller, calls: calls}]), toolbox: toolbox)

    :ok = send_and_wait(session, "m1", "go")
    session
  end

  defp finished(context), do: await(fn -> List.last(types(context)) == :run_finished end)

  defp waits(test \\ self()) do
    fn _args, context ->
      send(test, {:running, context.call_id, self()})
      receive(do: ({:return, result} -> result))
    end
  end

  defp running(id) do
    assert_receive {:running, ^id, pid}, 2_000
    pid
  end

  defp returns(result), do: [run: fn _args, _context -> result end]

  describe "the application" do
    test "sets a value, which is on the Tape", context do
      session = start(context)
      assert Shifu.assign(session, :mode, :plan) == :ok
      assert Shifu.assign(session, :title, "Fix it") == :ok
      assert assigns(context) == %{mode: :plan, title: "Fix it"}

      assert [%{type: :assigns_changed, data: data}, _title] = entries(context)
      assert data == %{entry_id: nil, by: :app, assigns: %{mode: :plan}, beside: nil, meta: %{}}
    end

    test "sets several at once, and sends them again without writing them twice", context do
      session = start(context)
      entry = Entry.assigns_changed(%{mode: :plan, title: "Fix it"}, meta: %{channel: "web"})
      assert Shifu.append(session, "a1", entry) == :ok
      assert Shifu.assign(session, :mode, :act) == :ok
      assert Shifu.append(session, "a1", entry) == :ok
      assert assigns(context) == %{mode: :act, title: "Fix it"}
      assert [%{data: %{meta: %{channel: "web"}}}, %{data: %{meta: %{}}}] = entries(context)
    end

    test "opens no Run and takes part in none", context do
      session = start(context)
      :ok = Shifu.assign(session, :mode, :plan)
      assert Shifu.status(session).run == nil
      :ok = send_and_wait(session, "m1", "hi")
      :ok = Shifu.stop(session, "s1", :run)
      :ok = Shifu.assign(session, :mode, :act)
      assert assigns(context) == %{mode: :act}
    end

    test "can't pretend to be somebody else", context do
      session = start(context)
      entry = put_in(Entry.assigns_changed(%{a: 1}).data.by, First)
      :ok = Shifu.append(session, "a1", put_in(entry.data.beside, {"main", 7}))
      assert [%{data: %{by: :app, beside: nil}}] = entries(context)
    end
  end

  describe "a tool" do
    test "sets values with its result, written together", context do
      run(context, [{"name", []}], %{"name" => returns({:ok, 1, assigns: %{title: "Fix it"}})})
      finished(context)

      assert [_run, _input, _request, result, assigned, _end] = entries(context)
      assert %{type: :call_finished, data: %{outcome: :ok, value: 1}} = result
      assert %{type: :assigns_changed, data: %{by: "name", beside: {"main", 5}}} = assigned
      assert assigned.written_at == result.written_at
      assert assigns(context) == %{title: "Fix it"}
    end

    test "does so also if it failed or can't tell", context do
      run(context, [{"a", []}, {"b", []}], %{
        "a" => returns({:error, :full, assigns: %{a: 1}}),
        "b" => returns({:unknown, :no_answer, assigns: %{b: 2}})
      })

      finished(context)
      assert assigns(context) == %{a: 1, b: 2}
    end

    test "writes nothing more if there is nothing to set", context do
      run(context, [{"a", []}], %{"a" => returns({:ok, 1, assigns: %{}})})
      finished(context)

      assert types(context) == [
               :run_started,
               :input_received,
               :call_requested,
               :call_finished,
               :run_finished
             ]
    end

    test "sets nothing if what it returns isn't valid", context do
      schema = [output_schema: %{type: "string"}]

      run(context, [{"a", []}, {"b", []}, {"c", []}], %{
        "a" => schema ++ returns({:ok, 1, assigns: %{a: 1}}),
        "b" => returns({:ok, 1, assign: %{a: 1}}),
        "c" => returns({:ok, 1, assigns: [a: 1]})
      })

      finished(context)
      assert assigned(context) == []

      for %{type: :call_finished, data: data} <- entries(context),
          do: assert(%{outcome: :error, value: {:invalid_output, [_message], _returned}} = data)
    end

    test "sets nothing if its result is denied", context do
      deny = fn _session, entry ->
        if entry.type == :call_finished, do: {:deny, "no"}, else: :ok
      end

      run(context, [{"a", []}], %{"a" => returns({:ok, 1, assigns: %{a: 1}})}, [
        {First, check_entry: deny}
      ])

      finished(context)
      assert assigns(context) == %{}
      assert %{data: %{outcome: :result_denied}} = Enum.at(entries(context), 3)
    end

    test "has its result denied with the values", context do
      deny = fn _session, entry ->
        if entry.type == :assigns_changed, do: {:deny, "no"}, else: :ok
      end

      run(context, [{"a", []}], %{"a" => returns({:ok, 1, assigns: %{a: 1}})}, [
        {First, check_entry: deny}
      ])

      finished(context)
      assert assigned(context) == []

      assert %{data: %{outcome: :result_denied, value: %{was: :ok, reason: "no"}}} =
               Enum.at(entries(context), 3)
    end

    test "in the background sets them when it ends", context do
      session = run(context, [{"a", []}], %{"a" => [background: true, run: waits()]})
      worker = running({"main", 4})
      await(fn -> :run_finished in types(context) end)
      assert Shifu.status(session).assigns == %{}
      send(worker, {:return, {:ok, 1, assigns: %{a: 1}}})
      await(fn -> assigns(context) == %{a: 1} end)
    end

    test "sets nothing if it is stopped first", context do
      session = run(context, [{"a", []}], %{"a" => [run: waits()]})
      worker = running({"main", 4})
      monitor = Process.monitor(worker)
      :ok = Shifu.stop(session, "s1", :run)
      # Until then its result would still count.
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2_000
      send(worker, {:return, {:ok, 1, assigns: %{a: 1}}})
      finished(context)
      assert assigns(context) == %{}
    end

    test "that ends after the Tape was read again still sets them once", context do
      run(context, [{"a", []}], %{"a" => [run: waits()]})
      worker = running({"main", 4})
      reread(context)
      send(worker, {:return, {:ok, 1, assigns: %{a: 1}}})
      finished(context)
      assert assigned(context) == [{"a", %{a: 1}}]
    end

    test "doesn't lose them while a plugin breaks on its result", context do
      {:ok, broken} = Agent.start_link(fn -> true end)

      break = fn _session, entry ->
        if entry.type == :assigns_changed and Agent.get(broken, & &1),
          do: raise("oops"),
          else: :ok
      end

      session =
        run(context, [{"a", []}], %{"a" => returns({:ok, 1, assigns: %{a: 1}})}, [
          {First, check_entry: break}
        ])

      await(fn -> match?([%PluginCrash{}], Shifu.status(session).broken) end)
      Agent.update(broken, fn true -> false end)
      :ok = Shifu.ask_again(session)
      finished(context)
      assert assigned(context) == [{"a", %{a: 1}}]
    end
  end

  describe "a plugin" do
    test "that breaks and may be skipped loses nothing of what a tool set", context do
      break = fn _session, entry ->
        if entry.type == :call_finished, do: raise("oops"), else: entry
      end

      run(context, [{"a", []}], %{"a" => returns({:ok, 1, assigns: %{a: 1}})}, [
        {First, prepare_entry: break, on_crash: :skip}
      ])

      await(fn -> retrying?(context) end)
      more_tries(context)
      finished(context)
      assert assigns(context) == %{a: 1}
    end

    test "proposes values", context do
      propose = fn session ->
        if session.assigns[:mode], do: :pass, else: {:ok, [assign(:mode, :plan), input("hi")]}
      end

      start(context, plugins: [{First, propose: propose}])
      await(fn -> types(context) == [:assigns_changed, :input_received] end)
      assert assigned(context) == [{First, %{mode: :plan}}]
    end

    test "adds them to an entry, and the last one wins", context do
      count = fn
        _session, %{type: :input_received} = entry -> {entry, [assign(:n, 1), assign(:n, 2)]}
        _session, entry -> entry
      end

      session = start(context, plugins: [{First, prepare_entry: count}])
      :ok = send_and_wait(session, "m1", "hi")
      assert assigned(context) == [{First, %{n: 1}}, {First, %{n: 2}}]
      assert assigns(context) == %{n: 2}

      beside = for %{type: :assigns_changed, data: data} <- entries(context), do: data.beside
      assert beside == [{"main", 3}, {"main", 3}]
    end

    test "has the word after a tool on the same key", context do
      add = fn
        _session, %{type: :call_finished} = entry -> {entry, [assign(:a, :plugin)]}
        _session, entry -> entry
      end

      run(context, [{"a", []}], %{"a" => returns({:ok, 1, assigns: %{a: :tool}})}, [
        {First, prepare_entry: add}
      ])

      finished(context)
      assert assigned(context) == [{"a", %{a: :tool}}, {First, %{a: :plugin}}]
      assert assigns(context) == %{a: :plugin}
    end

    test "changes and denies what others set", context do
      clean = fn
        _session, %{type: :assigns_changed} = entry -> put_in(entry.data.assigns[:key], "***")
        _session, entry -> entry
      end

      deny = fn
        _session, %{type: :assigns_changed, data: %{by: :app, assigns: %{mode: _mode}}} ->
          {:deny, "no"}

        _session, _entry ->
          :ok
      end

      session =
        start(context, plugins: [{First, revise_entry: clean}, {Second, check_entry: deny}])

      assert Shifu.assign(session, :key, "secret") == :ok
      assert Shifu.assign(session, :mode, :act) == {:rejected, "no"}
      assert assigns(context) == %{key: "***"}
    end

    test "sees the value already there, and may still change it", context do
      double = fn
        state, %{type: :assigns_changed, data: %{assigns: %{n: n}}} ->
          state |> put_private(:saw, state.assigns.n) |> assign(:n, 2 * n)

        state, _entry ->
          state
      end

      session = start(context, plugins: [{First, apply_entry: double}])
      :ok = Shifu.assign(session, :n, 2)
      assert assigns(context) == %{n: 4}
      crash(context)
      await(fn -> match?(%{state: :ready, assigns: %{n: 4}}, Shifu.status(session)) end)
    end

    test "is told if it mixes the two up", context do
      for {callback, answer} <- [
            apply_entry: fn _session, _entry -> assign(:a, 1) end,
            prepare_entry: fn session, entry -> {entry, [assign(session, :a, 1)]} end
          ] do
        context = %{context | id: "#{context.id} #{callback}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        session = start(context, plugins: [{First, [{callback, answer}]}])
        :ok = Shifu.subscribe(session)
        input = Task.async(fn -> send_and_wait(session, "m1", "hi") end)

        assert_receive {:shifu, _id,
                        {:notice, {:plugin_crashed, %PluginCrash{callback: ^callback} = crash}}},
                       2_000

        # The list of plugins is on the Tape already, and the input waits behind that.
        about = if callback == :apply_entry, do: :plugins_changed, else: :input_received
        assert crash.about == about
        assert Task.shutdown(input) == nil
      end
    end

    test "adds no more than 100, custom entries and values together", context do
      add = fn
        _session, %{type: :input_received} = entry ->
          {entry, List.duplicate(assign(:n, 1), 60) ++ List.duplicate(custom("c", 1), 41)}

        _session, entry ->
          entry
      end

      session = start(context, plugins: [{First, prepare_entry: add}])
      :ok = Shifu.subscribe(session)
      {:ok, _input} = Shifu.push(session, {:user, "hi"}, id: "m1")
      assert_receive {:shifu, _id, {:notice, {:plugin_crashed, crash}}}, 2_000
      assert %PluginCrash{reason: {:too_many_added, 100}} = crash
    end
  end

  test "values that aren't plain data are kept as they are", context do
    session = start(context)
    fun = fn -> :hi end
    :ok = Shifu.assign(session, :pid, self())
    :ok = Shifu.assign(session, :fun, fun)
    assert assigns(context) == %{pid: self(), fun: fun}
  end
end
