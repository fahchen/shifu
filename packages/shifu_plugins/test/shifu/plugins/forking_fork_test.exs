defmodule Shifu.Plugins.ForkingForkTest do
  @moduledoc "`Shifu.Plugins.Forking`: the model works in forks, and goes back in one."

  use Shifu.SessionCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Forked
  alias Shifu.Plugins.Forking
  alias Shifu.Held
  alias Shifu.Kernel.Names
  alias Shifu.PluginCrash

  defmodule Gatekeeper do
    use Shifu.Scripted, only: [:check_entry]
  end

  # The model answers by the last thing it was told and the results it has since
  # then, as `plan` of the test says. `:ask` has the test say what comes.
  setup context do
    test = self()
    plan = start_supervised!({Agent, fn -> fn _told, _results -> "ok" end end})

    model = fn _args, %{session: %{assigns: %{messages: messages}}, line: line} ->
      {since, before} = messages |> Enum.reverse() |> Enum.split_while(&(&1.role != :user))
      told = hd(before).content
      results = for %{role: :tool} = result <- Enum.reverse(since), do: result
      send(test, {:asked, line, messages})

      case Agent.get(plan, & &1).(told, results) do
        :ask ->
          send(test, {:waiting, told, self()})

          receive do
            {:say, answer} -> answered(answer)
          end

        answer ->
          answered(answer)
      end
    end

    search = fn _args, _context -> {:ok, "searched"} end
    toolbox = %{"model" => [run: model], "search" => [run: search]}
    Map.merge(context, %{plan: plan, toolbox: toolbox})
  end

  defp answered(text) when is_binary(text), do: {:ok, %{text: text, tools: []}}

  defp answered(tools),
    do: {:ok, %{text: nil, tools: for({name, args} <- tools, do: %{name: name, args: args})}}

  defp plan(context, plan), do: Agent.update(context.plan, fn _old -> plan end)

  defp open_session(context, plugins \\ [], opts \\ []) do
    plugins = plugins ++ [Forking, DefaultLoop]
    start(context, [plugins: plugins, toolbox: context.toolbox] ++ opts)
  end

  # With a list of plugins for forks that has none of these tools.
  defp with_small(context) do
    small = Held.name([DefaultLoop, {Shifu.Toolbox, tools: context.toolbox}])
    open_session(context, [], forks: %{"small" => [plugins: small]})
  end

  defp fork(task, args \\ %{}), do: {"fork", Map.put(args, "task", task)}
  defp rewind(summary), do: {"rewind", %{"summary" => summary}}

  # The main line forks once for each of the tasks and then says what came.
  defp forks(context, calls, of_fork \\ fn _told, _results -> :ask end) do
    plan(context, fn
      "go", [] -> calls
      "go", results -> "got #{Enum.map_join(results, ", ", &inspect(&1.content))}"
      told, results -> of_fork.(told, results)
    end)
  end

  defp waiting(task) do
    assert_receive {:waiting, ^task, pid}
    pid
  end

  defp over(context, session) do
    await(fn ->
      status = Shifu.status(session)
      status.run == nil and status.calls == %{}
    end)

    # The answer to the conclusions may be a Run that has yet to start.
    await_idle(context)
    rest(context).runtime.kernel.session
  end

  defp requested(context, tool) do
    for %{type: :call_requested, data: %{tool: ^tool}} = entry <- Forked.tape(context), do: entry
  end

  defp contents(session), do: Enum.map(session.assigns.messages, & &1.content)

  defp results(session, name),
    do:
      for(%{role: :tool, name: ^name, content: content} <- session.assigns.messages, do: content)

  test "several of one answer work at once, and their conclusions are the results", context do
    session = open_session(context)
    forks(context, [fork("a"), fork("b"), fork("c")])
    :ok = send_and_wait(session, "m1", "go")

    # All three are asked before any of them has said anything.
    held = for task <- ["a", "b", "c"], do: {task, waiting(task)}
    assert map_size(Shifu.status(session).forks) == 3
    Enum.each(held, fn {task, pid} -> send(pid, {:say, "found #{task}"}) end)
    state = over(context, session)

    # In the order in which they ended.
    assert Enum.sort(results(state, "fork")) == [ok: "found a", ok: "found b", ok: "found c"]
    assert "got {:ok, " <> _rest = List.last(state.assigns.messages).content.text

    # One call for each on the Tape, which opens the fork, and in the conversation.
    assert [%{data: %{fork: true, background: false, args: %{"task" => "a"}}}, _b, _c] =
             requested(context, "fork")

    assert [:user, :assistant, :tool, :tool, :tool, :assistant] =
             Enum.map(state.assigns.messages, & &1.role)
  end

  test "a fork goes on with the conversation, with a result for every call", context do
    session = open_session(context)
    forks(context, [fork("a"), fork("b", %{"from" => ["main", 0]})])
    :ok = send_and_wait(session, "m1", "go")

    # Both are open before either concludes.
    held = for task <- ["a", "b"], do: {task, waiting(task)}

    for {task, pid} <- held do
      assert_receive {:asked, line,
                      [%{content: "go"}, _answer, _one, _two, %{content: ^task}] = messages}
                     when line != "main"

      # The model can't say where from: "from" changes nothing. What its answer
      # asked for is not of the fork, and it is told so.
      assert [_go, %{role: :assistant, content: %{tools: [_a, _b]}}, one, two, _task] = messages
      assert [one.content, two.content] == [cancelled: :forked, cancelled: :forked]
      assert one.note =~ "doesn't come here"
      send(pid, {:say, task})
    end

    over(context, session)
  end

  test "a fork doesn't ask for what the answer has yet to ask for", context do
    # The second call waits for an approval while the first one's fork opens.
    check = fn _session, entry ->
      if entry.type == :call_requested and match?(%{"task" => "b"}, entry.data.args),
        do: {:hold, :ask},
        else: :ok
    end

    session = open_session(context, [{Gatekeeper, check_entry: check}])
    forks(context, [fork("a"), fork("b")])
    :ok = send_and_wait(session, "m1", "go")
    pid = waiting("a")

    assert_receive {:asked, line, [_go, _answer, one, two, %{content: "a"}]} when line != "main"

    assert Enum.sort([one.content, two.content]) ==
             Enum.sort(cancelled: nil, cancelled: :forked)

    send(pid, {:say, "found"})
    await(fn -> Shifu.status(session).held != [] end)
    assert length(requested(context, "fork")) == 1
    :ok = Shifu.stop(session, "s1", :run, %{})
  end

  test "a blank one is told the task alone", context do
    session = open_session(context)
    forks(context, [fork("a", %{"blank" => true})])
    :ok = send_and_wait(session, "m1", "go")
    pid = waiting("a")
    assert_receive {:asked, line, [%{content: "a"}]} when line != "main"
    send(pid, {:say, "found"})
    assert results(over(context, session), "fork") == [ok: "found"]
  end

  test "the model goes on beside one in the background", context do
    session = open_session(context)
    forks(context, [fork("a", %{"background" => true})])
    :ok = send_and_wait(session, "m1", "go")
    pid = waiting("a")
    await(fn -> Shifu.status(session).run == nil end)

    assert [running: _note] = results(rest(context).runtime.kernel.session, "fork")
    send(pid, {:say, "found"})
    assert [{:running, _note}, {:ok, "found"}] = results(over(context, session), "fork")
  end

  test "a list of plugins is not for the model to give", context do
    session = open_session(context)
    forks(context, [fork("a", %{"config" => ["Shifu.Plugins.Forking"]})])
    :ok = send_and_wait(session, "m1", "go")

    assert [denied: {:invalid_args, _errors}] = results(over(context, session), "fork")
    refute_received {:waiting, "a", _pid}
  end

  test "a name that the application has given chooses the plugins of the fork", context do
    session = with_small(context)
    forks(context, [fork("a", %{"config" => "small"})], fn _told, _results -> "found" end)
    :ok = send_and_wait(session, "m1", "go")
    assert results(over(context, session), "fork") == [ok: "found"]

    # The one with the tools of this plugin is the main line.
    name =
      context
      |> requested("fork")
      |> then(fn [call] -> call |> Entry.position() |> Shifu.Kernel.Lines.child() end)

    lists =
      for %{type: :plugins_changed, data: data} <- Forked.line(context, name), do: data.plugins

    assert [[{DefaultLoop, _loop}, {Shifu.Toolbox, _tools}]] = lists
  end

  test "a name that nobody has given is an error for the model", context do
    session = with_small(context)
    forks(context, [fork("a", %{"config" => "large"})])
    :ok = send_and_wait(session, "m1", "go")
    assert results(over(context, session), "fork") == [denied: {:no_such_config, "large"}]
    refute_received {:waiting, "a", _pid}
  end

  test "a name that is gone before the fork is opened ends the call", context do
    session = with_small(context)
    forks(context, [fork("a", %{"config" => "small"})])
    :ok = send_and_wait(session, "m1", "go")
    waiting("a")
    :ok = Shifu.close_session(context.id)

    # As if the node had gone down right after the call was written.
    {:ok, %{"main" => entries}} =
      Shifu.Tape.Memory.read(context.id, %{}, elem(context.storage, 1))

    {before, [call | _later]} =
      Enum.split_while(entries, &(not match?(%{data: %{fork: true}}, &1)))

    server = start_supervised!(Shifu.Tape.Memory, id: :cut)
    entries = Enum.concat(before, [call])
    :ok = Shifu.Tape.Memory.append(context.id, "main", 0, entries, server: server)

    context = %{context | storage: {Shifu.Tape.Memory, server: server}}
    session = open_session(context, [], forks: %{})
    assert results(over(context, session), "fork") == [error: {:no_such_config, "small"}]
  end

  test "a plugin can deny it", context do
    check = fn _session, entry ->
      if entry.type == :call_requested and entry.data[:fork],
        do: {:deny, :no_forks},
        else: :ok
    end

    session = open_session(context, [{Gatekeeper, check_entry: check}])
    forks(context, [fork("a")])
    :ok = send_and_wait(session, "m1", "go")

    assert results(over(context, session), "fork") == [denied: :no_forks]
    refute_received {:waiting, "a", _pid}
  end

  test "stopping the Run stops them", context do
    session = open_session(context)
    forks(context, [fork("a")])
    :ok = send_and_wait(session, "m1", "go")
    pid = waiting("a")
    monitor = Process.monitor(pid)

    :ok = Shifu.stop(session, "s1", :run, %{})

    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
    assert results(over(context, session), "fork") == [cancelled: nil]
  end

  test "one that works goes on while the line reads the Tape again", context do
    session = open_session(context)
    forks(context, [fork("a")])
    :ok = send_and_wait(session, "m1", "go")
    pid = waiting("a")

    reread(context)
    send(pid, {:say, "found"})

    assert results(over(context, session), "fork") == [ok: "found"]
    assert length(requested(context, "fork")) == 1
  end

  test "rewind in the answer that forks is refused while the fork works", context do
    session = open_session(context)

    plan(context, fn
      "go", [] -> [fork("a"), rewind("back")]
      "go", _results -> "done"
      _task, _results -> :ask
    end)

    :ok = send_and_wait(session, "m1", "go")
    send(waiting("a"), {:say, "found"})
    state = over(context, session)

    assert results(state, "rewind") == [error: :busy]
    assert results(state, "fork") == [ok: "found"]
  end

  test "rewind is refused while a fork of the application works", context do
    session = open_session(context)

    plan(context, fn
      "go", [] -> [rewind("back")]
      "go", _results -> "done"
      _task, _results -> :ask
    end)

    :ok = fork_and_wait(session, "a", id: "f1")
    pid = waiting("a")
    :ok = send_and_wait(session, "m1", "go")
    await(fn -> Shifu.status(session).run == nil end)

    assert results(rest(context).runtime.kernel.session, "rewind") == [error: :busy]
    send(pid, {:say, "found"})
    over(context, session)
  end

  describe "rewind in a fork" do
    # The fork searches, goes back with a summary, and concludes from that.
    defp explore("seen" <> _hint, []), do: "concluded"
    defp explore("a", []), do: [{"search", %{}}]

    defp explore("a", results) do
      case List.last(results) do
        %{name: "search"} -> [rewind("seen")]
        %{name: "rewind", content: content} -> inspect(content)
      end
    end

    defp own(context, name),
      do: for(%{line: ^name} = entry <- Forked.tape(context), do: entry)

    test "goes back to right after what it was told, on its own line", context do
      session = open_session(context)
      forks(context, [fork("a")], &explore/2)
      :ok = send_and_wait(session, "m1", "go")
      state = over(context, session)

      assert results(state, "fork") == [ok: "concluded"]
      assert hd(contents(state)) == "go"
      assert [%{line: name, data: %{from: {name, _number} = to}}] = went_back(context)
      assert name != "main"

      assert [told] =
               for(
                 %{data: %{input_id: {:shifu_fork, _call}}} = entry <- own(context, name),
                 do: entry
               )

      assert Entry.position(told) == to

      assert Enum.any?(
               own(context, name),
               &match?(%{data: %{input_id: {:rewind, {^name, _number}}}}, &1)
             )
    end

    test "doesn't go back before what it was told", context do
      session = open_session(context)

      plan(context, fn
        "first", [] -> [{"mark", %{"name" => "early"}}]
        "first", _results -> "marked"
        "go", [] -> [fork("a")]
        "go", _results -> "done"
        "a", results -> back_to_early(results)
      end)

      :ok = send_and_wait(session, "m1", "first")
      await(fn -> Shifu.status(session).run == nil end)
      :ok = send_and_wait(session, "m2", "go")
      state = over(context, session)

      assert [ok: "{:error, {:no_such_position, " <> _rest] = results(state, "fork")
      assert went_back(context) == []
    end

    defp back_to_early([%{name: "rewind", content: content}]), do: inspect(content)

    defp back_to_early(_none_of_its_own),
      do: [{"rewind", %{"summary" => "x", "to" => "early"}}]

    test "takes no notice of an input of the main line", context do
      session = open_session(context)

      forks(context, [fork("a", %{"background" => true})], fn
        "a", [] -> :ask
        "unrelated", _results -> "noted"
        told, results -> explore(told, results)
      end)

      :ok = send_and_wait(session, "m1", "go")
      pid = waiting("a")
      :ok = send_and_wait(session, "m2", "unrelated")
      send(pid, {:say, [rewind("seen")]})
      over(context, session)

      assert [%{line: name}] = went_back(context)
      assert name != "main"
    end

    test "leaves what it was sent meanwhile for its next Run", context do
      session = open_session(context)

      forks(context, [fork("a")], fn
        "a", [] -> :ask
        _told, [%{name: "rewind", content: content}] -> inspect(content)
        "wait", [] -> "heard"
      end)

      :ok = send_and_wait(session, "m1", "go")
      pid = waiting("a")
      [{name, _status}] = Map.to_list(Shifu.status(session).forks)
      {:ok, ref} = Shifu.push(session, {:user, "wait"}, id: "m2", line: name)
      send(pid, {:say, [rewind("seen")]})
      :ok = Shifu.await_reply(ref, 3_000)
      over(context, session)

      assert [%{line: ^name}] = went_back(context)
      assert Enum.any?(own(context, name), &match?(%{data: %{content: "wait"}}, &1))
    end

    test "can be denied its text", context do
      check = fn _session, entry ->
        if entry.type == :input_received and
             match?({:rewind, _call}, entry.data.input_id),
           do: {:deny, :keep_it},
           else: :ok
      end

      session = open_session(context, [{Gatekeeper, check_entry: check}])
      forks(context, [fork("a")], &explore/2)
      :ok = send_and_wait(session, "m1", "go")
      state = over(context, session)

      assert results(state, "fork") == [ok: "{:error, :keep_it}"]
      assert went_back(context) == []
    end

    test "fails if a plugin breaks on its text", context do
      check = fn _session, entry ->
        if entry.type == :input_received and
             match?({:rewind, _call}, entry.data.input_id),
           do: raise("broken"),
           else: :ok
      end

      guard = {Gatekeeper, on_crash: :fail_run, check_entry: check}
      session = open_session(context, [guard])
      forks(context, [fork("a")], &explore/2)
      :ok = send_and_wait(session, "m1", "go")
      await(fn -> requested(context, "rewind") != [] end)
      [%{line: name} = rewind] = requested(context, "rewind")
      more_tries_on_fork(%{id: Names.line(context.id, name)})
      state = over(context, session)

      assert [error: {:plugin_crashed, Gatekeeper}] = results(state, "fork")
      id = Entry.position(rewind)

      assert [{:error, %PluginCrash{plugin: Gatekeeper}}] =
               for(
                 %{type: :call_finished, data: %{call_id: ^id} = data} <- Forked.tape(context),
                 do: {data.outcome, data.value}
               )

      assert went_back(context) == []
    end

    defp went_back(context) do
      for %{type: :thread_rewound} = entry <- Forked.tape(context), do: entry
    end
  end
end
