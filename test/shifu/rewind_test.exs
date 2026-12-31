defmodule Shifu.RewindTest do
  @moduledoc "`Shifu.rewind/3`: a line goes back, and the Tape only grows."

  use Shifu.SessionCase, async: true

  import Shifu.Listed

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.Budget
  alias Shifu.Examples.Builds.Watcher
  alias Shifu.Examples.SlackBridge
  alias Shifu.FaultyTape
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginManager
  alias Shifu.LinesTape
  alias Shifu.Listed.Counter
  alias Shifu.PluginCrash
  alias Shifu.Tape

  # What `init` does is up to the test.
  defmodule Fragile do
    use Shifu.Scripted, only: []
  end

  # Notes every position it is shown, and looks at the whole Tape.
  defmodule Whole do
    use Shifu.Plugin

    alias Shifu.Entry
    alias Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{private: %{seen: []}, whole_tape: true}

    @impl Shifu.Plugin
    def apply_entry(session, entry),
      do: Plugin.put_private(session, :seen, [Entry.position(entry) | session.private.seen])
  end

  setup context do
    test = self()
    runs = start_supervised!({Agent, fn -> [] end})

    run = fn name, result ->
      fn _args, _context ->
        Agent.update(runs, &[name | &1])
        result.()
      end
    end

    wait = fn ->
      send(test, {:running, self()})

      receive do
        :go -> {:ok, "done"}
      end
    end

    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      Agent.update(runs, &["model" | &1])

      tools =
        case List.last(messages) do
          %{role: :user, content: "use " <> tool} -> [%{name: tool, args: %{}}]
          _other -> []
        end

      {:ok, %{text: "ok", tools: tools}}
    end

    toolbox = %{
      "model" => [run: model],
      "search" => [run: run.("search", fn -> {:ok, "found"} end)],
      "wait" => [run: run.("wait", wait)],
      "later" => [run: run.("later", wait), background: true]
    }

    Map.merge(context, %{runs: runs, toolbox: toolbox})
  end

  defp open_session(context, plugins \\ [Counter, DefaultLoop], opts \\ []),
    do: start(context, [plugins: plugins, toolbox: context.toolbox] ++ opts)

  # Sends an input and waits until the Run it opens is over. The answer to the input
  # comes as soon as that is written.
  defp say(context, session, id, text) do
    :ok = send_and_wait(session, id, text)
    over(context, session)
  end

  defp over(context, session) do
    # A Session that is starting says nothing of a Run.
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)
    _state = rest(context)
    :ok
  end

  defp ran(context), do: Agent.get(context.runs, &length/1)

  defp at(session), do: Shifu.status(session).position

  defp session(context), do: rest(context).runtime.kernel.session

  # What a rewind takes back, or keeps.
  defp state(context) do
    session = session(context)
    Map.take(session, [:run, :calls, :private, :assigns, :configured])
  end

  # Everything here is on the main line.
  defp since(context, {"main", number}), do: Enum.drop(all_entries(context), number)

  defp messages(context),
    do:
      for(
        %{role: :user, content: content} <- session(context).assigns[:messages] || [],
        do: content
      )

  defp position_of(context, fun),
    do: context |> all_entries() |> Enum.find(fun) |> Entry.position()

  defp requested(context, tool),
    do: position_of(context, &match?(%{type: :call_requested, data: %{tool: ^tool}}, &1))

  describe "a rewind" do
    test "takes back the conversation, the plugins' state and the list", context do
      session = open_session(context)
      :ok = say(context, session, "m1", "one")
      then = state(context)
      position = at(session)

      :ok = say(context, session, "m2", "use search")
      :ok = Shifu.add_plugin(session, {Counter, as: :later, step: 5})
      :ok = say(context, session, "m3", "three")
      before = all_entries(context)
      ran = ran(context)
      {"main", last} = at(session)
      :ok = Shifu.subscribe(session, %{"main" => last})

      assert Shifu.rewind(session, "r1", position) == :ok

      assert_receive {:shifu, _, {:entry, %{type: :thread_rewound, data: %{from: ^position}}}}
      assert state(context) == then
      assert Enum.take(all_entries(context), length(before)) == before
      assert [%{type: :thread_rewound, version: 1, data: data}] = since(context, {"main", last})
      assert data == %{from: position, rewind_id: "r1", meta: %{}}
      assert ran(context) == ran
      assert %{run: nil, calls: calls, state: :ready} = Shifu.status(session)
      assert calls == %{}

      # What was sent stays taken.
      :ok = say(context, session, "m2", "again")
      assert length(since(context, {"main", last})) == 1
      :ok = say(context, session, "m4", "again")
      assert messages(context) == ["one", "again"]

      # So does the ID of the rewind.
      assert Shifu.rewind(session, "r1", {"main", 0}) == :ok
      assert Enum.count(all_entries(context), &(&1.type == :thread_rewound)) == 1
    end

    test "can go back to what an earlier one has left", context do
      session = open_session(context)
      :ok = say(context, session, "m1", "one")
      first = at(session)
      :ok = say(context, session, "m2", "two")
      second = at(session)
      then = state(context)

      :ok = Shifu.rewind(session, "r1", first)
      assert messages(context) == ["one"]
      :ok = Shifu.rewind(session, "r2", second)
      assert state(context) == then
    end

    test "to before a summary has the messages as they were", context do
      session = open_session(context)
      :ok = say(context, session, "m1", "one")
      :ok = say(context, session, "m2", "two")
      position = at(session)
      messages = session(context).assigns.messages
      :ok = Shifu.append(session, "c1", DefaultLoop.compacted(position, "both"))
      assert [%{summary: true} | _rest] = session(context).assigns.messages

      :ok = Shifu.rewind(session, "r1", position)
      assert session(context).assigns.messages == messages
    end

    test "is refused while a Run or a call is open", context do
      session = open_session(context)
      {:ok, ref} = Shifu.send_input(session, "m1", "use wait")
      assert_receive {:running, worker}
      before = all_entries(context)
      assert Shifu.rewind(session, "r1", {"main", 0}) == {:error, :busy}
      assert all_entries(context) == before
      send(worker, :go)
      :ok = Shifu.await_reply(ref)
      over(context, session)

      # A call in the background goes on after the Run.
      :ok = say(context, session, "m2", "use later")
      assert_receive {:running, worker}
      before = all_entries(context)
      assert Shifu.rewind(session, "r2", {"main", 0}) == {:error, :busy}
      assert all_entries(context) == before
      send(worker, :go)
    end

    test "is refused for a position that the line never was at", context do
      # The main line never took what is on the fork.
      lines =
        LinesTape.new()
        |> LinesTape.add("main", Entry.custom_recorded("note", 1))
        |> LinesTape.add("main", Entry.custom_recorded("note", 2))
        |> LinesTape.go_on("2", {"main", 2})
        |> LinesTape.add("main", Entry.custom_recorded("note", nil))

      for {line, entries} <- LinesTape.lines(lines),
          do: :ok = Tape.append(context.tape, line, 0, entries)

      session = open_session(context)
      _state = rest(context)
      before = all_entries(context)
      {"main", last} = at(session)

      for position <- [{"2", 1}, {"2", 2}, {"3", 1}, {"main", last + 1}] do
        assert Shifu.rewind(session, "r", position) == {:error, {:no_such_position, position}}
      end

      assert_raise FunctionClauseError, fn -> Shifu.rewind(session, "r", {"main", -1}) end
      assert all_entries(context) == before
      assert Shifu.rewind(session, "r", {"main", last}) == :ok
    end

    test "to where a call is open lays it down, and nothing is done again", context do
      session = open_session(context)
      {:ok, ref} = Shifu.send_input(session, "m1", "use wait")
      assert_receive {:running, worker}
      send(worker, :go)
      :ok = Shifu.await_reply(ref)
      over(context, session)
      call = requested(context, "wait")
      last = at(session)
      ran = ran(context)

      assert Shifu.rewind(session, "r1", call) == :ok
      _state = rest(context)

      assert [
               %{type: :thread_rewound},
               %{type: :stop_requested, data: %{target: :run, stop_id: nil, all: true}},
               %{type: :call_finished, data: cancelled},
               %{type: :run_finished, data: %{reason: :stopped}}
             ] = since(context, last)

      assert %{call_id: ^call, outcome: :cancelled, value: :rewound} = cancelled
      assert ran(context) == ran
      assert %{run: nil, calls: calls} = Shifu.status(session)
      assert calls == %{}
    end

    test "to where only a Run is open finishes it", context do
      session = open_session(context)
      :ok = say(context, session, "m1", "one")
      input = position_of(context, &(&1.type == :input_received))
      last = at(session)

      assert Shifu.rewind(session, "r1", input) == :ok
      _state = rest(context)

      assert Enum.map(since(context, last), & &1.type) == [
               :thread_rewound,
               :stop_requested,
               :run_finished
             ]
    end

    test "to where only a call in the background is open cancels it", context do
      session = open_session(context)
      :ok = say(context, session, "m1", "use later")
      assert_receive {:running, worker}
      position = at(session)
      send(worker, :go)
      # Its result wakes the model once more.
      await(fn -> ran(context) == 4 end)
      over(context, session)
      last = at(session)

      assert Shifu.rewind(session, "r1", position) == :ok
      _state = rest(context)

      assert Enum.map(since(context, last), & &1.type) ==
               [:thread_rewound, :stop_requested, :call_finished]
    end

    test "to a blank start keeps the list of now, also for the next opening", context do
      session = open_session(context)
      :ok = say(context, session, "m1", "one")
      list = session(context).configured
      last = at(session)

      assert Shifu.rewind(session, "r1", {"main", 0}) == :ok
      assert [%{type: :thread_rewound}, %{type: :plugins_changed}] = since(context, last)
      assert session(context).configured == list
      assert session(context).private[Counter].count == 0
      assert messages(context) == []

      :ok = Shifu.close_session(context.id)
      {:ok, session} = open(context)
      :ok = say(context, session, "m2", "two")
      assert messages(context) == ["two"]
    end

    test "stays after the agent and the branch are killed", context do
      session = open_session(context, [Counter, DefaultLoop], snapshot_every: 1)
      :ok = say(context, session, "m1", "one")
      position = at(session)
      then = state(context)
      :ok = say(context, session, "m2", "two")
      _state = rest(context)

      assert Shifu.rewind(session, "r1", position) == :ok
      crash(context)
      crash_branch(context)
      assert state(context) == then
      assert Shifu.rewind(session, "r1", position) == :ok
    end
  end

  describe "the list of plugins" do
    # Its `init` says that it was asked, and does what `answer` says.
    defp fragile(answer) do
      test = self()

      {Fragile,
       init: fn _thread ->
         send(test, {:init, self()})
         Agent.get(answer, & &1).()
       end}
    end

    defp with_fragile(context) do
      answer = start_supervised!({Agent, fn -> fn -> %{} end end}, id: :answer)
      session = open_session(context, [Counter, DefaultLoop, fragile(answer)])
      assert_receive {:init, _pipeline}
      :ok = say(context, session, "m1", "one")
      position = at(session)
      :ok = Shifu.remove_plugin(session, Fragile)
      %{session: session, position: position, answer: answer}
    end

    test "goes back, and who comes back is asked first", context do
      %{session: session, position: position} = with_fragile(context)
      :ok = Shifu.remove_plugin(session, Counter)

      assert Shifu.rewind(session, "r1", position) == :ok
      assert_received {:init, _pipeline}

      assert [{Counter, []}, {DefaultLoop, _loop}, {Fragile, _fragile}, _toolbox] =
               session(context).configured.plugins

      assert session(context).private[Counter].count == 1
    end

    test "that can't start leaves everything as it was", context do
      %{session: session, position: position, answer: answer} = with_fragile(context)
      Agent.update(answer, fn _was -> fn -> raise "no" end end)
      before = all_entries(context)
      then = state(context)

      assert {:error, %PluginCrash{plugin: Fragile}} = Shifu.rewind(session, "r1", position)
      assert all_entries(context) == before
      assert state(context) == then
    end

    # A rewind whose `init` of the plugin that comes back waits.
    defp held(context) do
      %{session: session, position: position, answer: answer} = with_fragile(context)

      Agent.update(answer, fn _was ->
        fn ->
          receive do
            :go -> %{}
          end
        end
      end)

      rewind = fn -> Task.async(fn -> Shifu.rewind(session, "r1", position) end) end
      first = rewind.()
      assert_receive {:init, pipeline}
      %{session: session, position: position, pipeline: pipeline, first: first, again: rewind}
    end

    test "is not gone back to once something is open", context do
      %{session: session, pipeline: pipeline, first: first} = held(context)
      {:ok, ref} = Shifu.send_input(session, "m2", "use wait")
      assert_receive {:running, worker}
      send(pipeline, :go)

      assert Task.await(first) == {:error, :busy}
      send(worker, :go)
      :ok = Shifu.await_reply(ref)
      refute Enum.any?(all_entries(context), &(&1.type == :thread_rewound))
    end

    test "is gone back to once for the same ID", context do
      %{pipeline: pipeline, first: first, again: again} = held(context)
      second = again.()
      # Both are with the manager.
      await(fn -> MapSet.size(:sys.get_state(branch(context)).changes) == 2 end)
      send(pipeline, :go)

      assert Task.await(first) == :ok
      assert Task.await(second) == :ok
      assert Enum.count(all_entries(context), &(&1.type == :thread_rewound)) == 1
    end

    test "is not gone back to for a branch that is gone", context do
      %{session: session, pipeline: pipeline, first: first} = held(context)
      crash_branch(context)
      assert {:error, _reason} = Task.await(first)
      send(pipeline, :go)

      # The manager makes one change at a time, so this comes after it.
      assert Shifu.add_plugin(session, {Counter, as: :next}) == :ok
      refute Enum.any?(all_entries(context), &(&1.type == :thread_rewound))
    end
  end

  describe "a rewind of which a part is killed" do
    for step <- [:asked_manager, :init, :handed_back, :handed_to_agent, :written, :rebuilding],
        part <- [:agent, :branch, :plugin_manager, :tape_writer] do
      test "goes through or not at all: #{part} at #{step}", context do
        %{session: session, position: position, answer: answer} = with_fragile(context)
        rewind = fn -> Shifu.rewind(session, "r1", position) end
        {task, release} = hold(unquote(step), context, answer, rewind)

        pid = Names.whereis({unquote(part), context.id})
        monitor = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
        release.()

        # Whatever it is told, it is told something.
        _reply = Task.await(task)
        Agent.update(answer, fn _was -> fn -> %{} end end)
        await(fn -> match?(%{state: :ready, run: nil}, Shifu.status(session)) end)
        await(fn -> rewind.() == :ok end)
        assert Enum.count(all_entries(context), &(&1.type == :thread_rewound)) == 1
        :ok = say(context, session, "m2", "after")
        assert messages(context) == ["one", "after"]
      end
    end

    # Starts the rewind and stops it at the step. The function lets it go on.
    defp hold(:asked_manager, context, _answer, rewind) do
      manager = suspend(context, :plugin_manager)
      task = Task.async(rewind)
      queued(manager)
      {task, fn -> resume(manager) end}
    end

    defp hold(:init, _context, answer, rewind) do
      Agent.update(answer, fn _was ->
        fn ->
          receive do
            :go -> %{}
          end
        end
      end)

      task = Task.async(rewind)
      assert_receive {:init, pipeline}
      {task, fn -> send(pipeline, :go) end}
    end

    defp hold(:handed_back, context, answer, rewind) do
      {task, release} = hold(:asked_manager, context, answer, rewind)
      branch = suspend(context, :branch)
      release.()
      queued(branch)
      {task, fn -> resume(branch) end}
    end

    defp hold(:handed_to_agent, context, answer, rewind) do
      {task, release} = hold(:handed_back, context, answer, rewind)
      agent = suspend(context, :agent)
      release.()
      queued(agent)
      {task, fn -> resume(agent) end}
    end

    defp hold(:written, context, _answer, rewind) do
      FaultyTape.break(context.faults, :append, {:after, waiting()})
      hold_at_fault(rewind)
    end

    defp hold(:rebuilding, context, _answer, rewind) do
      wait = waiting()

      read = fn ->
        FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> wait.() end)
      end

      FaultyTape.break(context.faults, :append, {:after, read})
      hold_at_fault(rewind)
    end

    defp waiting do
      test = self()

      fn ->
        send(test, {:held, self()})

        receive do
          :go -> :ok
        end
      end
    end

    defp hold_at_fault(rewind) do
      task = Task.async(rewind)
      assert_receive {:held, held}
      {task, fn -> send(held, :go) end}
    end

    defp suspend(context, part) do
      pid = Names.whereis({part, context.id})
      :ok = :sys.suspend(pid)
      pid
    end

    # It may be the one that was killed.
    defp resume(pid), do: if(Process.alive?(pid), do: :sys.resume(pid))

    defp queued(pid) do
      await(fn -> Process.info(pid, :message_queue_len) != {:message_queue_len, 0} end)
    end
  end

  describe "a rewind that can't be done for now" do
    setup context do
      session = open_session(context)
      :ok = say(context, session, "m1", "one")
      _state = rest(context)
      %{session: session, position: at(session)}
    end

    test "because the position can't be looked at", context do
      FaultyTape.break(context.faults, :read, :error)
      assert Shifu.rewind(context.session, "r1", context.position) == {:error, :broken}
      assert Shifu.rewind(context.session, "r1", context.position) == :ok
    end

    test "because the manager of plugins is away", context do
      :ok = Supervisor.terminate_child(Names.via({:plugins, context.id}), PluginManager)
      assert Shifu.rewind(context.session, "r1", context.position) == {:error, :restarting}
    end

    test "because the Tape can't be written", context do
      before = all_entries(context)
      FaultyTape.break(context.faults, :append, :error)
      assert Shifu.rewind(context.session, "r1", context.position) == {:error, :not_written}
      assert all_entries(context) == before
      assert Shifu.rewind(context.session, "r1", context.position) == :ok
    end
  end

  describe "a plugin that looks at the whole Tape" do
    test "isn't taken back, also when the Session is computed again", context do
      session = open_session(context, [Whole, Counter, DefaultLoop], snapshot_every: 1)
      :ok = say(context, session, "m1", "one")
      position = at(session)
      :ok = say(context, session, "m2", "two")
      :ok = Shifu.rewind(session, "r1", position)
      :ok = say(context, session, "m3", "three")
      _state = rest(context)

      seen = fn -> Enum.reverse(session(context).private[Whole].seen) end
      {"main", last} = at(session)
      all = for number <- 1..last, do: {"main", number}
      assert seen.() == all
      crash_branch(context)
      assert seen.() == all
      assert session(context).private[Counter].count == 2
    end

    test "has to say so with a boolean", context do
      plugins = [{Fragile, init: fn _thread -> %{whole_tape: :yes} end}]

      assert {:error, %PluginCrash{reason: {:invalid_answer, _parts}}} =
               open(context, plugins: plugins)
    end

    test "such as Budget still counts what was spent", context do
      session = open_session(context, [{Budget, max: 9}, DefaultLoop])
      :ok = say(context, session, "m1", "one")
      :ok = say(context, session, "m2", "two")
      position = at(session)
      for id <- 3..5, do: :ok = say(context, session, "m#{id}", "more")
      assert session(context).private[Budget].used == 5

      :ok = Shifu.rewind(session, "r1", position)
      assert session(context).private[Budget].used == 5
    end

    test "such as AutoLint knows of files changed in what was left", context do
      edit = [run: fn _args, _context -> {:ok, "edited"} end]
      toolbox = Map.put(context.toolbox, "edit_file", edit)
      session = open_session(%{context | toolbox: toolbox}, [AutoLint, DefaultLoop])
      :ok = say(context, session, "m1", "one")
      position = at(session)
      :ok = say(context, session, "m2", "use edit_file")
      assert session(context).assigns.lint == :ok

      :ok = Shifu.rewind(session, "r1", position)
      assert %{calls: calls} = session(context).private[AutoLint]
      assert calls == %{}
      assert session(context).assigns.lint == :ok
    end
  end

  describe "the examples" do
    test "the watcher of Builds leaves a build alone that a line has left", context do
      service = start_supervised!({Agent, fn -> [] end}, id: :service)
      state = %{thread: :none, service: {Agent, service}, seen: %{}, starting: MapSet.new()}
      requested = %{Entry.call_requested("start_build", %{}) | line: "main", number: 1}
      left = %{Entry.call_finished({"main", 1}, :cancelled, :rewound) | line: "main", number: 2}

      {:noreply, state} = Watcher.handle_info({:shifu, context.id, {:entry, requested}}, state)
      {:noreply, state} = Watcher.handle_info({:shifu, context.id, {:entry, left}}, state)
      # It never asked the service, which has no such function, and waits for what becomes
      # of the call.
      assert state.starting == MapSet.new([{"main", 1}])
    end

    test "SlackBridge posts no answer of a fork" do
      call = %Shifu.Session.Call{tool: "model", args: %{}, source: nil, meta: %{}}

      session = %{
        Shifu.Session.new("s_1")
        | line: "3",
          calls: %{{"main", 1} => call},
          private: %{queue: [], sending: nil}
      }

      entry = Entry.call_finished({"main", 1}, :ok, %{text: "done", tools: []})
      session = SlackBridge.apply_entry(session, entry)
      assert SlackBridge.propose(session) == :pass
      assert {:ok, [%{type: :call_requested}]} = SlackBridge.propose(%{session | line: "main"})
    end
  end
end
