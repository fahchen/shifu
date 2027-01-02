defmodule Shifu.ContinueForkTest do
  @moduledoc "Forks that go on after they have answered, and those that are closed."

  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Held
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Queue
  alias Shifu.SmallForking
  alias Shifu.SmallLoop
  alias Shifu.Starting

  defmodule Gatekeeper do
    use Shifu.Scripted, only: [:check_entry]
  end

  defmodule Breaks do
    use Shifu.Scripted, only: []
  end

  # The model answers by the last thing it was told and the results it has since then, as `plan`
  # of the test says. `:ask` has the test say what comes.
  setup context do
    test = self()
    plan = start_supervised!({Agent, fn -> fn _told, _results -> "ok" end end})

    model = fn _args, %{session: %{assigns: %{messages: messages}}, line: line} ->
      {since, before} = messages |> Enum.reverse() |> Enum.split_while(&(&1.role != :user))
      told = hd(before).content
      send(test, {:asked, line, messages})

      results = for %{role: :tool} = one <- Enum.reverse(since), do: one

      case Agent.get(plan, & &1).(told, results) do
        :ask ->
          send(test, {:waiting, told, self()})
          receive(do: ({:say, answer} -> answered(answer)))

        answer ->
          answered(answer)
      end
    end

    tests = fn _args, %{line: line} ->
      send(test, {:testing, line, self()})
      receive(do: ({:return, result} -> result))
    end

    toolbox = %{"model" => [run: model], "tests" => [run: tests, background: true]}
    on_exit(fn -> assert Shifu.ForkRules.problems(Forked.tape(context)) == [] end)
    Map.merge(context, %{plan: plan, toolbox: toolbox})
  end

  defp answered(text) when is_binary(text), do: {:ok, %{text: text, tools: []}}

  defp answered(tools),
    do: {:ok, %{text: nil, tools: for({name, args} <- tools, do: %{name: name, args: args})}}

  defp options(context, plugins),
    do: [plugins: plugins ++ [SmallForking, SmallLoop], toolbox: context.toolbox]

  defp open(context, plugins \\ []), do: start(context, options(context, plugins))

  defp plan(context, plan), do: Agent.update(context.plan, fn _old -> plan end)

  defp continue(line, task, args \\ %{}),
    do: {"continue_fork", Map.merge(%{"line" => line, "task" => task}, args)}

  # One that the application has opened and that has answered.
  defp idle(context, session, id, opts \\ []) do
    :ok = fork_and_wait(session, id, [id: id, meta: %{wake: false}] ++ opts)
    assert {:ok, _text} = await(fn -> Forked.outcome(context, id) end)
    name = Forked.name(context, id)
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)
    rest(context)
    name
  end

  defp waiting(task) do
    assert_receive {:waiting, ^task, pid}
    pid
  end

  defp over(context, session) do
    await(fn -> match?(%{run: nil, calls: calls} when calls == %{}, Shifu.status(session)) end)
    rest(context).runtime.kernel.session
  end

  # Waits until a line has nothing to do and its model has said that last.
  defp said(%{id: id}, line, text) do
    await(fn ->
      case Shifu.status(id, line: line) do
        %{run: nil, assigns: %{messages: messages}} -> List.last(texts(messages)) == text
        _not_yet -> false
      end
    end)
  end

  # The model of the main line says "done" when it has all results.
  defp done(context, session) do
    said(context, "main", "done")
    over(context, session)
  end

  # The call of the model that has a fork go on.
  defp continuing(session) do
    await(fn ->
      calls = Shifu.status(session).calls
      Enum.find_value(calls, fn {id, %{tool: tool}} -> tool == "continue_fork" && id end)
    end)
  end

  defp results(session, tool),
    do:
      for(%{role: :tool, name: ^tool, content: content} <- session.assigns.messages, do: content)

  defp texts(messages) do
    for %{content: content} <- messages, do: with(%{text: text} <- content, do: text)
  end

  defp asked(context, line \\ "main") do
    for %{type: :call_requested, data: %{tool: "model"}} = e <- Forked.line(context, line), do: e
  end

  defp types(context, line, type),
    do: for(%{type: ^type} = entry <- Forked.line(context, line), do: entry)

  # As if the power was cut.
  defp cut(context) do
    supervisor = Names.whereis({:session, context.id})
    monitor = Process.monitor(supervisor)
    Process.exit(supervisor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^supervisor, :killed}
  end

  defp again(context), do: start_again(context, options(context, []))

  defp thread_of(context, line), do: Names.whereis({:thread, Names.line(context.id, line)})

  defp push(session, line, id, text) do
    {:ok, ref} = Shifu.push(session, {:user, text}, id: id, line: line)
    Shifu.await_reply(ref, 3_000)
  end

  # Whoever asks while its processes end does so again.
  defp later(fun), do: await(fn -> with {:error, _not_now} <- fun.(), do: nil end)

  describe "a fork of the model" do
    test "works three times, each for a call of its own, and remembers", context do
      plan(context, fn
        "go", [] -> [{"fork", %{"task" => "a"}}]
        "go", [%{note: note}] -> [continue(line_in(note), "b")]
        "go", [%{note: note}, _second] -> [continue(line_in(note), "c")]
        "go", _all -> "done"
        task, [] -> "did #{task}"
      end)

      session = open(context)
      :ok = send_and_wait(session, "m1", "go")
      state = done(context, session)

      assert results(state, "fork") == [ok: "did a"]
      assert results(state, "continue_fork") == [ok: "did b", ok: "did c"]
      [line] = Map.keys(Shifu.status(session).forks)

      assert_receive {:asked, ^line, [_go, _forks, _result, _task, _a, _b, _did, _c] = messages}
      assert ["a", "did a", "b", "did b", "c"] = Enum.take(texts(messages), -5)

      calls = for %{type: :call_requested} = e <- Forked.line(context, "main"), do: e
      about = for %{data: %{tool: tool}} = e <- calls, tool != "model", do: Entry.position(e)

      reported = for %{data: data} <- types(context, line, :fork_reported), do: data
      assert Enum.map(reported, & &1.calls) == Enum.map(about, &[&1])

      for call <- about do
        assert [_one] =
                 for(
                   %{data: %{call_id: ^call}} = e <- types(context, "main", :call_finished),
                   do: e
                 )
      end
    end

    defp line_in(note), do: note |> then(&Regex.run(~r/line "([^"]+)"/, &1)) |> List.last()

    test "gives each of two calls that it did at once the same answer", context do
      session = open(context)

      # It is at something else when it is told both.
      line = idle(context, session, "a")

      plan(context, fn
        "a", _results -> "did a"
        "wait", _results -> :ask
        "go", [] -> [continue(line, "b"), continue(line, "c")]
        "go", _results -> "done"
        told, _results -> "did #{told}"
      end)

      assert push(session, line, "m0", "wait") == :ok
      busy = waiting("wait")
      :ok = send_and_wait(session, "m1", "go")
      fork = thread_of(context, line)
      await(fn -> Queue.count(:sys.get_state(fork).runtime.queue) == 2 end)
      send(busy, {:say, "waited"})

      state = done(context, session)
      assert [ok: same, ok: same] = results(state, "continue_fork")
      assert same == "did c"
      assert [_first, %{data: %{calls: [_one, _other]}}] = types(context, line, :fork_reported)
    end

    test "goes on for one of two calls when the other is stopped", context do
      session = open(context)
      line = idle(context, session, "a")

      plan(context, fn
        "go", [] -> [continue(line, "b"), continue(line, "c")]
        "go", _results -> "done"
        _told, _results -> :ask
      end)

      for {stops, results} <- [
            {1, [cancelled: nil, ok: "did c"]},
            {2, [cancelled: nil, cancelled: nil]}
          ] do
        assert push(session, line, "m#{stops}", "wait") == :ok
        busy = waiting("wait")
        :ok = send_and_wait(session, "go #{stops}", "go")
        fork = thread_of(context, line)
        await(fn -> Queue.count(:sys.get_state(fork).runtime.queue) == 2 end)
        send(busy, {:say, "waited"})
        model = waiting("c")
        monitor = Process.monitor(model)

        calls =
          for {id, %{tool: "continue_fork"}} <- Enum.sort(Shifu.status(session).calls), do: id

        for id <- Enum.take(calls, stops), do: assert(Shifu.stop(session, {:s, id}, id) == :ok)

        if stops == 1 do
          [first, _other] = calls
          await(fn -> not is_map_key(Shifu.status(session).calls, first) end)
          send(model, {:say, "did c"})
        end

        assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
        await(fn -> length(types(context, line, :fork_reported)) == 1 + stops end)
        assert session |> over_with(context, 2 * stops) |> Enum.take(-2) == results
      end
    end

    defp over_with(session, context, count) do
      await(fn ->
        all = context |> over(session) |> results("continue_fork")
        length(all) == count && all
      end)
    end

    test "has to be one of its own, and open", context do
      session = open(context)
      line = idle(context, session, "a")
      assert Shifu.close_fork(session, line) == :ok

      plan(context, fn
        "go", [] -> [continue(line, "b"), continue("77", "b"), {"close_fork", %{"line" => "77"}}]
        "go", _results -> "done"
      end)

      :ok = send_and_wait(session, "m1", "go")
      state = done(context, session)
      assert [{:denied, closed}, {:denied, unknown}] = results(state, "continue_fork")
      assert inspect(closed) =~ "fork_closed"
      assert inspect(unknown) =~ "no_such_line"
      assert [{:denied, _unknown}] = results(state, "close_fork")
    end

    test "is closed by the model, twice is as good as once", context do
      session = open(context)
      line = idle(context, session, "a")

      plan(context, fn
        "go", results when length(results) < 2 -> [{"close_fork", %{"line" => line}}]
        "go", _results -> "done"
      end)

      :ok = send_and_wait(session, "m1", "go")
      state = done(context, session)
      assert results(state, "close_fork") == [ok: nil, ok: nil]
      assert [%{data: %{reason: :closed}}] = types(context, line, :fork_closed)
      assert later(fn -> push(session, line, "m2", "more") end) == {:rejected, :fork_closed}
      await(fn -> thread_of(context, line) == nil end)
    end

    test "that is stopped or takes too long stays, and goes on with the next one", context do
      session = open(context)

      plan(context, fn
        "a", _results -> "did a"
        "wait" <> _which, _results -> :ask
        _task, _results -> "did it"
      end)

      call = fn id, line, task ->
        plan = Agent.get(context.plan, & &1)

        plan(context, fn
          ^id, [] -> [continue(line, task)]
          ^id, _results -> "done"
          told, results -> plan.(told, results)
        end)

        :ok = send_and_wait(session, id, id)
      end

      last = fn -> context |> done(session) |> results("continue_fork") |> List.last() end

      line = idle(context, session, "a")
      call.("go 1", line, "wait 1")
      stopped = Process.monitor(waiting("wait 1"))
      id = continuing(session)
      assert Shifu.stop(session, "s1", id) == :ok
      assert_receive {:DOWN, ^stopped, :process, _pid, _reason}
      assert last.() == {:cancelled, nil}

      call.("go 2", line, "b")
      assert last.() == {:ok, "did it"}

      line = idle(context, session, "b", timeout: 100)
      call.("go 3", line, "wait 2")
      late = Process.monitor(waiting("wait 2"))
      assert_receive {:DOWN, ^late, :process, _pid, _reason}, 2_000
      assert last.() == {:error, :timeout}

      call.("go 4", line, "b")
      assert last.() == {:ok, "did it"}
      assert types(context, line, :fork_closed) == []
    end
  end

  describe "the application" do
    test "talks to an idle fork, and the model hears of it with its next request", context do
      session = open(context)
      line = idle(context, session, "a")
      requests = length(asked(context))

      assert push(session, line, "m1", "b") == :ok
      copy = await(fn -> List.first(types(context, "main", :fork_reported)) end)
      assert %{fork: ^line, outcome: :ok, value: "ok", calls: []} = copy.data
      over(context, session)
      assert length(asked(context)) == requests

      last = List.last(types(context, line, :fork_reported))
      assert Entry.position(last) == copy.data.at

      assert send_and_wait(session, "m2", "and?") == :ok
      over(context, session)
      assert length(asked(context)) == requests + 1
      assert_receive {:asked, "main", messages}

      assert [%{role: :tool, source: {:fork, ^line}, content: {:ok, "ok"}}] =
               for(%{role: :tool, source: {:fork, _line}} = one <- messages, do: one)
    end

    test "closes one that is at work, and the call for that is cancelled", context do
      plan(context, fn _told, _results -> :ask end)
      session = open(context)
      :ok = fork_and_wait(session, "a", id: "a")
      model = Process.monitor(waiting("a"))
      line = Forked.name(context, "a")

      assert Shifu.close_fork(session, line) == :ok
      assert_receive {:DOWN, ^model, :process, _pid, _reason}
      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
      assert %{type: :fork_closed} = List.last(Forked.line(context, line))
    end

    test "closes one that hasn't opened its line", context do
      session = open(context)
      line = Names.whereis({:session, context.id})
      :ok = Supervisor.terminate_child(line, :forks)
      :ok = fork_and_wait(session, "a", id: "a")
      name = await(fn -> Forked.name(context, "a") end)

      assert Shifu.close_fork(session, name) == :ok
      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
      assert Forked.line(context, name) == []
      {:ok, _pid} = Supervisor.restart_child(line, :forks)
      assert later(fn -> push(session, name, "m1", "b") end) == {:rejected, :fork_closed}
    end

    test "closes one with all below it", context do
      session = open(context)
      outer = idle(context, session, "a")
      :ok = fork_and_wait(session, "b", id: "b", line: outer)
      await(fn -> Forked.outcome(context, "b") end)
      inner = Forked.name(context, "b")

      assert Shifu.close_fork(session, outer) == :ok
      assert later(fn -> Shifu.close_fork(session, inner) end) == :ok
      assert later(fn -> push(session, inner, "m1", "x") end) == {:rejected, :fork_closed}
      refute is_map_key(Shifu.status(session), :forks)
      await(fn -> thread_of(context, outer) == nil end)
      assert Shifu.close_fork(session, inner) == :ok
    end
  end

  describe "after a restart" do
    test "an idle fork is listed and isn't started until somebody wants it", context do
      session = open(context)
      outer = idle(context, session, "a")
      :ok = fork_and_wait(session, "b", id: "b", line: outer)
      await(fn -> Forked.outcome(context, "b") end)
      inner = Forked.name(context, "b")
      await(fn -> match?(%{run: nil}, Shifu.status(session, line: outer)) end)
      :ok = Shifu.close_session(context.id)

      session = again(context)
      rest(context)
      idle = %{state: :idle}
      assert Shifu.status(session).forks == %{outer => idle, inner => idle}
      assert Shifu.status(session, line: inner) == idle
      assert thread_of(context, outer) == nil

      # The one above has to be there for that.
      assert push(session, inner, "m1", "c") == :ok
      assert thread_of(context, outer) != nil

      copy =
        await(fn -> List.first(types(context, outer, :fork_reported) -- own(context, outer)) end)

      assert %{fork: ^inner, outcome: :ok} = copy.data

      assert ["b", "ok", "c", "ok"] ==
               context |> said(inner) |> Enum.take(-4)
    end

    defp own(context, line),
      do: for(%{data: %{fork: ^line}} = e <- types(context, line, :fork_reported), do: e)

    defp said(context, line) do
      await(fn ->
        match?(%{run: nil, calls: calls} when calls == %{}, Shifu.status(context.id, line: line))
      end)

      texts(Shifu.status(context.id, line: line).assigns.messages)
    end

    test "one that is asked for something else than work answers that", context do
      session = open(context)
      line = idle(context, session, "a")
      :ok = Shifu.close_session(context.id)
      session = again(context)

      assert Shifu.append(session, "n1", Entry.custom_recorded("note", 1), line: line) == :ok
      assert %{run: nil, state: :ready} = Shifu.status(session, line: line)
      :ok = Shifu.close_session(context.id)
      session = again(context)
      assert Shifu.close_fork(session, line) == :ok
      # Nobody had to start it for that.
      assert thread_of(context, line) == nil
      assert [%{data: %{reason: :closed}}] = types(context, line, :fork_closed)
    end

    test "a call between the report and its outcome has both once", context do
      session = open(context)
      line = idle(context, session, "a")

      plan(context, fn
        "go", [] -> [continue(line, "b")]
        "go", _results -> "done"
        "b", _results -> :ask
      end)

      :ok = send_and_wait(session, "m1", "go")
      model = waiting("b")
      rest(context)
      # The answer and the end of the Run, then the report.
      FaultyTape.after_group(context.faults, 2, fn -> :ok end)
      supervisor = Names.whereis({:session, context.id})

      FaultyTape.break(
        context.faults,
        :append,
        {:after, fn -> Process.exit(supervisor, :kill) end}
      )

      monitor = Process.monitor(supervisor)
      send(model, {:say, "did b"})
      assert_receive {:DOWN, ^monitor, :process, ^supervisor, _reason}
      assert [_first, %{data: %{calls: [call]}}] = types(context, line, :fork_reported)
      refute Enum.any?(types(context, "main", :call_finished), &(&1.data.call_id == call))

      session = again(context)
      state = done(context, session)
      assert results(state, "continue_fork") == [ok: "did b"]
      assert [_first, _second] = types(context, line, :fork_reported)
      assert thread_of(context, line) == nil
    end

    test "the model hears that the tests of a fork were cut off, and has them run again",
         context do
      plan(context, fn
        "go", [] -> [{"fork", %{"task" => "test"}}]
        "go", [%{note: note}] -> [continue(line_in(note), after_loss(note))]
        "go", _results -> "done"
        "test" <> _again, [] -> [{"tests", %{}}]
        "test" <> _again, [%{content: {:running, _note}}] -> "they run"
        "test" <> _again, results -> "then #{inspect(List.last(results).content)}"
      end)

      session = open(context)
      :ok = send_and_wait(session, "m1", "go")
      assert_receive {:testing, line, _tests}

      said(context, line, "they run")

      cut(context)

      session = again(context)
      assert_receive {:testing, ^line, tests}
      await(fn -> match?(%{run: nil}, Shifu.status(session, line: line)) end)
      send(tests, {:return, {:ok, "green"}})

      state = done(context, session)
      assert [{:ok, _they_run}] = results(state, "fork")
      assert [{:ok, answer}] = results(state, "continue_fork")
      assert answer =~ "green"
    end

    test "a fork reports a call lost during a Run that then goes on to its end", context do
      plan(context, fn
        "test", [] -> [{"tests", %{}}]
        "test", _results -> :ask
      end)

      session = open(context)
      :ok = fork_and_wait(session, "test", id: "a")
      waiting("test")
      line = Forked.name(context, "a")
      [%{data: %{call_id: lost}}] = types(context, line, :call_deferred)

      cut(context)
      again(context)
      send(waiting("test"), {:say, "over"})
      assert await(fn -> Forked.outcome(context, "a") end) == {:ok, "over"}
      assert [%{data: %{meta: %{lost: [^lost]}}}] = types(context, line, :fork_reported)
    end

    defp after_loss(note),
      do: if(note =~ "lost: [", do: "test again", else: "nothing")
  end

  describe "a rewind" do
    test "to before a fork closes it, and to after it leaves it as it is", context do
      session = open(context)
      :ok = send_and_wait(session, "m1", "hi")
      over(context, session)
      before = Shifu.status(session).position
      line = idle(context, session, "a")
      since = Shifu.status(session).position
      :ok = send_and_wait(session, "m2", "hi")
      over(context, session)

      assert Shifu.rewind(session, "r1", since) == :ok
      rest(context)
      assert types(context, line, :fork_closed) == []
      assert push(session, line, "m3", "b") == :ok
      await(fn -> types(context, "main", :fork_reported) != [] end)
      over(context, session)

      assert Shifu.rewind(session, "r2", before) == :ok
      assert [%{data: %{reason: :rewound, calls: []}}] = await_closed(context, line)
      assert later(fn -> push(session, line, "m4", "c") end) == {:rejected, :fork_closed}
    end

    test "that takes a fork over closes it, also if it has no processes", context do
      session = open(context)
      line = idle(context, session, "a")
      :ok = Shifu.close_session(context.id)
      session = again(context)
      last = List.last(Forked.line(context, line))

      assert Shifu.rewind(session, "r1", Entry.position(last)) == :ok
      assert [%{data: %{reason: :rewound}}] = await_closed(context, line)
      assert ["a", "ok"] = texts(rest(context).runtime.kernel.session.assigns.messages)
    end

    defp await_closed(context, line),
      do: await(fn -> with [] <- types(context, line, :fork_closed), do: nil end)
  end

  test "a fork that takes over a blank one it has opened isn't opened again", context do
    session = open(context)
    line = idle(context, session, "a")
    :ok = fork_and_wait(session, "b", id: "b", line: line, from: {"main", 0})
    below = await(fn -> Enum.find(Map.keys(Shifu.status(session).forks), &(&1 != line)) end)
    await(fn -> match?([_first, _second], own_reports(context, line)) end)
    [last | _earlier] = context |> Forked.line(below) |> Enum.reverse()

    assert Shifu.rewind(session, "r1", Entry.position(last), line: line) == :ok
    assert push(session, line, "m2", "c") == :ok
    said(context, line, "ok")
    await(fn -> match?([_first, _second, _third], own_reports(context, line)) end)

    assert [%{number: 1}] = types(context, line, :fork_started)
    assert ["b", "ok", "c", "ok"] = texts(Shifu.status(session, line: line).assigns.messages)
  end

  defp own_reports(context, line),
    do: for(%{data: %{fork: ^line}} = entry <- types(context, line, :fork_reported), do: entry)

  test "an idle fork doesn't hold up a change of plugins, and takes the new ones", context do
    child = Held.name({Starting, fun: fn -> Agent.start_link(fn -> nil end) end})
    session = open(context, [child])
    line = idle(context, session, "a")
    assert Shifu.remove_plugin(session, Starting) == :ok
    assert Shifu.add_plugin(session, child) == :ok

    assert push(session, line, "m1", "b") == :ok
    await(fn -> types(context, "main", :fork_reported) != [] end)
    assert is_map_key(Shifu.status(session, line: line).plugins, Starting)
  end

  describe "a fork that can't go on" do
    test "fails the call that waits for it", context do
      session = open(context)
      line = idle(context, session, "a")

      plan(context, fn
        "go", [] -> [continue(line, "b")]
        "go", _results -> "done"
        "b", _results -> :ask
      end)

      :ok = send_and_wait(session, "m1", "go")
      waiting("b")
      Process.exit(Names.whereis({:session, Names.line(context.id, line)}), :kill)

      assert [{:error, reason}] = results(done(context, session), "continue_fork")

      assert [%{data: %{reason: {:failed, _reason}, calls: [_call]}}] =
               types(context, line, :fork_closed)

      assert inspect(reason) =~ "killed"
      assert later(fn -> push(session, line, "m2", "c") end) == {:rejected, :fork_closed}
    end

    test "says so on the line it is from if no call waits", context do
      session = open(context)
      line = idle(context, session, "a")
      assert thread_of(context, line) != nil
      Process.exit(Names.whereis({:session, Names.line(context.id, line)}), :kill)

      assert %{data: %{fork: ^line, outcome: :error}} =
               await(fn -> List.first(types(context, "main", :fork_reported)) end)

      assert Lines.how(rest(context).runtime.kernel.lines, line) == :closed
      assert %{type: :fork_closed} = List.last(Forked.line(context, line))
    end
  end

  test "an idle fork whose plugins can't be had is there for when they can", context do
    broken =
      start_link_supervised!(%{id: :broken, start: {Agent, :start_link, [fn -> false end]}})

    init = fn _thread -> if Agent.get(broken, & &1), do: raise("old options"), else: %{} end
    breaks = Held.name({Breaks, on_crash: :fail_run, init: init})
    toolbox = {Shifu.Toolbox, tools: context.toolbox}
    session = open(context)
    line = idle(context, session, "a", plugins: Held.name([breaks, toolbox, SmallLoop]))
    :ok = Shifu.close_session(context.id)
    Agent.update(broken, fn _works -> true end)
    session = again(context)

    plan(context, fn
      "go" <> _which, [] -> [continue(line, "b")]
      "go" <> _which, _results -> "done"
      _told, _results -> "did b"
    end)

    :ok = send_and_wait(session, "m1", "go 1")
    assert results(done(context, session), "continue_fork") == [error: {:plugin_crashed, Breaks}]
    await(fn -> thread_of(context, line) == nil end)
    assert %{type: :fork_reported} = List.last(Forked.line(context, line))

    Agent.update(broken, fn _works -> false end)
    :ok = send_and_wait(session, "m2", "go 2")

    await(fn ->
      context |> over(session) |> results("continue_fork") |> List.last() == {:ok, "did b"}
    end)
  end

  describe "the time limit of a fork" do
    test "counts anew if nobody knew at first that the last report was written", context do
      session = open(context)
      lose_answer(context.faults, :fork_reported)
      line = idle(context, session, "a", timeout: 60_000)
      fork = thread_of(context, line)
      await(fn -> match?(%{deadline: nil, word: nil}, :sys.get_state(fork)) end)
      assert [_one] = own_reports(context, line)
    end

    defp lose_answer(faults, type) do
      append = fn id, line, expected, entries, opts ->
        :ok = Shifu.Tape.Memory.append(id, line, expected, entries, Keyword.take(opts, [:server]))

        if Enum.any?(entries, &(&1.type == type)),
          do: {:error, :broken},
          else: again(faults, type)
      end

      FaultyTape.break(faults, :append, {:instead, append})
    end

    defp again(faults, type) do
      lose_answer(faults, type)
      :ok
    end

    test "is also for what the application has it do", context do
      session = open(context)
      line = idle(context, session, "a", timeout: 200)
      plan(context, fn _told, _results -> :ask end)
      assert push(session, line, "m1", "b") == :ok
      waiting("b")

      assert [_first, %{data: %{outcome: :error, value: :timeout}}] =
               await(fn -> with [_one] <- own_reports(context, line), do: nil end)
    end
  end

  test "a fork that only ran a tool doesn't give its last answer again", context do
    session = open(context)
    line = idle(context, session, "a")

    {:ok, ref} =
      Shifu.push(session, {:call, "tests", %{}}, id: "c1", line: line, meta: %{message: false})

    assert Shifu.await_reply(ref, 3_000) == :ok
    assert_receive {:testing, ^line, tests}
    send(tests, {:return, {:ok, "green"}})

    assert [%{data: %{value: "ok"}}, %{data: %{outcome: :ok, value: nil}}] =
             await(fn -> with [_one] <- own_reports(context, line), do: nil end)
  end

  test "a fork writes that it is closed once the storage is there again", context do
    session = open(context)
    line = idle(context, session, "a")
    :ok = Shifu.close_session(context.id)
    session = again(context)
    FaultyTape.break(context.faults, :append, :error)
    assert Shifu.close_fork(session, line) == :ok
    assert [_one] = types(context, line, :fork_closed)
  end

  describe "what comes at a bad moment" do
    # The next read of the Tape, or the next append to a line, waits until the test lets it go on.
    defp hold(context, :read) do
      test = self()
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> held(test) end)
    end

    defp hold(context, line), do: hold_for(context, line, self())

    # Something else was written first.
    defp hold_for(context, line, test) do
      FaultyTape.break(context.faults, :append, fn _id, of, _last, _new, _opts ->
        if of == line, do: held(test), else: hold_for(context, line, test)
      end)
    end

    defp held(test) do
      send(test, {:holding, self()})
      receive(do: (:go_on -> :ok))
    end

    defp holding do
      assert_receive {:holding, pid}
      pid
    end

    # What the line above has written may come before that.
    defp await_stop(fork) do
      await(fn ->
        {:messages, messages} = Process.info(fork, :messages)
        Enum.any?(messages, &match?({:"$gen_cast", {:stop_work, _call}}, &1))
      end)
    end

    # A call of the model that has a fork do `task`, on which that waits.
    defp at_work(context, session, line, task) do
      plan(context, fn
        "go", [] -> [continue(line, task)]
        "go", _results -> "done"
        _told, _results -> :ask
      end)

      :ok = send_and_wait(session, "m1", "go")

      continuing(session)
    end

    test "a fork that is about to open its line is closed", context do
      session = open(context)
      :ok = send_and_wait(session, "m0", "hi")
      over(context, session)
      hold(context, :read)
      :ok = fork_and_wait(session, "a", id: "a")
      reader = holding()
      line = Forked.name(context, "a")
      closing = Task.async(fn -> Shifu.close_fork(session, line) end)
      await(fn -> is_map_key(rest(context).runtime.forks.closing, line) end)
      send(reader, :go_on)
      assert Task.await(closing) == :ok
      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
    end

    test "what opens a fork is written after its call was stopped", context do
      test = self()
      session = open(context)

      late = fn write ->
        send(test, {:late, self(), write})
        receive(do: (:give_up -> {:error, :timeout}))
      end

      :ok = send_and_wait(session, "m0", "hi")
      %{number: last} = over(context, session)
      instead(context, "#{last + 2}", 0, late)
      :ok = fork_and_wait(session, "a", id: "a")
      assert_receive {:late, writer, write}
      line = Forked.name(context, "a")
      assert Shifu.stop(session, "s1", Lines.opening(line)) == :ok
      fork = thread_of(context, line)
      await_stop(fork)
      send(writer, :give_up)
      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
      assert :ok = write.()

      assert Shifu.close_fork(session, line) == :ok
      :ok = Shifu.close_session(context.id)
      session = again(context)
      assert push(session, line, "m1", "b") == {:rejected, :fork_closed}
      refute is_map_key(Shifu.status(session), :forks)
      rest(context)
      assert [%{type: :fork_started} | _plugins] = Forked.line(context, line)
      assert types(context, line, :fork_reported) == []
    end

    # The first write on a line after that number. Others write at the same time.
    defp instead(context, line, after_number, fun) do
      count = :counters.new(1, [])

      append = fn id, of, last, entries, opts ->
        write = fn ->
          Shifu.Tape.Memory.append(id, of, last, entries, Keyword.take(opts, [:server]))
        end

        if of == line and last >= after_number and :counters.get(count, 1) == 0 do
          :counters.add(count, 1, 1)
          fun.(write)
        else
          write.()
        end
      end

      for _write <- 1..30, do: FaultyTape.break(context.faults, :append, {:instead, append})
    end

    test "a fork is stopped while its plugins start, and never opens its line", context do
      session = open(context)
      slow = {Starting, fun: Starting.waits(self())}
      plugins = Held.name([slow, {Shifu.Toolbox, tools: context.toolbox}, SmallLoop])
      :ok = fork_and_wait(session, "a", id: "a", plugins: plugins)
      assert_receive {:starting, child}
      line = Forked.name(context, "a")
      fork = thread_of(context, line)
      assert Shifu.stop(session, "s1", Lines.opening(line)) == :ok
      await(fn -> :sys.get_state(fork).word end)
      send(child, :go_on)
      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
      assert Forked.line(context, line) == []
    end

    test "a fork that is ended before it has its text says so once it is there again", context do
      session = open(context)
      :ok = send_and_wait(session, "m0", "hi")
      %{number: last} = over(context, session)
      line = "#{last + 2}"
      test = self()
      # It has its line by then.
      instead(context, line, 1, fn _write -> held(test) end)
      :ok = fork_and_wait(session, "a", id: "a")
      assert line == Forked.name(context, "a")
      writer = holding()
      assert Shifu.stop(session, "s1", Lines.opening(line)) == :ok
      send(thread(context), {:fork_timeout, line, Lines.opening(line)})

      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
      Process.exit(writer, :kill)

      assert [%{data: %{outcome: :cancelled}}] =
               await(fn -> with [] <- types(context, line, :fork_reported), do: nil end)

      assert types(context, line, :input_received) == []
      plan(context, fn _told, _results -> "did b" end)
      assert push(session, line, "m1", "b") == :ok
    end

    test "a fork is stopped before it has its text, and goes back no further than that",
         context do
      session = open(context)
      :ok = send_and_wait(session, "m1", "hi")
      %{number: last} = over(context, session)
      before = {"main", last - 1}
      # The Run that opens the fork comes first.
      hold(context, "#{last + 2}")
      :ok = fork_and_wait(session, "a", id: "a", meta: %{wake: false})
      writer = holding()
      line = Forked.name(context, "a")
      fork = thread_of(context, line)
      assert Shifu.stop(session, "s1", Lines.opening(line)) == :ok
      await_stop(fork)
      send(writer, :go_on)
      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
      assert types(context, line, :input_received) == []
      over(context, session)

      assert Shifu.rewind(session, "r1", before, line: line) ==
               {:error, {:no_such_position, before}}

      assert push(session, line, "m2", "b") == :ok
      await(fn -> match?([_stopped, _went_on], types(context, line, :fork_reported)) end)
      assert [%{number: 1}] = types(context, line, :fork_started)
      assert [%{data: %{input_id: "m2"}}] = types(context, line, :input_received)
    end

    test "a fork is stopped and a plugin breaks while that checks what the fork is told",
         context do
      test = self()

      check = fn
        _session, %{type: :input_received, data: %{content: "a"}} -> held(test)
        _session, _entry -> :ok
      end

      session = open(context, [{Gatekeeper, on_crash: :fail_run, check_entry: check}])
      :ok = fork_and_wait(session, "a", id: "a", meta: %{wake: false})
      holding()
      line = Forked.name(context, "a")
      fork = thread_of(context, line)
      assert Shifu.stop(session, "s1", Lines.opening(line)) == :ok
      await(fn -> :sys.get_state(fork).word end)
      Process.exit(Names.whereis({:plugin, Names.line(context.id, line), Gatekeeper}), :kill)

      assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
      assert push(session, line, "m1", "b") == :ok
      said(context, line, "ok")
      await(fn -> match?([_first, _second], own_reports(context, line)) end)
      assert [%{data: %{input_id: "m1"}}] = types(context, line, :input_received)
      assert [%{data: %{calls: [_opening]}}, %{data: %{calls: []}}] = own_reports(context, line)
    end

    test "a fork is to be closed while the storage is down", context do
      session = open(context)
      line = idle(context, session, "a")
      for _time <- 1..20, do: FaultyTape.break(context.faults, :read, :error)
      :ok = outdate(context)
      await(fn -> :sys.get_state(thread(context)).runtime.down end)
      assert Shifu.close_fork(session, line) == {:error, :storage_down}
      assert types(context, line, :fork_closed) == []
    end

    test "a fork is closed and asked to go on in one answer", context do
      session = open(context)
      line = idle(context, session, "a")

      plan(context, fn
        "go", [] -> [{"close_fork", %{"line" => line}}, continue(line, "b")]
        "go", _results -> "done"
      end)

      :ok = send_and_wait(session, "m1", "go")
      state = done(context, session)
      assert results(state, "close_fork") == [ok: nil]
      assert [{outcome, _why}] = results(state, "continue_fork")
      assert outcome in [:error, :cancelled]
      assert [_one] = types(context, line, :fork_closed)
    end

    test "a plugin of the fork refuses what it is told, or breaks on it", context do
      check = fn session, entry ->
        case {session.line, entry} do
          {"main", _entry} -> :ok
          {_fork, %{type: :input_received, data: %{content: "rude"}}} -> {:deny, :rude}
          {_fork, %{type: :input_received, data: %{content: "broken"}}} -> raise "broken"
          _others -> :ok
        end
      end

      session = open(context, [{Gatekeeper, on_crash: :fail_run, check_entry: check}])
      line = idle(context, session, "a")

      plan(context, fn
        "go", [] -> [continue(line, "rude"), continue(line, "broken")]
        "go", _results -> "done"
        told, _results -> "did #{told}"
      end)

      :ok = send_and_wait(session, "m1", "go")
      await(fn -> :sys.get_state(thread_of(context, line)).runtime.crash end)
      more_tries_on_fork(%{id: Names.line(context.id, line)})
      results = results(done(context, session), "continue_fork")
      assert [{:error, {:rejected, :rude}}, {:error, {:plugin_crashed, Gatekeeper}}] = results
      assert push(session, line, "m2", "b") == :ok
    end

    test "what the fork is told can't be written at first", context do
      session = open(context)
      line = idle(context, session, "a")
      fail_to_tell(context.faults)
      at_work(context, session, line, "b")
      send(waiting("b"), {:say, "did b"})
      assert results(done(context, session), "continue_fork") == [ok: "did b"]

      assert [_one] =
               for(%{data: %{content: "b"}} = e <- types(context, line, :input_received), do: e)
    end

    defp fail_to_tell(faults) do
      append = fn id, line, expected, entries, opts ->
        if Enum.any?(entries, &match?(%{type: :input_received, data: %{content: "b"}}, &1)) do
          {:error, :broken}
        else
          fail_to_tell(faults)
          Shifu.Tape.Memory.append(id, line, expected, entries, Keyword.take(opts, [:server]))
        end
      end

      FaultyTape.break(faults, :append, {:instead, append})
    end

    test "a call is stopped while its fork is at something else", context do
      session = open(context)
      line = idle(context, session, "a")
      plan(context, fn _told, _results -> :ask end)
      assert push(session, line, "m0", "first") == :ok
      busy = waiting("first")

      call = at_work(context, session, line, "b")
      fork = thread_of(context, line)
      await(fn -> Queue.count(:sys.get_state(fork).runtime.queue) == 1 end)
      # Neither what isn't about it nor what it knows changes anything.
      GenServer.cast(fork, {:stop_work, {"main", 99}})
      GenServer.cast(fork, {:work, call, "b"})
      assert Queue.count(:sys.get_state(fork).runtime.queue) == 1
      assert Shifu.stop(session, "s1", call) == :ok
      assert results(done(context, session), "continue_fork") == [cancelled: nil]

      send(busy, {:say, "did the first"})
      said(context, line, "did the first")
      refute Enum.any?(types(context, line, :input_received), &(&1.data.content == "b"))
    end

    test "a fork is told what to do before it has read the Tape", context do
      session = open(context)
      line = idle(context, session, "a")
      hold(context, :read)
      old = thread_of(context, line)
      Process.exit(old, :kill)
      reader = holding()
      at_work(context, session, line, "b")
      await(fn -> thread_of(context, line) not in [nil, old] end)
      send(reader, :go_on)
      send(waiting("b"), {:say, "did b"})
      assert results(done(context, session), "continue_fork") == [ok: "did b"]
    end

    test "a fork is stopped with one below it that no call waits for", context do
      session = open(context)
      outer = idle(context, session, "a")
      :ok = fork_and_wait(session, "b", id: "b", line: outer)
      await(fn -> Forked.outcome(context, "b") end)
      inner = Forked.name(context, "b")

      # It has gone on with what came of that, and the main line has a copy.
      await(fn ->
        last = List.last(Forked.line(context, outer))
        copies = for %{data: data} <- types(context, "main", :fork_reported), do: data.at
        last.type == :fork_reported and Entry.position(last) in copies
      end)

      call = at_work(context, session, outer, "c")
      models = [waiting("c")]
      assert push(session, inner, "m2", "d") == :ok
      models = [waiting("d") | models]
      Enum.each(models, &Process.monitor/1)
      assert Shifu.stop(session, "s1", call) == :ok
      for pid <- models, do: assert_receive({:DOWN, _ref, :process, ^pid, _reason})
      assert results(done(context, session), "continue_fork") == [cancelled: nil]
      assert %{data: %{outcome: :cancelled}} = List.last(types(context, inner, :fork_reported))

      # Once more, and the one below still has the processes that were told before.
      plan(context, fn
        "go again", [] -> [continue(outer, "e")]
        "go again", _results -> "done again"
        _told, _results -> :ask
      end)

      below = thread_of(context, inner)
      :ok = send_and_wait(session, "m3", "go again")
      call = continuing(session)
      waiting("e")
      assert push(session, inner, "m4", "f") == :ok
      monitor = Process.monitor(waiting("f"))
      assert Shifu.stop(session, "s2", call) == :ok
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}
      assert thread_of(context, inner) == below
    end

    test "a fork is told to go on and to stop before it has read the Tape", context do
      session = open(context)
      line = idle(context, session, "a")
      :ok = Shifu.close_session(context.id)
      session = again(context)
      over(context, session)
      hold(context, :read)
      call = at_work(context, session, line, "b")
      reader = holding()
      assert Shifu.stop(session, "s1", call) == :ok
      fork = thread_of(context, line)
      send(reader, :go_on)
      assert results(done(context, session), "continue_fork") == [cancelled: nil]
      assert thread_of(context, line) == fork
      assert types(context, line, :stop_requested) == []
    end

    test "a fork that didn't stop in time reports for a call that has ended", context do
      session = open(context)
      line = idle(context, session, "a")
      call = at_work(context, session, line, "b")
      waiting("b")
      fork = thread_of(context, line)
      gone = Process.monitor(fork)
      :ok = :sys.suspend(fork)
      assert Shifu.stop(session, "s1", call) == :ok
      send(thread(context), {:fork_timeout, line, call})
      assert_receive {:DOWN, ^gone, :process, _pid, _reason}
      assert results(done(context, session), "continue_fork") == [cancelled: nil]

      await(fn -> match?([_first, _second], types(context, line, :fork_reported)) end)
      assert Lines.reports(rest(context).runtime.kernel.lines, "main") == []
    end

    test "one below an idle fork is closed while that has no processes", context do
      session = open(context)
      outer = idle(context, session, "a")
      :ok = fork_and_wait(session, "b", id: "b", line: outer)
      await(fn -> match?([_first, _second], own_reports(context, outer)) end)
      inner = Forked.name(context, "b")
      over(context, session)
      :ok = Shifu.close_session(context.id)
      session = again(context)
      over(context, session)
      assert thread_of(context, outer) == nil
      assert Shifu.close_fork(session, inner) == :ok
      assert [%{data: %{reason: :closed}}] = types(context, inner, :fork_closed)
      assert types(context, outer, :fork_closed) == []
    end

    test "an idle fork takes what one below it reported right before a restart", context do
      session = open(context)
      outer = idle(context, session, "a")
      :ok = fork_and_wait(session, "b", id: "b", line: outer)
      await(fn -> match?([_first, _second], own_reports(context, outer)) end)
      inner = Forked.name(context, "b")
      over(context, session)
      hold(context, outer)
      assert push(session, inner, "m1", "c") == :ok
      writer = holding()
      [_opened, report] = types(context, inner, :fork_reported)
      cut(context)
      Process.exit(writer, :kill)

      again(context)
      at = Entry.position(report)

      await(fn ->
        Enum.any?(types(context, outer, :fork_reported), &match?(%{data: %{at: ^at}}, &1))
      end)
    end

    test "one below an idle fork goes on after the plugins have changed", context do
      session =
        open(context, [Held.name({Starting, fun: fn -> Agent.start_link(fn -> 1 end) end})])

      outer = idle(context, session, "a")
      :ok = fork_and_wait(session, "b", id: "b", line: outer)
      await(fn -> match?([_first, _second], own_reports(context, outer)) end)
      inner = Forked.name(context, "b")
      over(context, session)
      await(fn -> :sys.get_state(thread_of(context, outer)).plugins.released? end)
      await(fn -> :sys.get_state(thread_of(context, inner)).plugins.released? end)
      assert Shifu.remove_plugin(session, Starting) == :ok

      plan(context, fn _told, _results -> :ask end)
      {:ok, _ref} = Shifu.push(session, {:user, "c"}, id: "m2", line: inner)
      model = waiting("c")
      # Both still have the plugin on their lists, and the main line has ended what they shared.
      await(fn -> match?(%{Starting => :running}, Shifu.status(session, line: outer).plugins) end)
      assert %{Starting => :no_processes} = Shifu.status(session, line: inner).plugins
      send(model, {:say, "did c"})
      said(context, inner, "did c")
    end

    test "a fork is stopped and then runs out of time", context do
      session = open(context)
      line = idle(context, session, "a", timeout: 60_000)
      call = at_work(context, session, line, "b")
      waiting("b")
      fork = thread_of(context, line)
      since = await(fn -> with {_timer, since} <- :sys.get_state(fork).deadline, do: since end)
      # The stop is on its way to the Tape.
      hold(context, line)
      assert Shifu.stop(session, "s1", call) == :ok
      writer = holding()
      send(fork, {:time_limit, since})
      send(writer, :go_on)
      assert results(done(context, session), "continue_fork") == [cancelled: nil]
    end

    test "a fork that doesn't close in time is closed by the line it is from", context do
      session = open(context)
      line = idle(context, session, "a")
      fork = thread_of(context, line)
      :ok = :sys.suspend(fork)
      closing = Task.async(fn -> Shifu.close_fork(session, line) end)
      await(fn -> is_map_key(rest(context).runtime.forks.closing, line) end)
      gone = Process.monitor(fork)
      # As if the 5 seconds it has were over.
      send(thread(context), {:fork_timeout, line, :close})
      assert_receive {:DOWN, ^gone, :process, _pid, _reason}
      assert Task.await(closing) == :ok
      assert [_one] = types(context, line, :fork_closed)
      send(thread(context), {:fork_timeout, line, :close})
      assert %{state: :ready} = Shifu.status(session)
    end

    test "a request comes as a fork closes", context do
      session = open(context)
      line = idle(context, session, "a")
      fork = thread_of(context, line)
      hold(context, line)
      closing = Task.async(fn -> Shifu.close_fork(session, line) end)
      writer = holding()

      note =
        Task.async(fn ->
          Shifu.append(session, "n1", Entry.custom_recorded("n", 1), line: line)
        end)

      rewind = {:rewind, Entry.thread_rewound({line, 1}, "r")}
      back = Task.async(fn -> GenServer.call(fork, rewind) end)
      await_mail(fork, 2)
      send(writer, :go_on)
      assert Task.await(closing) == :ok
      for task <- [note, back], do: assert(Task.await(task) == {:rejected, :fork_closed})
    end

    test "the process of a fork that was started for a request breaks", context do
      session = open(context)
      line = idle(context, session, "a")
      :ok = Shifu.close_session(context.id)
      session = again(context)
      rest(context)
      # The list of plugins is read before that.
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
      hold(context, :read)
      pushed = Task.async(fn -> push(session, line, "m1", "b") end)
      holding()
      Process.exit(thread_of(context, line), :kill)
      assert {:error, {:no_reply, _reason}} = Task.await(pushed)
      assert later(fn -> push(session, line, "m1", "b") end) == :ok

      assert [_one] =
               for(%{data: %{input_id: "m1"}} = e <- types(context, line, :input_received), do: e)
    end

    test "an idle fork isn't there, and can't be started either", context do
      session = open(context)
      line = idle(context, session, "a")
      # Its own supervisor hasn't started it again yet.
      supervisor = Names.whereis({:session, Names.line(context.id, line)})
      :ok = :sys.suspend(supervisor)
      Process.exit(thread_of(context, line), :kill)

      await(fn ->
        Registry.lookup(Shifu.Registry, {:thread, Names.line(context.id, line)}) == []
      end)

      assert push(session, line, "m1", "b") == {:error, :restarting}
      :ok = :sys.resume(supervisor)
      :ok = Shifu.close_session(context.id)

      session = again(context)
      rest(context)
      above = Names.whereis({:session, context.id})
      :ok = Supervisor.terminate_child(above, :forks)
      assert push(session, line, "m2", "b") == {:error, :restarting}
      {:ok, _pid} = Supervisor.restart_child(above, :forks)
      assert later(fn -> push(session, line, "m2", "b") end) == :ok
    end

    test "a request goes by the main line though the fork has a process", context do
      session = open(context)
      line = idle(context, session, "a")
      request = {:push, Entry.input_received("m1", "b")}
      assert GenServer.call(thread(context), {:on, line, request}) == :ok

      assert [_one] =
               for(%{data: %{input_id: "m1"}} = e <- types(context, line, :input_received), do: e)
    end

    test "the first thing that a fork is started for is answered at once", context do
      session = open(context)
      line = idle(context, session, "a")
      :ok = Shifu.close_session(context.id)
      session = again(context)
      rest(context)
      assert {:error, _no_such_call} = Shifu.set_timeout(session, {line, 99}, 1_000)
    end

    test "nobody knows of any fork before the Tape was read", context do
      session = open(context)
      line = idle(context, session, "a")
      :ok = Shifu.close_session(context.id)
      session = again(context)
      rest(context)
      # The list of plugins is read before that.
      FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)
      hold(context, :read)
      Process.exit(thread(context), :kill)
      reader = holding()
      assert Shifu.status(session, line: line) == {:error, :starting}
      assert Shifu.close_fork(session, line) == {:error, :starting}
      send(reader, :go_on)
      assert later(fn -> Shifu.close_fork(session, line) end) == :ok
    end
  end

  test "a tool of the application that doesn't say which fork, or what to do, is denied",
       context do
    tools = %{"go_on" => [run: :continue], "end" => [run: :close]}
    session = open(update_in(context.toolbox, &Map.merge(&1, tools)))
    line = idle(context, session, "a")

    for {tool, args} <- [
          {"go_on", %{"task" => "b"}},
          {"go_on", %{"line" => line}},
          {"end", %{}},
          {"end", nil}
        ] do
      {:ok, ref} = Shifu.push(session, {:call, tool, args})
      assert Shifu.await_reply(ref) == {:rejected, {:invalid_args, :incomplete}}
    end

    assert types(context, line, :fork_closed) == []
  end

  test "has the tools only with the plugin that brings them", context do
    session = start(context, plugins: [SmallLoop], toolbox: context.toolbox)
    refute is_map_key(rest(context).runtime.kernel.session.tools, "continue_fork")
    assert Shifu.close_fork(session, "5") == {:error, {:no_such_line, "5"}}
  end
end
