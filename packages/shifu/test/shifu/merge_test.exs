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

  defp open(context, plugins \\ []) do
    plugins = Enum.concat(plugins, [Shifu.SmallLoop])
    start(context, plugins: plugins, toolbox: context.toolbox)
  end

  defp waiting(name) do
    # A line that broke has to start again first, which takes longer on a busy machine.
    assert_receive {:waiting, ^name, pid, context}, 2_000
    {pid, context}
  end

  defp ended(context, id), do: await(fn -> outcome(context, id) end)

  # The call that opened the fork.
  defp call_id(context, id) do
    Enum.find_value(tape(context), fn
      %{type: :call_requested, data: %{source: {:app, ^id}}} = entry -> Entry.position(entry)
      _other -> nil
    end)
  end

  defp outcomes(context, id) do
    call_id = call_id(context, id)

    for %{type: :call_finished, data: %{call_id: ^call_id}} = entry <- line(context, "main"),
        do: entry
  end

  defp told(context, name) do
    for %{type: :input_received, line: ^name, data: %{input_id: {:shifu_fork, _call}}} = entry <-
          tape(context),
        do: entry
  end

  defp running(context, session, id, opts \\ []) do
    :ok = fork_and_wait(session, "wait #{id}", [id: id] ++ opts)
    {tool, _context} = waiting(id)
    {tool, name(context, id)}
  end

  test "only the last answer of a fork comes back", context do
    session = open(context, [Counts])
    :ok = fork_and_wait(session, "run held", id: "a", meta: %{wake: true})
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
    :ok = push_and_wait(session, {:call, "held", %{}}, id: "c1", background: true, line: first)
    {call, _context} = waiting("tool")
    {inner, _nested} = running(context, session, "b", line: first)
    send(tool, {:say, "early"})
    await(fn -> Shifu.status(session, line: first).run == nil end)
    assert outcome(context, "a") == nil

    send(call, {:return, "late"})
    send(inner, {:say, "inner"})

    assert {:ok, _text} = ended(context, "a")
    assert [_one] = outcomes(context, "a")

    # Between two lines only the time tells which was first.
    assert %{type: :fork_reported, written_at: reported} = List.last(line(context, first))
    [finished] = outcomes(context, "a")
    assert DateTime.compare(reported, finished.written_at) != :gt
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

    # The fork had concluded, and didn't do so again.
    assert [%{type: :run_finished}, %{type: :fork_reported, data: reported}] =
             Enum.take(line(context, first), -2)

    assert %{fork: ^first, outcome: :ok, value: "found"} = reported
  end

  test "a subscriber goes on from what it has of each line, and gets all of any other", context do
    session = open(context)
    :ok = fork_and_wait(session, "one", id: "a")
    :ok = fork_and_wait(session, "two", id: "b")
    ended(context, "a")
    ended(context, "b")
    first = name(context, "a")
    second = name(context, "b")
    # The model has heard of both.
    await(fn -> rest(context) && Shifu.status(session).run == nil end)
    {"main", last} = Shifu.status(session).position

    assert Shifu.subscribe(session, %{"main" => last - 1, first => 2}) == :ok
    got = Enum.group_by(received(), & &1.line)

    assert got["main"] == [List.last(line(context, "main"))]
    assert got[first] == Enum.drop(line(context, first), 2)
    assert got[second] == line(context, second)
  end

  # All of it is sent before `Shifu.subscribe/2` returns.
  defp received do
    receive do
      {:shifu, _id, {:entry, entry}} -> [entry | received()]
    after
      0 -> []
    end
  end

  # Kills the thread instead of writing how the fork ended on the main line, once.
  defp fail_on_conclusion(faults, test) do
    fail_once(faults, test, :writing, fn line, entries ->
      line == "main" and Enum.any?(entries, &(&1.type == :call_finished))
    end)
  end

  # Kills the thread instead of writing the first group that the function is true for.
  defp fail_once(faults, test, message, for?) do
    for? = fn [_id, line, _expected, entries, _opts] -> for?.(line, entries) end

    FaultyTape.break_if(faults, :append, for?, fn _id, _line, _expected, _entries, _opts ->
      send(test, message)
      Shifu.SessionCase.die(:thread)
      raise "the storage failed"
    end)
  end

  test "a fork whose model keeps failing ends with that", context do
    session = open(context)
    {tool, _first} = running(context, session, "a")
    send(tool, {:return, {:error, :busy}})
    {again, _context} = waiting("a")
    send(again, {:return, {:error, {:no_retry, :down}}})

    assert ended(context, "a") == {:error, {:model_failed, {:no_retry, :down}}}
  end

  test "a fork that takes too long ends as that", context do
    session = open(context)
    :ok = fork_and_wait(session, "wait a", id: "a", timeout: 100)

    assert ended(context, "a") == {:error, :timeout}
  end

  test "a fork that is stopped alone ends as cancelled, and the rest goes on", context do
    session = open(context)
    {_tool, _first} = running(context, session, "a")
    {other, _second} = running(context, session, "b")

    :ok = Shifu.stop(session, "s1", call_id(context, "a"))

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
    :ok = fork_and_wait(session, "wait late", id: "b", timeout: 1_000)
    waiting("late")
    limit = DateTime.add(DateTime.utc_now(), 1_000, :millisecond)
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

    :ok = fork_and_wait(session, "wait a", id: "a")

    assert_receive :telling
    {_tool, _context} = waiting("a")
    name = name(context, "a")
    assert Enum.any?(line(context, name), &(&1.type == :fork_started))
    assert [_one] = told(context, name)
  end

  # Kills the thread instead of writing what the fork is told, once.
  defp fail_on_told(faults, test) do
    fail_once(faults, test, :telling, fn _line, entries ->
      Enum.any?(entries, &(&1.type == :input_received))
    end)
  end
end
