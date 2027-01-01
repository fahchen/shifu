defmodule Shifu.ForkTest do
  @moduledoc "Forks, as an application opens and uses them."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.Budget
  alias Shifu.Examples.SlackBridge
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Queue
  alias Shifu.Secrets
  alias Shifu.Starting
  alias Shifu.Toolbox

  defmodule Gate do
    @moduledoc false
    use Shifu.Scripted, only: [:check_entry]
  end

  defmodule Notes do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{private: %{seen: []}}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{content: content}}),
      do: put_private(session, :seen, [content | session.private.seen])

    def apply_entry(session, _entry), do: session
  end

  defmodule Slack do
    @moduledoc false
    def listen(_test), do: :ok

    def post(test, text) do
      send(Shifu.Held.pid(test), {:posted, text})
      {:ok, nil}
    end
  end

  @token "made-up-token-of-a-fork"

  def secret, do: {:ok, @token}

  setup do
    test = self()
    tools = %{"held" => held(test, "tool")}
    %{owner: test, toolbox: Forked.toolbox(test, tools)}
  end

  defp open(context, opts \\ []), do: start(context, options(context, opts))

  defp options(context, opts \\ []) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    [plugins: plugins ++ Forked.plugins(), toolbox: context.toolbox] ++ opts
  end

  defp waiting(name) do
    assert_receive {:waiting, ^name, pid, context}
    {pid, context}
  end

  defp said(context), do: Enum.map(context.session.assigns.messages, & &1.content)

  defp ended(context, id), do: await(fn -> outcome(context, id) end)

  # The position of the last entry once nothing goes on. A Run that waits for a call
  # is at rest, too.
  defp at_rest(context, session) do
    rest(context)
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)
    rest(context)
    Shifu.status(session).position
  end

  defp status(session, name), do: Shifu.status(session, line: name)

  defp running(context, session, id, opts \\ []) do
    :ok = fork_and_wait(session, "wait #{id}", [id: id, meta: %{wake: true}] ++ opts)
    {tool, held} = waiting(id)
    {tool, held, name(context, id)}
  end

  test "a fork goes on with the conversation, or with a blank one", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    at_rest(context, session)

    {_tool, held, first} = running(context, session, "a")
    assert held.line == first
    assert held.session.line == first
    assert said(held) == ["hi", %{text: "done: \"hi\"", tools: []}, "wait a"]

    {_tool, blank, _second} = running(context, session, "b", from: {"main", 0})
    assert said(blank) == ["wait b"]
  end

  test "a fork goes on from its own line, not from what another one wrote last", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    at_rest(context, session)
    {one, _held, _first} = running(context, session, "a")

    # The last entries that were written are those of the first fork.
    {two, held, second} = running(context, session, "b")
    assert said(held) == ["hi", %{text: "done: \"hi\"", tools: []}, "wait b"]

    {three, held, _nested} = running(context, session, "c", line: second)
    assert said(held) == ["hi", %{text: "done: \"hi\"", tools: []}, "wait b", "wait c"]
    Enum.each([three, two, one], &send(&1, {:say, "ok"}))
    ended(context, "a")
    ended(context, "b")
  end

  test "a fork from where the line has never been is refused", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    at_rest(context, session)

    assert fork_and_wait(session, "x", id: "f1", from: {"main", 99}) ==
             {:error, {:no_such_position, {"main", 99}}}

    assert_raise ArgumentError, ~r/:id/, fn -> fork_and_wait(session, "x", []) end

    assert_raise ArgumentError, ~r/:from/, fn ->
      fork_and_wait(session, "x", id: "f", from: {"main", -1})
    end

    assert_raise ArgumentError, ~r/:timeout/, fn ->
      fork_and_wait(session, "x", id: "f", timeout: 0)
    end

    assert_raise ArgumentError, ~r/:meta/, fn -> fork_and_wait(session, "x", id: "f", meta: 1) end

    assert_raise ArgumentError, ~r/:background/, fn ->
      fork_and_wait(session, "x", id: "f", background: nil)
    end
  end

  test "forks and the main line run at once, each with a Run of its own", context do
    session = open(context)
    {one, _held, first} = running(context, session, "a")
    {two, _held, second} = running(context, session, "b", background: false)

    assert %{forks: forks, run: %{}} = Shifu.status(session)
    assert Map.keys(forks) == Enum.sort([first, second])
    assert %{run: %{}, state: :ready} = forks[first]
    assert %{run: %{}} = status(session, second)

    :ok = Shifu.stop(session, "s1", :run, %{}, line: first)
    assert ended(context, "a") == {:cancelled, nil}
    assert Process.alive?(two)
    refute Process.alive?(one)
  end

  test "the main line waits for a fork only that it opened for that", context do
    session = open(context)
    :ok = fork_and_wait(session, "wait a", id: "a", background: false)
    {tool, _held} = waiting("a")
    :ok = send_on(session, "m1", "hi")

    assert asked(context, "main") == []
    send(tool, {:say, "found"})
    ended(context, "a")
    at_rest(context, session)
    %{runtime: %{kernel: %{session: state}}} = rest(context)

    assert [
             %{name: "fork", content: {:ok, "found"}},
             %{content: "hi"},
             %{role: :assistant}
           ] =
             state.assigns.messages
  end

  test "the model of the main line is asked once when a conclusion returns", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    at_rest(context, session)
    {tool, _held, _first} = running(context, session, "a")
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)

    send(tool, {:say, "found"})
    ended(context, "a")
    at_rest(context, session)

    assert length(asked(context, "main")) == 2
    %{runtime: %{kernel: %{session: state}}} = rest(context)

    assert [_hi, _answer, %{name: "fork", content: {:ok, "found"}}, %{role: :assistant}] =
             state.assigns.messages
  end

  test "a fork takes an input while it runs, and once it is idle, but none once it is closed",
       context do
    session = open(context)
    {tool, _held, first} = running(context, session, "a")

    {:ok, ref} = Shifu.push(session, {:user, "more"}, id: "m1", line: first)
    send(tool, {:say, "so far"})
    :ok = Shifu.await_reply(ref, 3_000)
    # The model sees it in the next Run, and that answer is the conclusion.
    assert {:ok, "done: " <> _rest} = ended(context, "a")
    assert Enum.any?(line(context, first), &match?(%{data: %{content: "more"}}, &1))
    {:ok, ref} = Shifu.push(session, {:user, "one more"}, id: "m2", line: first)
    assert Shifu.await_reply(ref, 3_000) == :ok

    assert Shifu.close_fork(session, first) == :ok
    assert Shifu.close_fork(session, first) == :ok
    assert Shifu.close_fork(session, "99") == {:error, {:no_such_line, "99"}}

    # While its process ends nobody may answer, and whoever sends something does it again.
    late = fn id ->
      {:ok, ref} = Shifu.push(session, {:user, "late"}, id: id, line: first)
      Shifu.await_reply(ref, 3_000)
    end

    closed = {:rejected, :fork_closed}
    assert await(fn -> with {:error, {:no_reply, _ended}} <- late.("m4"), do: nil end) == closed
    # That was written before.
    assert await(fn -> with {:error, {:no_reply, _ended}} <- late.("m2"), do: nil end) == :ok

    status = fn -> Shifu.status(session, line: first) end
    assert await(fn -> with {:error, {:no_reply, _ended}} <- status.(), do: nil end) == closed
    await(fn -> not is_map_key(Shifu.status(session), :forks) end)
    assert %{type: :fork_closed, data: %{reason: :closed}} = List.last(line(context, first))

    {:ok, ref} = Shifu.push(session, {:user, "x"}, id: "m3", line: "99")
    assert Shifu.await_reply(ref, 3_000) == {:error, {:no_such_line, "99"}}

    fork = fn -> fork_and_wait(session, "x", id: "f2", line: first) end

    assert await(fn -> with {:error, {:no_reply, _ended}} <- fork.(), do: nil end) == closed
  end

  # What it takes once its model has answered: the answer, the end of the Run and the
  # report, and then the outcome on the line that opened it.
  test "a conclusion is passed on once if all is killed right after it is written", context do
    {session, tool, first} = concluding(context)
    report(context, tool, first, {:after, fn -> die(:session) end})
    assert outcome(context, "a") == nil
    written = line(context, first)

    # Everything is started again from the Tape.
    ^session = start_again(context, options(context))
    passed_on_once(context, session, first, written)
  end

  test "a conclusion is passed on once if the thread is killed right after it is written",
       context do
    {session, tool, first} = concluding(context)
    report(context, tool, first, {:after, fn -> die(:thread) end})
    passed_on_once(context, session, first, line(context, first))
  end

  test "a conclusion is passed on once if nobody hears that it is written", context do
    {session, tool, first} = concluding(context)
    report(context, tool, first, :lost_answer)
    passed_on_once(context, session, first, line(context, first))
  end

  test "a fork reports the background calls lost after its last Run", context do
    context =
      update_in(context.toolbox["held"], &Keyword.merge(&1, background: true, max_retries: 2))

    session = open(context)
    :ok = fork_and_wait(session, "run held", id: "a")
    {tool, held} = waiting("tool")
    first = held.line
    lost = held.call_id
    await(fn -> match?(%{run: nil, state: :ready}, status(session, first)) end)
    await(fn -> :sys.get_state(Shifu.thread(session, first)).runtime.idle? end)

    at_rest(context, session)
    assert Process.alive?(tool)
    supervisor = Names.whereis({:session, context.id})
    monitor = Process.monitor(supervisor)
    Process.exit(supervisor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^supervisor, :killed}

    # Lose the answer to writing the report as well: its metadata must come from the Tape.
    FaultyTape.after_group(context.faults, 1, fn -> :ok end)
    test = self()

    FaultyTape.break(
      context.faults,
      :append,
      {:instead,
       fn id, line, expected, entries, opts ->
         assert [%{type: :fork_reported}] = entries
         :ok = Shifu.Tape.Memory.append(id, line, expected, entries, opts)
         send(test, :report_written)
         Process.exit(self(), :kill)
       end}
    )

    ^session = start_again(context, options(context))
    assert_receive :report_written
    assert {:ok, _conclusion} = ended(context, "a")

    assert [%{data: %{outcome: :unknown, value: :restarted, meta: %{restarted: true}}}] =
             for(
               %{type: :call_finished, data: %{call_id: ^lost}} = entry <- line(context, first),
               do: entry
             )

    assert %{type: :fork_reported, data: %{meta: %{lost: [^lost]}}} =
             List.last(line(context, first))

    assert [%{line: "main", data: %{meta: %{lost: [^lost]}}}] = outcomes_of(context, first)
    refute_received {:waiting, "tool", _tool, _context}
  end

  test "an unknown outcome written by a tool isn't a call lost on restart", context do
    context = update_in(context.toolbox["held"], &Keyword.put(&1, :background, true))
    session = open(context)
    :ok = fork_and_wait(session, "run held", id: "a")
    {tool, held} = waiting("tool")

    await(fn ->
      Enum.any?(
        line(context, held.line),
        &match?(%{type: :run_finished, data: %{status: :completed}}, &1)
      )
    end)

    send(tool, {:return, {:unknown, :restarted}})
    assert {:ok, _conclusion} = ended(context, "a")

    assert %{type: :fork_reported, data: %{meta: %{lost: []}}} =
             List.last(line(context, held.line))

    assert [%{line: "main", data: %{meta: %{lost: []}}}] = outcomes_of(context, held.line)
  end

  test "what is sent to a fork that reads that it has reported is done after that", context do
    {session, tool, first} = concluding(context)
    test = self()
    # The first read is for the list of plugins.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts -> :ok end)

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reading, self()})
      receive(do: (:go -> :ok))
    end)

    report(context, tool, first, {:after, fn -> Process.exit(self(), :kill) end})
    assert_receive {:reading, reader}
    fork = Names.whereis({:thread, Names.line(context.id, first)})
    rewind = {:rewind, Entry.thread_rewound({"main", 1}, "r")}
    asked = Task.async(fn -> GenServer.call(fork, rewind) end)
    waits? = &match?(%{about: {:look_back, _entry}}, &1)
    await(fn -> :queue.any(waits?, :sys.get_state(fork).runtime.asked) end)
    send(reader, :go)
    # A fork keeps what it was told.
    assert Task.await(asked) == {:error, {:no_such_position, {"main", 1}}}
    passed_on_once(context, session, first, line(context, first))
  end

  test "a fork has its text first, also if that couldn't be written at once", context do
    test = self()
    session = open(context)
    at_rest(context, session)
    fail_to_tell(context.faults)

    # What the fork reads before it does anything.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reading, self()})
      receive(do: (:go -> :ok))
    end)

    {:ok, _ref} = Shifu.fork(session, "wait a", id: "a")
    assert_receive {:reading, reader}
    first = name(context, "a")
    {:ok, more} = Shifu.push(session, {:user, "wait b"}, id: "m2", line: first)
    fork = Names.whereis({:thread, Names.line(context.id, first)})
    await(fn -> Queue.count(:sys.get_state(fork).runtime.queue) == 1 end)
    send(reader, :go)

    assert Shifu.await_reply(more, 3_000) == :ok
    said = for %{type: :input_received, data: data} <- line(context, first), do: data.content
    assert said == ["wait a", "wait b"]
    assert Shifu.stop(session, "s1", :run, %{}, line: first) == :ok
  end

  # The text of a fork can't be written at first.
  defp fail_to_tell(faults) do
    append = fn id, line, expected, entries, opts ->
      if Enum.any?(entries, &match?(%{data: %{input_id: {:shifu_fork, _line}}}, &1)) do
        {:error, :broken}
      else
        fail_to_tell(faults)
        Shifu.Tape.Memory.append(id, line, expected, entries, opts)
      end
    end

    FaultyTape.break(faults, :append, {:instead, append})
  end

  test "what comes while a fork reports has its turn after that, and is reported, too", context do
    {session, tool, first} = concluding(context)
    test = self()
    # Its answer and the end of its Run come before the report.
    FaultyTape.after_group(context.faults, 2, fn -> :ok end)

    FaultyTape.break(context.faults, :append, fn _id, line, _expected, entries, _opts ->
      send(test, {:reporting, self(), line, Enum.map(entries, & &1.type)})
      receive(do: (:go -> :ok))
    end)

    send(tool, {:say, "found"})
    assert_receive {:reporting, writer, ^first, [:fork_reported]}
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run, %{}, line: first) end)
    {:ok, input} = Shifu.push(session, {:user, "more"}, id: "m2", line: first)
    await_mail(writer, 2)
    send(writer, :go)

    assert Task.await(stop) == :ok
    assert Shifu.await_reply(input) == :ok
    assert ended(context, "a") == {:ok, "found"}
    # Nobody waits for that one, so the main line gets a copy.
    copy = await(fn -> Enum.find(line(context, "main"), &(&1.type == :fork_reported)) end)
    assert %{fork: ^first, outcome: :ok, value: "done: \"more\"", at: at, calls: []} = copy.data
    at_rest(context, session)

    assert %{type: :fork_reported, data: %{calls: [], at: nil}} =
             last = List.last(line(context, first))

    assert at == Entry.position(last)

    :ok = Shifu.rewind(session, "r1", Entry.position(last))
    %{runtime: %{kernel: %{session: state}}} = rest(context)

    assert ["hi", _answer, "wait a", %{text: "found"}, "more", %{text: _more}] =
             said(%{session: state})

    # The fork is the main line's now, and ends with that.
    await(fn ->
      match?(%{type: :fork_closed, data: %{reason: :rewound}}, List.last(line(context, first)))
    end)
  end

  test "a fork in a fork passes its conclusion on once, too", context do
    session = open(context)
    {_tool, _held, outer} = running(context, session, "a")
    {tool, _held, inner} = running(context, session, "b", line: outer)
    report(context, tool, inner, {:after, fn -> die(:session) end})
    assert outcome(context, "b") == nil
    written = line(context, inner)

    ^session = start_again(context, options(context))
    assert ended(context, "b") == {:ok, "found"}
    # The request that was lost with the rest is sent again.
    {tool, _held} = waiting("a")
    send(tool, {:say, "so far"})
    assert {:ok, _conclusion} = ended(context, "a")
    assert [%{line: ^outer}] = outcomes_of(context, inner)
    assert line(context, inner) == written
    refute_received {:waiting, "b", _tool, _held}
  end

  defp concluding(context) do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    at_rest(context, session)
    {tool, _held, first} = running(context, session, "a")
    {session, tool, first}
  end

  defp report(context, tool, fork, fault) do
    FaultyTape.after_group(context.faults, 2, fn -> :ok end)
    FaultyTape.break(context.faults, :append, fault)
    send(tool, {:say, "found"})
    await(fn -> match?(%{type: :fork_reported}, List.last(line(context, fork))) end)
  end

  defp passed_on_once(context, session, fork, written) do
    assert ended(context, "a") == {:ok, "found"}
    at_rest(context, session)
    assert [%{line: "main"}] = outcomes_of(context, fork)
    # For the input, and for the conclusion.
    assert length(asked(context, "main")) == 2

    # Nor does the next start pass it on again.
    :ok = Shifu.close_session(context.id)
    ^session = open(context)
    at_rest(context, session)
    assert [%{line: "main"}] = outcomes_of(context, fork)
    assert length(asked(context, "main")) == 2
    # It can go on, and isn't started for nothing.
    assert Shifu.status(session).forks == %{fork => %{state: :idle}}
    assert Shifu.status(session, line: fork) == %{state: :idle}

    # The fork has done nothing more.
    assert line(context, fork) == written
    refute_received {:waiting, "a", _tool, _held}
  end

  defp asked(context, line),
    do: for(%{type: :call_requested, data: %{tool: "model"}} = e <- line(context, line), do: e)

  # What says how the call that opened a fork has ended, but for the forks that were
  # opened while it was running.
  defp outcomes_of(context, fork) do
    for %{type: :call_finished, data: data} = entry <- tape(context),
        Lines.child(data.call_id) == fork and data.value != :forked,
        do: entry
  end

  test "20 forks run at once, one more inside a fork, and all are idle then", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    at_rest(context, session)
    ids = for n <- 1..20, do: "f#{n}"
    tools = Enum.map(ids, &elem(running(context, session, &1), 0))
    first = name(context, "f1")
    {inner, _held, nested} = running(context, session, "inner", line: first)

    assert first =~ ~r/^\d+$/
    assert nested =~ ~r/^#{first}\/\d+$/
    assert map_size(Shifu.status(session).forks) == 21

    Enum.each([inner | tools], &send(&1, {:say, "ok"}))
    for id <- ["inner" | ids], do: assert({:ok, _value} = ended(context, id))
    await(fn -> Enum.all?(Shifu.status(session).forks, &match?({_line, %{run: nil}}, &1)) end)
    assert map_size(Shifu.status(session).forks) == 21
  end

  test "a plugin can reject a fork", context do
    check = fn _session, entry ->
      if entry.type == :call_requested and entry.data.tool == "fork",
        do: {:deny, :no_forks},
        else: :ok
    end

    session = open(context, plugins: [{Gate, check_entry: check}])
    assert fork_and_wait(session, "x", id: "f1") == {:rejected, :no_forks}
  end

  test "a call of a fork can be held there and approved there", context do
    check = fn state, entry ->
      if entry.type == :call_requested and entry.data.tool == "held" and
           state.assigns[:approved] != true,
         do: {:hold, :ask},
         else: :ok
    end

    session = open(context, plugins: [{Gate, check_entry: check}])
    {_tool, _held, first} = running(context, session, "a")
    opts = [id: "c1", line: first]

    assert push_and_wait(session, {:call, "held", %{}}, opts) == {:error, {:held, :ask}}
    :ok = Shifu.assign(session, :approved, true, line: first)
    assert push_and_wait(session, {:call, "held", %{}}, opts) == :ok
    {call, _context} = waiting("tool")
    assert push_and_wait(session, {:call, "held", %{}}, id: "c2") == {:error, {:held, :ask}}

    [held] = for {id, %{tool: "held"}} <- status(session, first).calls, do: id
    :ok = Shifu.background(session, held, %{}, line: first)
    assert %{mode: :background} = status(session, first).calls[held]
    :ok = Shifu.stop(session, "s1", held, %{}, line: first)
    await(fn -> not Process.alive?(call) end)

    :ok = Shifu.append(session, "a1", Entry.custom_recorded("note", nil), line: first)
    assert Enum.any?(line(context, first), &(&1.type == :custom_recorded))
    refute Enum.any?(line(context, "main"), &(&1.type in [:custom_recorded, :assigns_changed]))
  end

  test "the main line doesn't rewind while a fork runs, and a fork never", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "hi")
    position = at_rest(context, session)
    {_tool, _held, first} = running(context, session, "a")

    assert Shifu.rewind(session, "r1", position) == {:error, :busy}
    assert Shifu.rewind(session, "r2", position, line: first) == {:error, :busy}
  end

  test "a rewind to the end of a fork takes over what it has", context do
    session = open(context, plugins: [Notes])
    :ok = send_and_wait(session, "m1", "hi")
    at_rest(context, session)
    :ok = fork_and_wait(session, "try", id: "a")
    first = await(fn -> name(context, "a") end)
    ended(context, "a")
    at_rest(context, session)
    %{type: :fork_reported} = last = List.last(line(context, first))
    :ok = Shifu.add_plugin(session, {Gate, []})
    assert is_map_key(Shifu.status(session).plugins, Gate)

    # To anywhere else on it, nothing goes back.
    earlier = {first, last.number - 1}
    assert Shifu.rewind(session, "r0", earlier) == {:error, {:no_such_position, earlier}}
    :ok = Shifu.rewind(session, "r1", Entry.position(last))

    %{runtime: %{kernel: %{session: state}}} = rest(context)
    assert ["hi", _answer, "try", %{text: "done: \"try\""}] = said(%{session: state})
    assert state.private[Notes].seen == ["try", "hi"]
    refute is_map_key(Shifu.status(session).plugins, Gate)
  end

  test "forks use the processes of the plugins of the main line", context do
    test = context.owner
    child = fn -> Agent.start_link(fn -> send(test, :started) end) end
    session = open(context, plugins: [{Starting, fun: child}])
    assert_receive :started
    {one, _held, _first} = running(context, session, "a")
    {two, _held, _second} = running(context, session, "b")

    [{_id, shared, _type, _modules}] =
      Supervisor.which_children(Names.via({:plugin_children, context.id, Starting}))

    refute_received :started
    assert Shifu.remove_plugin(session, Starting) == {:error, :busy}
    send(one, {:say, "a"})
    ended(context, "a")
    assert Shifu.remove_plugin(session, Starting) == {:error, :busy}
    assert Process.alive?(shared)
    send(two, {:say, "b"})
    ended(context, "b")
    at_rest(context, session)

    monitor = Process.monitor(shared)
    assert Shifu.remove_plugin(session, Starting) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^shared, _reason}
  end

  test "each line takes out the secrets that it has read", context do
    echo = fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Shifu.secret("token"))
      send(context.session.assigns.test, {:read, context.line, Secrets.redact(context, value)})
      {:ok, "it is #{value}"}
    end

    context = %{context | toolbox: Map.put(context.toolbox, "echo", run: echo)}
    session = open(context, plugins: [{Secrets, secrets: %{"token" => &__MODULE__.secret/0}}])
    :ok = Shifu.assign(session, :test, context.owner)
    {_tool, _held, first} = running(context, session, "a")

    :ok = push_and_wait(session, {:call, "echo", %{}}, id: "c1", line: first)

    assert_receive {:read, ^first, "[secret:token]"}
    :ok = push_and_wait(session, {:call, "echo", %{}}, id: "c2", line: first)
    assert_receive {:read, ^first, "[secret:token]"}

    assert await(fn ->
             Enum.find_value(line(context, first), fn
               %{type: :call_finished, data: %{value: "it is " <> value}} -> value
               _other -> nil
             end)
           end) == "[secret:token]"

    refute inspect(tape(context), limit: :infinity, printable_limit: :infinity) =~ @token
  end

  test "a secret that a call has read is taken out of it after a fork has left it", context do
    test = context.owner

    late = fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Shifu.secret("token"))
      send(test, {:holding, self(), context.call_id})
      receive(do: (:go_on -> {:ok, "it is #{value}"}))
    end

    context = %{context | toolbox: Map.put(context.toolbox, "late", run: late)}
    session = open(context, plugins: [{Secrets, secrets: %{"token" => &__MODULE__.secret/0}}])
    :ok = push_and_wait(session, {:call, "late", %{}}, id: "c1", background: true)
    assert_receive {:holding, call, id}

    {_tool, _held, first} = running(context, session, "a")
    left = Entry.call_finished(id, :cancelled, :forked).data
    assert Enum.any?(line(context, first), &(&1.data == left))

    send(call, :go_on)

    result =
      await(fn ->
        Enum.find(line(context, "main"), &match?(%{data: %{call_id: ^id, outcome: _outcome}}, &1))
      end)

    assert result.data.value == "it is [secret:token]"
    refute inspect(tape(context), limit: :infinity, printable_limit: :infinity) =~ @token
  end

  test "a budget counts the calls of all lines", context do
    session = open(context, plugins: [{Budget, max: 1}])
    {_tool, _held, _first} = running(context, session, "a")
    :ok = fork_and_wait(session, "wait b", id: "b", from: {"main", 0})
    second = await(fn -> name(context, "b") end)

    assert await(fn ->
             match?(%{held: [%{reason: :over_budget}]}, status(session, second))
           end)

    refute_received {:waiting, "b", _pid, _context}
  end

  # The fork cancels the call for itself, which says nothing about it on the main line.
  test "a lint isn't done for AutoLint because a fork leaves it", context do
    context = put_in(context.toolbox["lint"], held(context.owner, "lint"))
    context = put_in(context.toolbox["edit_file"], run: fn _args, _context -> {:ok, "done"} end)
    session = open(context, plugins: [AutoLint], tools: %{"lint" => Toolbox})
    :ok = push_and_wait(session, {:call, "edit_file", %{}}, id: "c1")
    {lint, %{call_id: call}} = waiting("lint")

    {tool, _held, first} = running(context, session, "a")
    left = Entry.call_finished(call, :cancelled, :forked).data
    assert Enum.any?(line(context, first), &(&1.data == left))
    rest(context)
    assert Shifu.status(session).assigns.lint == :stale
    send(lint, {:return, {:ok, []}})
    await(fn -> Shifu.status(session).assigns.lint == :ok end)
    # The fork takes up what the main line has written with its next entry.
    :ok = Shifu.append(session, "n1", Entry.custom_recorded("note", nil), line: first)
    assert status(session, first).assigns.lint == :ok

    send(tool, {:say, "a"})
    ended(context, "a")
    at_rest(context, session)
    # Neither line has started another one.
    assert [%{line: "main"}] =
             for(%{type: :call_requested, data: %{tool: "lint"}} = e <- tape(context), do: e)
  end

  test "the Slack bridge doesn't post what a fork answers", context do
    session = open(context, plugins: [{SlackBridge, channel: context.owner, slack: Slack}])
    :ok = fork_and_wait(session, "try", id: "a", meta: %{wake: false})
    ended(context, "a")
    at_rest(context, session)

    refute Enum.any?(
             tape(context),
             &match?(%{type: :call_requested, data: %{tool: "slack_post"}}, &1)
           )
  end

  test "a fork can be opened after the Slack bridge has posted, and posts nothing", context do
    bridge = {SlackBridge, channel: context.owner, slack: Slack}
    session = open(context, plugins: [bridge])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:posted, "done: \"hi\""}
    at_rest(context, session)

    :ok = fork_and_wait(session, "try", id: "a", meta: %{wake: false})
    assert ended(context, "a") == {:ok, "done: \"try\""}
    at_rest(context, session)
    assert %{broken: []} = Shifu.status(session)
    refute_received {:posted, _text}

    assert [%{line: "main"}] =
             for(
               %{type: :call_requested, data: %{tool: "slack_post"}} = e <- tape(context),
               do: e
             )

    # The main line goes on posting.
    :ok = send_and_wait(session, "m2", "bye")
    assert_receive {:posted, "done: \"bye\""}
  end

  test "a status doesn't wait long for a fork that doesn't answer", context do
    session = open(context)
    {_tool, _held, first} = running(context, session, "a")
    :ok = :sys.suspend(Names.whereis({:thread, {context.id, first}}))

    assert %{state: :ready, forks: %{^first => %{state: :starting}}} = Shifu.status(session)
  end

  # Has the fork wait right before it writes what it has concluded with.
  defp hold_report(context) do
    test = context.owner

    FaultyTape.break(context.faults, :append, fn _id, _line, _expected, entries, _opts ->
      if Enum.any?(entries, &(&1.type == :fork_reported)) do
        send(test, {:reporting, self()})
        receive(do: (:go_on -> :ok))
      else
        hold_report(context)
      end
    end)
  end

  test "what comes while a fork writes its report has its turn after that", context do
    session = open(context)
    {tool, _held, line} = running(context, session, "a")
    hold_report(context)
    send(tool, {:say, "ok"})
    assert_receive {:reporting, fork}
    {:ok, late} = Shifu.push(session, {:user, "one more"}, line: line)
    stop = Task.async(fn -> Shifu.stop(session, "s1", :run, %{}, line: line) end)
    await_mail(fork, 2)
    send(fork, :go_on)
    assert Shifu.await_reply(late) == :ok
    assert Task.await(stop) == :ok
    assert ended(context, "a") == {:ok, "ok"}
  end

  test "a fork whose Run breaks too often is an error", context do
    session = open(context, max_run_restarts: 0)
    {_tool, _held, line} = running(context, session, "a")
    Process.exit(Names.whereis({:thread, Names.line(context.id, line)}), :kill)
    assert ended(context, "a") == {:error, :crashed}
  end

  test "a fork takes what it is told before what comes while it starts", context do
    session = open(context)
    slow = {Starting, fun: Starting.waits(self())}
    tools = {Toolbox, tools: context.toolbox}
    plugins = Shifu.Held.name([slow, tools | Forked.plugins()])
    :ok = fork_and_wait(session, "hi there", id: "a", plugins: plugins)
    assert_receive {:starting, child}
    line = name(context, "a")
    note = Entry.custom_recorded("note", nil)
    adding = Task.async(fn -> Shifu.append(session, "n1", note, line: line) end)
    fork = Names.whereis({:thread, Names.line(context.id, line)})
    await(fn -> not :queue.is_empty(:sys.get_state(fork).runtime.asked) end)
    send(child, :go_on)
    assert Task.await(adding) == :ok
    ended(context, "a")

    order =
      for %{type: type} <- line(context, line),
          type in [:input_received, :custom_recorded],
          do: type

    assert order == [:input_received, :custom_recorded]
  end

  test "what a fork says that nobody waits for any more is nothing", context do
    session = open(context)
    before = at_rest(context, session)
    GenServer.cast(Shifu.thread(session), {:fork_refused, {"main", 99}, {:cancelled, nil}})
    GenServer.cast(Shifu.thread(session), {:fork_ready, "99"})
    assert at_rest(context, session) == before
  end
end
