defmodule Shifu.AssignTest do
  use Shifu.SessionCase, async: true

  import Shifu.Plugin, only: [assign: 2, assign: 3, custom: 2, input: 1, put_private: 3]

  alias Shifu.Entry
  alias Shifu.PluginCrash

  defmodule First do
    use Shifu.Scripted
  end

  defmodule Second do
    use Shifu.Scripted
  end

  defp assigned(context),
    do: for(%{type: :assigned, data: data} <- entries(context), do: {data.by, data.assigns})

  defp assigns(context), do: Shifu.status(Shifu.agent(context.id)).assigns

  describe "the application" do
    test "sets a value, which is on the Tape", context do
      agent = start(context)
      assert Shifu.assign(agent, :mode, :plan) == :ok
      assert Shifu.assign(agent, :title, "Fix it") == :ok
      assert assigns(context) == %{mode: :plan, title: "Fix it"}

      assert [%{type: :assigned, data: data}, _title] = entries(context)
      assert data == %{entry_id: nil, by: :app, assigns: %{mode: :plan}, beside: nil}
    end

    test "sets several at once, and sends them again without writing them twice", context do
      agent = start(context)
      entry = Entry.assigned(%{mode: :plan, title: "Fix it"})
      assert Shifu.append(agent, "a1", entry) == :ok
      assert Shifu.assign(agent, :mode, :act) == :ok
      assert Shifu.append(agent, "a1", entry) == :ok
      assert assigns(context) == %{mode: :act, title: "Fix it"}
      assert types(context) == [:assigned, :assigned]
    end

    test "opens no Run and takes part in none", context do
      agent = start(context)
      :ok = Shifu.assign(agent, :mode, :plan)
      assert Shifu.status(agent).run == nil
      :ok = Shifu.send_input(agent, "m1", "hi")
      :ok = Shifu.stop(agent, "s1", :run)
      :ok = Shifu.assign(agent, :mode, :act)
      assert assigns(context) == %{mode: :act}
    end

    test "can't pretend to be somebody else", context do
      agent = start(context)
      entry = put_in(Entry.assigned(%{a: 1}).data.by, First)
      :ok = Shifu.append(agent, "a1", put_in(entry.data.beside, 7))
      assert [%{data: %{by: :app, beside: nil}}] = entries(context)
    end
  end

  describe "a plugin" do
    test "proposes values", context do
      propose = fn session ->
        if session.assigns[:mode], do: :pass, else: {:ok, [assign(:mode, :plan), input("hi")]}
      end

      start(context, plugins: [{First, propose: propose}])
      await(fn -> types(context) == [:assigned, :input_received] end)
      assert assigned(context) == [{First, %{mode: :plan}}]
    end

    test "adds them to an entry, and the last one wins", context do
      count = fn
        _session, %{type: :input_received} = entry -> {entry, [assign(:n, 1), assign(:n, 2)]}
        _session, entry -> entry
      end

      agent = start(context, plugins: [{First, prepare_entry: count}])
      :ok = Shifu.send_input(agent, "m1", "hi")
      assert assigned(context) == [{First, %{n: 1}}, {First, %{n: 2}}]
      assert assigns(context) == %{n: 2}
      assert [1, 1] = for(%{type: :assigned, data: data} <- entries(context), do: data.beside)
    end

    test "changes and denies what others set", context do
      clean = fn
        _session, %{type: :assigned} = entry -> put_in(entry.data.assigns[:key], "***")
        _session, entry -> entry
      end

      deny = fn
        _session, %{type: :assigned, data: %{by: :app, assigns: %{mode: _mode}}} -> {:deny, "no"}
        _session, _entry -> :ok
      end

      agent = start(context, plugins: [{First, revise_entry: clean}, {Second, check_entry: deny}])
      assert Shifu.assign(agent, :key, "secret") == :ok
      assert Shifu.assign(agent, :mode, :act) == {:rejected, "no"}
      assert assigns(context) == %{key: "***"}
    end

    test "sees the value already there, and may still change it", context do
      double = fn
        session, %{type: :assigned, data: %{assigns: %{n: n}}} ->
          session |> put_private(:saw, session.assigns.n) |> assign(:n, 2 * n)

        session, _entry ->
          session
      end

      agent = start(context, plugins: [{First, apply_entry: double}])
      :ok = Shifu.assign(agent, :n, 2)
      assert assigns(context) == %{n: 4}
      crash(context)
      await(fn -> match?(%{state: :ready, assigns: %{n: 4}}, Shifu.status(agent)) end)
    end

    test "is told if it mixes the two up", context do
      for {callback, answer} <- [
            apply_entry: fn _session, _entry -> assign(:a, 1) end,
            prepare_entry: fn session, entry -> {entry, [assign(session, :a, 1)]} end
          ] do
        context = %{context | id: "#{context.id} #{callback}"}
        on_exit(fn -> Shifu.close_session(context.id) end)
        agent = start(context, plugins: [{First, [{callback, answer}]}])
        assert {:error, %PluginCrash{callback: ^callback}} = Shifu.send_input(agent, "m1", "hi")
      end
    end

    test "adds no more than 100, custom entries and values together", context do
      add = fn
        _session, %{type: :input_received} = entry ->
          {entry, List.duplicate(assign(:n, 1), 60) ++ List.duplicate(custom("c", 1), 41)}

        _session, entry ->
          entry
      end

      agent = start(context, plugins: [{First, prepare_entry: add}])

      assert {:error, %PluginCrash{reason: {:too_many_added, 100}}} =
               Shifu.send_input(agent, "m1", "hi")
    end
  end

  test "values that aren't plain data are kept as they are", context do
    agent = start(context)
    fun = fn -> :hi end
    :ok = Shifu.assign(agent, :pid, self())
    :ok = Shifu.assign(agent, :fun, fun)
    assert assigns(context) == %{pid: self(), fun: fun}
  end
end
