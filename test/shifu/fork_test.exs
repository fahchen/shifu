defmodule Shifu.ForkTest do
  @moduledoc "Branches, as an application opens and uses them."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.Examples.Budget
  alias Shifu.Examples.SlackBridge
  alias Shifu.Forked
  alias Shifu.Kernel.Names
  alias Shifu.Secrets
  alias Shifu.Starting

  defmodule Gate do
    @moduledoc false
    use Shifu.Scripted, only: [:check_entry]
  end

  defmodule Notes do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_agent, _opts), do: %{private: %{seen: []}}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{content: content}}),
      do: put_private(session, :seen, [content | session.private.seen])

    def apply_entry(session, _entry), do: session
  end

  defmodule Slack do
    @moduledoc false
    def listen(_channel), do: :ok
  end

  @env "SHIFU_FORK_TEST_SECRET"
  @token "made-up-token-of-a-fork"

  setup_all do
    # Only the tests of this module read it.
    System.put_env(@env, @token)
  end

  setup do
    test = self()
    tools = %{"held" => held(test, "tool")}
    %{owner: test, toolbox: Forked.toolbox(test, tools)}
  end

  defp open(context, opts \\ []) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    start(context, [plugins: plugins ++ Forked.plugins(), toolbox: context.toolbox] ++ opts)
  end

  defp waiting(name) do
    assert_receive {:waiting, ^name, pid, context}
    {pid, context}
  end

  defp said(context), do: Enum.map(context.session.assigns.messages, & &1.content)

  defp ended(context, id), do: await(fn -> outcome(context, id) end)

  # The position of the last entry once nothing goes on.
  defp at_rest(context, agent) do
    rest(context)
    Shifu.status(agent).position
  end

  defp status(agent, name), do: Shifu.status(agent, branch: name)

  defp running(context, agent, id, opts \\ []) do
    :ok = Shifu.fork(agent, "wait #{id}", [id: id] ++ opts)
    {tool, held} = waiting(id)
    {tool, held, name(context, id)}
  end

  test "a branch goes on with the conversation, or with a blank one", context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    at_rest(context, agent)

    {_tool, held, first} = running(context, agent, "a")
    assert held.branch == first
    assert held.session.branch == first
    assert said(held) == ["hi", %{text: "done: \"hi\"", tools: []}, "wait a"]

    {_tool, blank, _second} = running(context, agent, "b", from: 0)
    assert said(blank) == ["wait b"]
  end

  test "a branch goes on from its own line, not from what another one wrote last", context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    at_rest(context, agent)
    {one, _held, _first} = running(context, agent, "a")

    # The last entries of the Tape are those of the first branch.
    {two, held, second} = running(context, agent, "b")
    assert said(held) == ["hi", %{text: "done: \"hi\"", tools: []}, "wait b"]

    {three, held, _nested} = running(context, agent, "c", branch: second)
    assert said(held) == ["hi", %{text: "done: \"hi\"", tools: []}, "wait b", "wait c"]
    Enum.each([three, two, one], &send(&1, {:say, "ok"}))
    ended(context, "a")
    ended(context, "b")
  end

  test "a fork from where the line has never been is refused", context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    at_rest(context, agent)

    assert Shifu.fork(agent, "x", id: "f1", from: 99) == {:error, {:no_such_position, 99}}
    assert_raise ArgumentError, ~r/:id/, fn -> Shifu.fork(agent, "x", []) end
    assert_raise ArgumentError, ~r/:from/, fn -> Shifu.fork(agent, "x", id: "f", from: -1) end

    assert_raise ArgumentError, ~r/:timeout/, fn ->
      Shifu.fork(agent, "x", id: "f", timeout: 0)
    end

    assert_raise ArgumentError, ~r/:meta/, fn -> Shifu.fork(agent, "x", id: "f", meta: 1) end

    assert_raise ArgumentError, ~r/:background/, fn ->
      Shifu.fork(agent, "x", id: "f", background: nil)
    end
  end

  test "branches and the main line run at once, each with a Run of its own", context do
    agent = open(context)
    {one, _held, first} = running(context, agent, "a")
    {two, _held, second} = running(context, agent, "b", background: false)
    {:ok, ref} = Shifu.send_input(agent, "m1", "wait main")
    :ok = Shifu.await_reply(ref)

    assert %{branches: branches} = Shifu.status(agent)
    assert Map.keys(branches) == Enum.sort([first, second])
    assert %{run: %{}, state: :ready} = branches[first]
    assert %{run: %{}} = status(agent, second)

    :ok = Shifu.stop(agent, "s1", :run, %{}, branch: first)
    assert ended(context, "a") == {:cancelled, nil}
    assert Process.alive?(two)
    refute Process.alive?(one)
  end

  test "the main line waits for a branch only that it opened for that", context do
    agent = open(context)
    :ok = Shifu.fork(agent, "wait a", id: "a", background: false)
    {tool, _held} = waiting("a")
    :ok = send_and_wait(agent, "m1", "wait main")

    refute_received {:waiting, "main", _pid, _context}
    send(tool, {:say, "found"})
    await(fn -> Shifu.status(agent).run == nil end)
    %{runtime: %{kernel: %{session: session}}} = rest(context)

    assert [
             %{content: "wait main"},
             %{name: "fork", content: {:ok, "found"}},
             %{role: :assistant}
           ] =
             session.assigns.messages
  end

  test "the model of the main line is asked once when a conclusion returns", context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    at_rest(context, agent)
    {tool, _held, _first} = running(context, agent, "a")
    assert %{run: nil} = Shifu.status(agent)

    send(tool, {:say, "found"})
    ended(context, "a")
    rest(context)

    asked =
      for %{type: :call_requested, branch: nil, data: %{tool: "model"}} <- tape(context), do: true

    assert length(asked) == 2
    %{runtime: %{kernel: %{session: session}}} = rest(context)

    assert [_hi, _answer, %{name: "fork", content: {:ok, "found"}}, %{role: :assistant}] =
             session.assigns.messages
  end

  test "a branch takes an input while it runs, and none once it is done", context do
    agent = open(context)
    {tool, _held, first} = running(context, agent, "a")

    {:ok, ref} = Shifu.send_input(agent, "m1", "wait more", %{}, branch: first)
    :ok = Shifu.await_reply(ref)
    send(tool, {:say, "so far"})
    # The model sees it in its next request, and that answer is the conclusion.
    assert {:ok, "done: " <> _rest} = ended(context, "a")
    assert Enum.any?(line(context, first), &match?(%{data: %{content: "wait more"}}, &1))
    {:ok, ref} = Shifu.send_input(agent, "m2", "late", %{}, branch: first)
    assert Shifu.await_reply(ref) == {:rejected, :branch_finished}
    assert Shifu.status(agent, branch: first) == {:rejected, :branch_finished}
    {:ok, ref} = Shifu.send_input(agent, "m3", "x", %{}, branch: "99")
    assert Shifu.await_reply(ref) == {:error, {:no_such_branch, "99"}}
    assert Shifu.fork(agent, "x", id: "f2", branch: first) == {:rejected, :branch_finished}
  end

  test "20 branches run at once, one more inside a branch, and all end", context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    at_rest(context, agent)
    ids = for n <- 1..20, do: "f#{n}"
    tools = Enum.map(ids, &elem(running(context, agent, &1), 0))
    first = name(context, "f1")
    {inner, _held, nested} = running(context, agent, "inner", branch: first)

    assert first =~ ~r/^\d+$/
    assert nested =~ ~r/^#{first}\/\d+$/
    assert map_size(Shifu.status(agent).branches) == 21

    Enum.each([inner | tools], &send(&1, {:say, "ok"}))
    for id <- ["inner" | ids], do: assert({:ok, _value} = ended(context, id))
    refute is_map_key(Shifu.status(agent), :branches)
  end

  test "a plugin can reject a fork", context do
    check = fn _session, entry ->
      if entry.type == :call_requested and entry.data.tool == "fork",
        do: {:deny, :no_forks},
        else: :ok
    end

    agent = open(context, plugins: [{Gate, check_entry: check}])
    assert Shifu.fork(agent, "x", id: "f1") == {:rejected, :no_forks}
  end

  test "a call of a branch can be held there and approved there", context do
    check = fn session, entry ->
      if entry.type == :call_requested and entry.data.tool == "held" and
           session.assigns[:approved] != true,
         do: {:hold, :ask},
         else: :ok
    end

    agent = open(context, plugins: [{Gate, check_entry: check}])
    {_tool, _held, first} = running(context, agent, "a")
    opts = [id: "c1", branch: first]

    assert Shifu.call(agent, "held", %{}, opts) == {:error, {:held, :ask}}
    :ok = Shifu.assign(agent, :approved, true, branch: first)
    assert Shifu.call(agent, "held", %{}, opts) == :ok
    {call, _context} = waiting("tool")
    assert Shifu.call(agent, "held", %{}, id: "c2") == {:error, {:held, :ask}}

    [number] = for {number, %{tool: "held"}} <- status(agent, first).calls, do: number
    :ok = Shifu.background(agent, number, %{}, branch: first)
    assert %{mode: :background} = status(agent, first).calls[number]
    :ok = Shifu.stop(agent, "s1", number, %{}, branch: first)
    await(fn -> not Process.alive?(call) end)

    :ok = Shifu.append(agent, "a1", Entry.custom("note", nil), branch: first)
    assert Enum.any?(line(context, first), &(&1.type == :custom))
    refute Enum.any?(line(context, nil), &(&1.type in [:custom, :assigned]))
  end

  test "the main line doesn't rewind while a branch runs, and a branch never", context do
    agent = open(context)
    :ok = send_and_wait(agent, "m1", "hi")
    position = at_rest(context, agent)
    {_tool, _held, first} = running(context, agent, "a")

    assert Shifu.rewind(agent, "r1", position) == {:error, :busy}
    assert Shifu.rewind(agent, "r2", position, branch: first) == {:error, :busy}
  end

  test "a rewind to the end of a branch takes over what it has", context do
    agent = open(context, plugins: [Notes])
    :ok = send_and_wait(agent, "m1", "hi")
    at_rest(context, agent)
    :ok = Shifu.fork(agent, "try", id: "a")
    first = await(fn -> name(context, "a") end)
    ended(context, "a")
    at_rest(context, agent)
    tip = List.last(line(context, first)).position
    :ok = Shifu.add_plugin(agent, {Gate, []})
    assert is_map_key(Shifu.status(agent).plugins, Gate)

    :ok = Shifu.rewind(agent, "r1", tip)

    %{runtime: %{kernel: %{session: session}}} = rest(context)
    assert ["hi", _answer, "try", %{text: "done: \"try\""}] = said(%{session: session})
    assert session.private[Notes].seen == ["try", "hi"]
    refute is_map_key(Shifu.status(agent).plugins, Gate)
  end

  test "branches use the processes of the plugins of the main line", context do
    test = context.owner
    child = fn -> Agent.start_link(fn -> send(test, :started) end) end
    agent = open(context, plugins: [{Starting, fun: child}])
    assert_receive :started
    {one, _held, _first} = running(context, agent, "a")
    {two, _held, _second} = running(context, agent, "b")

    [{_id, shared, _type, _modules}] =
      Supervisor.which_children(Names.via({:plugin, context.id, Starting}))

    refute_received :started
    assert Shifu.remove_plugin(agent, Starting) == {:error, :busy}
    send(one, {:say, "a"})
    ended(context, "a")
    assert Shifu.remove_plugin(agent, Starting) == {:error, :busy}
    assert Process.alive?(shared)
    send(two, {:say, "b"})
    ended(context, "b")
    at_rest(context, agent)

    monitor = Process.monitor(shared)
    assert Shifu.remove_plugin(agent, Starting) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^shared, _reason}
  end

  test "each line takes out the secrets that it has read", context do
    echo = fn _args, context ->
      {:ok, value} = Secrets.fetch(context, Shifu.secret("token"))
      send(context.session.assigns.test, {:read, context.branch, Secrets.redact(context, value)})
      {:ok, "it is #{value}"}
    end

    context = %{context | toolbox: Map.put(context.toolbox, "echo", run: echo)}
    agent = open(context, plugins: [{Secrets, secrets: %{"token" => {:env, @env}}}])
    :ok = Shifu.assign(agent, :test, context.owner)
    {_tool, _held, first} = running(context, agent, "a")

    :ok = Shifu.call(agent, "echo", %{}, id: "c1", branch: first)

    assert_receive {:read, ^first, "[secret:token]"}
    :ok = Shifu.call(agent, "echo", %{}, id: "c2", branch: first)
    assert_receive {:read, ^first, "[secret:token]"}

    assert await(fn ->
             Enum.find_value(line(context, first), fn
               %{type: :call_finished, data: %{value: "it is " <> value}} -> value
               _other -> nil
             end)
           end) == "[secret:token]"

    refute inspect(tape(context), limit: :infinity, printable_limit: :infinity) =~ @token
  end

  test "a budget counts the calls of all lines", context do
    agent = open(context, plugins: [{Budget, max: 1}])
    {_tool, _held, _first} = running(context, agent, "a")
    :ok = Shifu.fork(agent, "wait b", id: "b", from: 0)
    second = await(fn -> name(context, "b") end)

    assert await(fn ->
             match?(%{held: [%{reason: :over_budget}]}, status(agent, second))
           end)

    refute_received {:waiting, "b", _pid, _context}
  end

  test "the Slack bridge doesn't post what a branch answers", context do
    agent = open(context, plugins: [{SlackBridge, channel: "#dev", slack: Slack}])
    :ok = Shifu.fork(agent, "try", id: "a", meta: %{wake: false})
    ended(context, "a")
    at_rest(context, agent)

    refute Enum.any?(
             tape(context),
             &match?(%{type: :call_requested, data: %{tool: "slack_post"}}, &1)
           )
  end

  test "a status doesn't wait long for a branch that doesn't answer", context do
    agent = open(context)
    {_tool, _held, first} = running(context, agent, "a")
    :ok = :sys.suspend(Names.whereis({:branch, {context.id, first}}))

    assert %{state: :ready, branches: %{^first => %{state: :starting}}} = Shifu.status(agent)
  end
end
