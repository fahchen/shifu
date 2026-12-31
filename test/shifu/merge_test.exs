defmodule Shifu.MergeTest do
  @moduledoc "How what a fork concludes with comes back to the line that opened it."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked

  defmodule Counts do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts), do: %{private: %{inputs: 0}}

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received}),
      do: put_private(session, :inputs, session.private.inputs + 1)

    def apply_entry(session, _entry), do: session
  end

  setup do
    test = self()
    tools = %{"held" => held(test, "tool")}
    %{owner: test, toolbox: Forked.toolbox(test, tools)}
  end

  defp open(context, plugins \\ [], opts \\ []) do
    plugins = Enum.concat(plugins, [{Shifu.DefaultLoop, opts}])
    start(context, plugins: plugins, toolbox: context.toolbox)
  end

  defp waiting(name) do
    assert_receive {:waiting, ^name, pid, context}
    {pid, context}
  end

  defp ended(context, id), do: await(fn -> outcome(context, id) end)

  defp number(context, id) do
    Enum.find_value(tape(context), fn
      %{type: :call_requested, data: %{source: {:app, ^id}}} = entry -> entry.number
      _other -> nil
    end)
  end

  defp outcomes(context, id) do
    number = number(context, id)

    for %{type: :call_finished, line: nil, data: %{call_id: ^number}} = entry <- tape(context),
        do: entry
  end

  defp told(context, name) do
    for %{type: :input_received, data: %{input_id: {:shifu_fork, ^name}}} = entry <- tape(context),
        do: entry
  end

  defp running(context, session, id, opts \\ []) do
    :ok = Shifu.fork(session, "wait #{id}", [id: id] ++ opts)
    {tool, _context} = waiting(id)
    {tool, name(context, id)}
  end

  test "only the last answer of a fork comes back", context do
    session = open(context, [Counts])
    :ok = Shifu.fork(session, "run held", id: "a")
    {tool, _context} = waiting("tool")
    send(tool, {:say, "seen"})

    assert {:ok, text} = ended(context, "a")
    assert text =~ "done: "
    rest(context)
    %{runtime: %{kernel: %{session: state}}} = rest(context)

    assert [%{name: "fork", content: {:ok, ^text}}, %{role: :assistant}] =
             state.assigns.messages

    assert state.private[Counts].inputs == 0
  end

  test "a fork isn't done while a call of it or a fork in it has no outcome", context do
    session = open(context)
    {tool, first} = running(context, session, "a")
    :ok = Shifu.call(session, "held", %{}, id: "c1", background: true, line: first)
    {call, _context} = waiting("tool")
    {inner, _nested} = running(context, session, "b", line: first)
    send(tool, {:say, "early"})
    await(fn -> Shifu.status(session, line: first).run == nil end)
    assert outcome(context, "a") == nil

    send(call, {:return, "late"})
    send(inner, {:say, "inner"})

    assert {:ok, _text} = ended(context, "a")
    assert [_one] = outcomes(context, "a")
    ran = for %{type: :run_finished} = entry <- line(context, first), do: entry.position
    [finished] = outcomes(context, "a")
    assert Enum.max(ran) < finished.position
  end

  test "a crash before the conclusion is written leaves it to the next one", context do
    session = open(context)
    {tool, first} = running(context, session, "a")
    test = context.owner

    fail_on_conclusion(context.faults, test)
    send(tool, {:say, "found"})
    assert_receive :writing

    assert ended(context, "a") == {:ok, "found"}
    assert [_one] = outcomes(context, "a")
    assert Enum.any?(line(context, first), &(&1.type == :run_finished))
  end

  # Kills the agent instead of writing how the fork ended on the main line, once.
  defp fail_on_conclusion(faults, test) do
    FaultyTape.break(faults, :append, fn _id, _at, entries, _opts ->
      if Enum.any?(entries, &match?(%{type: :call_finished, line: nil}, &1)) do
        send(test, :writing)
        Shifu.SessionCase.die(:agent)
        raise "the storage failed"
      else
        fail_on_conclusion(faults, test)
      end
    end)
  end

  test "a fork whose model keeps failing ends with that", context do
    session = open(context, [], max_retries: 1, retry_delay: 0)
    {tool, _first} = running(context, session, "a")
    send(tool, {:return, {:error, :down}})
    {again, _context} = waiting("a")
    send(again, {:return, {:error, :down}})

    assert ended(context, "a") == {:error, :down}
  end

  test "a fork that takes too long ends as that", context do
    session = open(context)
    :ok = Shifu.fork(session, "wait a", id: "a", timeout: 100)

    assert ended(context, "a") == {:error, :timeout}
  end

  test "a fork that is stopped alone ends as cancelled, and the rest goes on", context do
    session = open(context)
    {_tool, _first} = running(context, session, "a")
    {other, _second} = running(context, session, "b")

    :ok = Shifu.stop(session, "s1", number(context, "a"))

    assert ended(context, "a") == {:cancelled, nil}
    send(other, {:say, "b"})
    assert ended(context, "b") == {:ok, "b"}
  end

  test "a stop of the Run ends the fork it waits for, not one in the background", context do
    session = open(context)
    :ok = send_and_wait(session, "m1", "wait main")
    {_model, _context} = waiting("main")
    {_tool, _first} = running(context, session, "a", background: false)
    {background, _second} = running(context, session, "b")

    :ok = Shifu.stop(session, "s1", :run)

    assert ended(context, "a") == {:cancelled, nil}
    assert Process.alive?(background)
    assert outcome(context, "b") == nil
  end

  test "a fork goes on after a restart of the node, and its time limit too", context do
    session = open(context)
    {_tool, first} = running(context, session, "a")
    :ok = Shifu.fork(session, "wait late", id: "b", timeout: 200)
    waiting("late")
    limit = DateTime.add(DateTime.utc_now(), 200, :millisecond)
    :ok = Shifu.close_session(context.id)
    await(fn -> DateTime.compare(DateTime.utc_now(), limit) == :gt end)

    _session = open(context)

    assert ended(context, "b") == {:error, :timeout}
    {tool, _context} = waiting("a")
    send(tool, {:say, "back"})
    assert ended(context, "a") == {:ok, "back"}
    assert [_one] = told(context, first)
  end

  test "the text is told after a crash that came before it, once", context do
    session = open(context)
    test = context.owner
    fail_on_told(context.faults, test)

    :ok = Shifu.fork(session, "wait a", id: "a")

    assert_receive :telling
    {_tool, _context} = waiting("a")
    name = name(context, "a")
    assert Enum.any?(line(context, name), &(&1.type == :branched))
    assert [_one] = told(context, name)
  end

  # Kills the agent instead of writing what the fork is told, once.
  defp fail_on_told(faults, test) do
    FaultyTape.break(faults, :append, fn _id, _at, entries, _opts ->
      if Enum.any?(entries, &match?(%Entry{type: :input_received}, &1)) do
        send(test, :telling)
        Shifu.SessionCase.die(:agent)
        raise "the storage failed"
      else
        fail_on_told(faults, test)
      end
    end)
  end
end
