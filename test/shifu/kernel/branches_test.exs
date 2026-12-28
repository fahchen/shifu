defmodule Shifu.Kernel.BranchesTest do
  @moduledoc "The processes of the branches of a Session, driven from the kernel."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Kernel.Branches
  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Runtime
  alias Shifu.Starting
  alias Shifu.Tape

  defmodule Slow do
    @moduledoc false
    use Shifu.Scripted, only: [:check_entry]
  end

  defmodule Looping do
    @moduledoc false
    use Shifu.Scripted, only: [:propose, :apply_entry]
  end

  setup do
    %{owner: self(), toolbox: Forked.toolbox(self())}
  end

  defp open(context, opts \\ []) do
    plugins = Keyword.get(opts, :plugins, []) ++ Forked.plugins()
    start(context, plugins: plugins, toolbox: context.toolbox)
  end

  defp fork(agent, id, text, opts \\ []) do
    args = %{text: text, from: opts[:from]}
    args = if opts[:timeout], do: Map.put(args, :timeout, opts[:timeout]), else: args
    background = Keyword.get(opts, :background, true)
    entry = Entry.fork_requested(args, source: {:app, id}, background: background)
    on(agent, opts[:branch], {:start, entry})
  end

  defp on(agent, nil, request), do: GenServer.call(agent, request)
  defp on(agent, branch, request), do: GenServer.call(agent, {:on, branch, request})

  defp stop(agent, stop_id, target, branch \\ nil),
    do: on(agent, branch, {:stop, Entry.stop_requested(target, stop_id)})

  defp input(agent, branch, id, content),
    do: on(agent, branch, {:take, Entry.input_received(id, content)})

  defp waiting(name) do
    assert_receive {:waiting, ^name, pid, context}
    {pid, context}
  end

  defp process(context, part, branch),
    do: Names.whereis({part, Names.line(context.id, branch)})

  defp ids(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.reduce([], fn {id, _pid, _type, _modules}, ids -> [id | ids] end)
  end

  defp branches_of(context, branch) do
    for {_id, pid, _type, _modules} <-
          Supervisor.which_children(process(context, :branches, branch)),
        do: pid
  end

  # Kills the agent instead of writing how the call of a branch ended on the main
  # line, once. Every other group goes through.
  defp break_conclusion(faults, test) do
    FaultyTape.break(faults, :append, fn _id, _at, entries, _opts ->
      if Enum.any?(entries, &match?(%{type: :call_finished, branch: nil}, &1)) do
        send(test, :writing)
        Shifu.SessionCase.die(:agent)
        raise "the storage failed"
      else
        break_conclusion(faults, test)
      end
    end)
  end

  defp run_of(context, id),
    do: await(fn -> outcome(context, id) end)

  test "branches, and one in a branch, make the tree of the design", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    :ok = fork(agent, "f2", "wait b")
    waiting("a")
    waiting("b")
    first = name(context, "f1")
    :ok = fork(agent, "f3", "wait c", branch: first)
    waiting("c")
    nested = name(context, "f3")
    assert nested =~ "#{first}/"

    line = [
      Shifu.Kernel.Branch,
      :entry_pipelines,
      Shifu.Kernel.Plugins,
      :tool_runners,
      :branches
    ]

    assert ids(process(context, :branch_supervisor, nil)) == line

    second = name(context, "f2")
    assert ids(process(context, :branch_supervisor, first)) == line

    assert Enum.sort(branches_of(context, nil)) ==
             Enum.sort([
               process(context, :branch_supervisor, first),
               process(context, :branch_supervisor, second)
             ])

    assert branches_of(context, first) == [process(context, :branch_supervisor, nested)]
  end

  test "a branch that asks a slow plugin holds up no other line", context do
    test = context.owner

    check = fn session, entry ->
      if entry.type == :input_received and entry.data.content == "slow" do
        send(test, {:asking, session.branch, self()})
        receive(do: (:go_on -> :ok))
      else
        :ok
      end
    end

    agent = open(context, plugins: [{Slow, check_entry: check, timeout: 30_000}])
    :ok = fork(agent, "f1", "wait a")
    :ok = fork(agent, "f2", "wait b")
    waiting("a")
    waiting("b")
    [first, second] = [name(context, "f1"), name(context, "f2")]

    slow = Task.async(fn -> input(agent, first, "slow", "slow") end)
    assert_receive {:asking, ^first, pipeline}
    assert input(agent, second, "quick", "hi") == :ok
    assert input(agent, nil, "main", "hi") == :ok
    send(pipeline, :go_on)
    assert Task.await(slow) == :ok
  end

  test "200 groups on each of two branches keep the positions and numbers", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    :ok = fork(agent, "f2", "wait b")
    waiting("a")
    waiting("b")
    names = [name(context, "f1"), name(context, "f2")]

    names
    |> Enum.map(fn branch ->
      Task.async(fn ->
        for n <- 1..200,
            do: :ok = on(agent, branch, {:take, Entry.assigned(%{branch => n})})
      end)
    end)
    |> Task.await_many(30_000)

    tape = tape(context)
    assert Enum.map(tape, & &1.position) == Enum.to_list(1..length(tape))

    for branch <- [nil | names] do
      entries = line(context, branch)
      [first | _later] = numbers = Enum.map(entries, & &1.number)
      assert numbers == Enum.to_list(first..(first + length(numbers) - 1))
    end

    before = Enum.map(names, &on(agent, &1, :status))
    Enum.each(names, &Process.exit(process(context, :branch, &1), :kill))

    for {branch, status} <- Enum.zip(names, before) do
      assert status.assigns[branch] == 200
      # Plugins catch up with a state that was read anew in their next round.
      # A request that the kill takes with it is answered with an error.
      assert await(fn ->
               match?(%{assigns: a} when a == status.assigns, status(agent, branch))
             end)
    end
  end

  test "a branch that is killed leaves its tools and its branches to run", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    {tool, _context} = waiting("a")
    first = name(context, "f1")
    :ok = fork(agent, "f2", "wait b", branch: first)
    {inner, _context} = waiting("b")
    nested = process(context, :branch_supervisor, name(context, "f2"))
    branch = process(context, :branch, first)

    Process.exit(branch, :kill)
    await(fn -> process(context, :branch, first) not in [nil, branch] end)
    await(fn -> match?(%{state: :ready}, on(agent, first, :status)) end)

    assert Process.alive?(tool)
    assert Process.alive?(inner)
    assert process(context, :branch_supervisor, name(context, "f2")) == nested
    send(inner, {:say, "inner"})
    send(tool, {:say, "outer"})
    assert {:ok, _value} = run_of(context, "f1")
    assert {:ok, _value} = outcome(context, "f2")
    refute_received {:waiting, _name, _pid, _context}
  end

  test "a branch that breaks again and again ends with its branches, as an error", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = fork(agent, "f2", "wait b", branch: first)
    {inner, _context} = waiting("b")
    monitor = Process.monitor(inner)
    supervisor = process(context, :branch_supervisor, first)
    over = Process.monitor(supervisor)

    Enum.reduce_while(1..10, nil, fn _time, last ->
      next = fn ->
        pid = process(context, :branch, first)

        cond do
          not Process.alive?(supervisor) -> :over
          pid in [nil, last] -> nil
          true -> pid
        end
      end

      case await(next) do
        :over ->
          {:halt, nil}

        pid ->
          Process.exit(pid, :kill)
          {:cont, pid}
      end
    end)

    assert_receive {:DOWN, ^over, :process, ^supervisor, _reason}
    assert_receive {:DOWN, ^monitor, :process, ^inner, _reason}
    assert {:error, {:exit, _text}} = run_of(context, "f1")
    assert input(agent, nil, "m1", "hi") == :ok
  end

  test "an agent that is killed leaves the tools of the branches to run", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    :ok = fork(agent, "f2", "wait b")
    {a, _context} = waiting("a")
    {b, _context} = waiting("b")

    crash(context)

    assert Process.alive?(a)
    assert Process.alive?(b)
    send(a, {:say, "a"})
    send(b, {:say, "b"})
    assert {:ok, _value} = run_of(context, "f1")
    assert {:ok, _value} = run_of(context, "f2")
    refute_received {:waiting, _name, _pid, _context}
  end

  test "a stopped branch ends what it has open on the Tape, then its processes", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    {tool, _context} = waiting("a")
    first = name(context, "f1")
    supervisor = process(context, :branch_supervisor, first)
    over = Process.monitor(supervisor)
    gone = Process.monitor(tool)

    [call] =
      for %{type: :call_requested, data: %{source: {:app, "f1"}}} = e <- tape(context), do: e

    :ok = stop(agent, "s1", call.number)

    assert_receive {:DOWN, ^over, :process, ^supervisor, _reason}
    assert_receive {:DOWN, ^gone, :process, ^tool, _reason}
    assert run_of(context, "f1") == {:cancelled, nil}

    types = Enum.map(line(context, first), & &1.type)
    assert :stop_requested in types
    assert List.last(types) == :run_finished

    finished = for %{type: :run_finished} = e <- line(context, first), do: e.position
    ended = for %{type: :call_finished, branch: nil} = e <- tape(context), do: e.position
    assert Enum.max(finished) < Enum.max(ended)
    assert branches_of(context, nil) == []
  end

  test "a branch that doesn't answer is ended, while status and forks go on", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    supervisor = process(context, :branch_supervisor, first)
    over = Process.monitor(supervisor)
    branch = process(context, :branch, first)
    :ok = :sys.suspend(branch)

    [call] =
      for %{type: :call_requested, data: %{source: {:app, "f1"}}} = e <- tape(context), do: e

    :ok = stop(agent, "s1", call.number)

    assert %{state: :ready} = on(agent, nil, :status)
    :ok = fork(agent, "f2", "wait b")
    waiting("b")
    assert_receive {:DOWN, ^over, :process, ^supervisor, _reason}, 8_000
    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a branch that is done is ended once its conclusion is written", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    {tool, _context} = waiting("a")
    first = name(context, "f1")
    supervisor = process(context, :branch_supervisor, first)
    over = Process.monitor(supervisor)
    test = context.owner

    # The conclusion is on its way to the Tape when the agent is killed.
    break_conclusion(context.faults, test)

    send(tool, {:say, "found"})
    assert_receive :writing
    assert Process.alive?(supervisor)

    assert {:ok, _value} = run_of(context, "f1")
    assert_receive {:DOWN, ^over, :process, ^supervisor, _reason}

    [call] =
      for %{type: :call_requested, data: %{source: {:app, "f1"}}} = e <- tape(context), do: e

    assert [_one] =
             for(
               %{type: :call_finished, branch: nil, data: %{call_id: id}} = e <- tape(context),
               id == call.number,
               do: e
             )
  end

  test "closing a Session ends the branches first, and they go on later", context do
    tools = %{"held" => held(context.owner, "tool")}
    context = %{context | toolbox: Forked.toolbox(context.owner, tools)}
    agent = open(context)
    :ok = fork(agent, "f1", "run held")
    {tool, _context} = waiting("tool")
    first = name(context, "f1")
    inner = Process.monitor(tool)
    branch = Process.monitor(process(context, :branch_supervisor, first))
    main = Process.monitor(process(context, :branch, nil))

    :ok = Shifu.close_session(context.id)

    assert_receive {:DOWN, ^branch, :process, _pid, _reason}
    assert_receive {:DOWN, ^main, :process, _pid, _reason}
    assert_receive {:DOWN, ^inner, :process, _pid, _reason}
    assert outcome(context, "f1") == nil

    assert Enum.filter(
             tape(context),
             &match?(
               %{type: :call_finished, data: %{outcome: outcome}}
               when outcome == :error or outcome == :unknown,
               &1
             )
           ) == []

    _agent = open(context)
    assert {:ok, _value} = run_of(context, "f1")

    assert Enum.any?(
             line(context, first),
             &match?(%{type: :call_finished, data: %{outcome: :unknown, value: :lost}}, &1)
           )
  end

  defp number(context, id) do
    [call] =
      for %{type: :call_requested, data: %{source: {:app, ^id}}} = entry <- tape(context),
          do: entry

    call.number
  end

  defp status(agent, branch), do: on(agent, branch, :status)

  # A branch that has answered and is gone.
  defp done(context, agent, id) do
    :ok = fork(agent, id, "wait #{id}")
    {tool, _context} = waiting(id)
    send(tool, {:say, id})
    assert {:ok, _value} = run_of(context, id)
    name(context, id)
  end

  # Holds up the text that a branch is told until the test says so.
  defp slow(test) do
    check = fn session, entry ->
      if session.branch != nil and entry.type == :input_received and
           not is_binary(entry.data.input_id) do
        send(test, {:asking, self()})

        receive do
          {:answer, verdict} -> verdict
        end
      else
        :ok
      end
    end

    {Slow, check_entry: check, timeout: 30_000}
  end

  # Until the agent knows, what is for the branch is still handed to it.
  defp line_gone(context, name),
    do: await(fn -> not is_map_key(:sys.get_state(pid(context)).lines, name) end)

  defp held_requests(context),
    do: await(fn -> :queue.len(:sys.get_state(pid(context)).held) > 0 end)

  test "a branch that is done takes no more requests, an unknown one none at all", context do
    agent = open(context)
    first = done(context, agent, "f1")

    assert status(agent, first) == {:rejected, :branch_finished}
    assert input(agent, first, "m1", "hi") == {:rejected, :branch_finished}
    assert input(agent, first, {:shifu_fork, first}, "wait f1") == :ok
    assert status(agent, "999") == {:error, {:no_such_branch, "999"}}
  end

  test "what is for a branch whose process isn't there waits for the next one", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    supervisor = process(context, :branch_supervisor, first)
    :ok = :sys.suspend(supervisor)
    Process.exit(process(context, :branch, first), :kill)
    line_gone(context, first)

    asked = Task.async(fn -> input(agent, first, "m1", "hi") end)
    held_requests(context)
    :ok = :sys.resume(supervisor)
    assert Task.await(asked) == :ok
  end

  test "what waits for a branch is refused if that ends first", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    :ok = fork(agent, "f2", "wait b")
    waiting("a")
    waiting("b")
    [first, second] = [name(context, "f1"), name(context, "f2")]
    :ok = :sys.suspend(process(context, :branch_supervisor, first))
    Process.exit(process(context, :branch, first), :kill)
    line_gone(context, first)

    request = {:on, first, {:take, Entry.input_received("m1", "hi")}}
    asked = Task.async(fn -> GenServer.call(agent, request, 15_000) end)
    held_requests(context)
    # Another line that goes down leaves it waiting.
    other = process(context, :branch, second)
    Process.exit(other, :kill)
    await(fn -> process(context, :branch, second) not in [nil, other] end)

    :ok = stop(agent, "s1", number(context, "f1"))
    assert Task.await(asked, 8_000) == {:rejected, :branch_finished}
    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a notice of a branch says which one it is of", context do
    change = fn session, entry ->
      if session.branch != nil and entry.type == :assigned,
        do: %{session | run: nil},
        else: session
    end

    processes = {Starting, fun: fn -> Agent.start_link(fn -> nil end) end}
    agent = open(context, plugins: [{Looping, apply_entry: change}, processes])
    :ok = Shifu.subscribe(agent)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = on(agent, first, {:take, Entry.assigned(%{a: 1})})

    assert_receive {:shifu, _id, {:branch, ^first, {:ignored_change, Looping, [:run]}}}
  end

  test "a branch has a time limit, which counts on when it starts again", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a", timeout: 300)
    waiting("a")
    first = name(context, "f1")
    Process.exit(process(context, :branch, first), :kill)

    assert run_of(context, "f1") == {:error, :timeout}
  end

  test "the Loop says what a branch concludes with", context do
    propose = fn session ->
      if session.branch != nil and session.run != nil,
        do: {:ok, [Entry.run_finished(:model_failed, %{error: :down})]},
        else: :pass
    end

    agent = start(context, plugins: [{Looping, propose: propose}], toolbox: context.toolbox)
    :ok = fork(agent, "f1", "anything")

    assert run_of(context, "f1") == {:error, :down}
  end

  test "a branch whose Run is stopped concludes with that", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")

    :ok = stop(agent, "s1", :run, name(context, "f1"))

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "what is sent to a branch before it has its text waits", context do
    agent = open(context, plugins: [slow(context.owner)])
    :ok = fork(agent, "f1", "wait a")
    assert_receive {:asking, pipeline}
    first = name(context, "f1")

    assert %{state: :starting} = status(agent, first)
    stopped = Task.async(fn -> stop(agent, "s1", :run, first) end)
    await(fn -> :queue.len(:sys.get_state(process(context, :branch, first)).put_off) == 1 end)
    send(pipeline, {:answer, :ok})

    assert Task.await(stopped) == :ok
    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a branch whose text is refused ends with that", context do
    agent = open(context, plugins: [slow(context.owner)])
    :ok = fork(agent, "f1", "wait a")
    assert_receive {:asking, pipeline}
    send(pipeline, {:answer, {:deny, :rude}})

    assert run_of(context, "f1") == {:error, {:rejected, :rude}}
  end

  test "a text that a plugin breaks on is told again", context do
    agent = open(context, plugins: [slow(context.owner)])
    :ok = fork(agent, "f1", "wait a")
    assert_receive {:asking, pipeline}
    Process.exit(pipeline, :kill)
    assert_receive {:asking, again}
    send(again, {:answer, :ok})

    waiting("a")
  end

  test "a branch that is stopped while it is told ends", context do
    agent = open(context, plugins: [slow(context.owner)])
    :ok = fork(agent, "f1", "wait a")
    assert_receive {:asking, pipeline}
    :ok = stop(agent, "s1", number(context, "f1"))
    send(pipeline, {:answer, {:deny, :late}})

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a branch that is stopped before it opened its line never does", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    :ok = stop(agent, "s1", number(context, "f1"))

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a branch that has reported takes nothing more, and reports again", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    {tool, _context} = waiting("a")
    first = name(context, "f1")
    main = process(context, :branch, nil)
    :ok = :sys.suspend(main)
    send(tool, {:say, "found"})
    await(fn -> :sys.get_state(process(context, :branch, first)).reported end)

    assert input(agent, first, "m1", "hi") == {:rejected, :branch_finished}
    Process.exit(main, :kill)
    assert {:ok, _value} = run_of(context, "f1")
  end

  test "a branch doesn't rewind", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")

    assert on(agent, first, {:rewind, Entry.branched(1, "r1")}) == {:error, :busy}
  end

  test "a plugin can't open a branch", context do
    propose = fn session ->
      if session.run != nil and session.branch == nil,
        do: {:ok, [Entry.fork_requested(%{text: "hi", from: nil}, [])]},
        else: :pass
    end

    agent = start(context, plugins: [{Looping, propose: propose}], toolbox: context.toolbox)
    :ok = Shifu.subscribe(agent)
    :ok = input(agent, nil, "m1", "hi")
    rest(context)

    refute Enum.any?(tape(context), &(&1.type == :call_requested))
  end

  test "a branch goes on from before the list changed, with the list of now", context do
    agent = open(context)
    :ok = input(agent, nil, "m1", "hi")
    before = Shifu.status(agent).position
    :ok = Shifu.add_plugin(agent, {Looping, []})

    :ok = fork(agent, "f1", "wait a", from: before)
    waiting("a")

    assert Enum.any?(line(context, name(context, "f1")), &(&1.type == :configured))
  end

  test "a branch keeps its list when the application has another one", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    first = name(context, "f1")
    :ok = Shifu.close_session(context.id)

    agent = open(context, plugins: [{Looping, []}])
    {tool, _context} = waiting("a")
    send(tool, {:say, "from a"})

    assert run_of(context, "f1") == {:ok, "from a"}
    refute Enum.any?(line(context, first), &(&1.type == :configured))
    assert Shifu.status(agent).position > 0
  end

  test "a stop that a branch didn't get to before a restart cancels its call", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    :ok = :sys.suspend(process(context, :branch, name(context, "f1")))
    :ok = stop(agent, "s1", number(context, "f1"))
    :ok = Shifu.close_session(context.id)

    _agent = open(context)

    assert run_of(context, "f1") == {:cancelled, nil}
  end

  test "a branch that can't read the Tape to open its line tries again", context do
    agent = open(context)
    :ok = :sys.suspend(process(context, :branches, nil))
    asked = Task.async(fn -> fork(agent, "f1", "wait a") end)
    assert Task.await(asked) == :ok
    # The first read is the one of the new line, the next that of what it forks from.
    faults = context.faults
    after_load = fn -> FaultyTape.break(faults, :read, :error) end
    FaultyTape.break(faults, :read, {:after, after_load})
    :ok = :sys.resume(process(context, :branches, nil))

    waiting("a")
  end

  test "a fork waits while the Branches of its line are gone", context do
    agent = open(context)
    supervisor = process(context, :branch_supervisor, nil)
    :ok = Supervisor.terminate_child(supervisor, :branches)
    :ok = fork(agent, "f1", "wait a")
    refute_received {:waiting, "a", _pid, _context}
    {:ok, _pid} = Supervisor.restart_child(supervisor, :branches)

    waiting("a")
  end

  test "lines that find they have missed something read the Tape again", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    :ok = fork(agent, "f2", "wait b")
    waiting("a")
    waiting("b")
    [first, second] = [name(context, "f1"), name(context, "f2")]
    rest(context)

    # An entry of the main line that nobody has been told of.
    tape = tape(context)
    entry = %{Entry.assigned(%{missed: true}) | position: length(tape) + 1, number: 999}
    entry = %{entry | written_at: DateTime.utc_now()}
    :ok = Tape.append(context.tape, length(tape), [entry])
    :sys.replace_state(pid(context), &%{&1 | index: nil})

    _refused = on(agent, first, {:take, Entry.assigned(%{a: 1})})
    # One of them may still be reading.
    await(fn -> on(agent, second, {:take, Entry.assigned(%{b: 1})}) == :ok end)
    await(fn -> match?(%{assigns: %{b: 1}}, status(agent, second)) end)
  end

  test "an agent that can't read the Tape says so to who asks a branch", context do
    agent = open(context)
    :ok = fork(agent, "f1", "wait a")
    waiting("a")
    rest(context)
    :sys.replace_state(pid(context), &%{&1 | index: nil})
    FaultyTape.break(context.faults, :read, :error)

    assert status(agent, name(context, "f1")) == {:error, :broken}
  end

  test "a time limit for a call that is over says nothing", context do
    agent = open(context)
    send(process(context, :branch, nil), {:close_timeout, self()})

    assert %{state: :ready} = Shifu.status(agent)
  end

  test "one that is being started when the line sweeps is left alone", context do
    _agent = open(context)

    opts = [
      id: context.id,
      branch: "1",
      fork: %{parent: context.id, args: fn -> %{text: "x", from: nil} end},
      given: fn -> %{} end,
      snapshot_every: 100,
      max_proposals: 100
    ]

    branches = Names.whereis({:branches, context.id})
    waiting = &(Process.info(branches, :message_queue_len) == {:message_queue_len, &1})

    # As if the line was killed right after it had asked for the branch.
    :ok = :sys.suspend(branches)
    started = Task.async(fn -> Branches.start(context.id, opts) end)
    await(fn -> waiting.(1) end)
    swept = Task.async(fn -> Branches.sweep(context.id, context.id, ["1"]) end)
    await(fn -> waiting.(2) end)
    :ok = :sys.resume(branches)
    assert {:ok, pid} = Task.await(started)
    monitor = Process.monitor(pid)
    assert Task.await(swept) == :ok
    refute_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 100
  end

  test "the supervisor of a branch is started once", context do
    _agent = open(context)
    args = fn -> %{text: "x", from: nil} end

    opts = [
      id: context.id,
      branch: "77",
      fork: %{parent: context.id, call: 77, args: args},
      given: fn -> %{} end,
      snapshot_every: 100,
      max_proposals: 100
    ]

    assert {:ok, pid} = Branches.start(context.id, opts)
    assert Branches.start(context.id, opts) == {:ok, pid}

    assert {:error, {%KeyError{}, _stacktrace}} =
             Branches.start(context.id, Keyword.delete(opts, :id))

    assert Branches.start({context.id, "none"}, opts) == :unavailable
    over = Process.monitor(pid)
    :ok = Branches.sweep(context.id, context.id, [])
    assert_receive {:DOWN, ^over, :process, ^pid, _reason}
    assert Branches.stop(pid) == :ok
  end

  # Answers whoever has it start a branch.
  defmodule Answers do
    use GenServer

    @impl GenServer
    def init(answer), do: {:ok, answer}

    @impl GenServer
    def handle_call({:start_child, _child}, _from, answer), do: {:reply, answer, answer}
  end

  test "a branch that was killed as it started may be tried again", context do
    killed = {:shutdown, {:failed_to_start_child, Shifu.Kernel.Branch, :killed}}

    for {reason, answer} <- [
          {killed, {:killed, killed}},
          {:killed, {:killed, :killed}},
          {:no, {:error, :no}}
        ] do
      line = {context.id, inspect(reason)}
      name = Names.via({:branches, line})
      {:ok, _pid} = GenServer.start_link(Answers, {:error, reason}, name: name)
      assert Branches.start(line, id: context.id, branch: "1") == answer
    end
  end

  test "a branch that is killed again and again has its call fail", context do
    agent = open(context)
    line = Names.whereis({:branch_supervisor, context.id})
    name = {:branches, context.id}
    branches = Names.whereis(name)
    {id, _pid, _type, _modules} = List.keyfind(Supervisor.which_children(line), branches, 1)
    :ok = Supervisor.terminate_child(line, id)
    {:ok, _pid} = GenServer.start_link(Answers, {:error, :killed}, name: Names.via(name))

    :ok = fork(agent, "f1", "hi")
    await(fn -> outcome(context, "f1") end)
    assert outcome(context, "f1") == {:error, {:exit, "killed"}}
    assert %{state: :ready} = Shifu.status(agent)
  end

  test "a branch that is gone when it is taken back is started again", context do
    call = %OpenCall{id: 1, status: :running, worker: {context.owner, make_ref()}, branch: "1"}
    calls = %Calls{session_id: context.id, tools: %{}, open: %{1 => call}}
    runtime = struct(Runtime, calls: calls)

    assert %{status: :requested, worker: nil} =
             CallFlow.down(runtime, context.owner, :noproc).calls.open[1]
  end
end
