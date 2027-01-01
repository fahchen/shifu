defmodule Shifu.Examples.ForkTest do
  @moduledoc "The examples in a Session with forks."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Entry
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.Budget
  alias Shifu.Examples.SlackBridge
  alias Shifu.Forked
  alias Shifu.Toolbox

  defmodule Slack do
    @moduledoc false
    def listen(_test), do: :ok

    def post(test, text) do
      send(Shifu.Held.pid(test), {:posted, text})
      {:ok, nil}
    end
  end

  setup do
    test = self()
    tools = %{"held" => held(test, "tool")}
    %{owner: test, toolbox: Forked.toolbox(test, tools)}
  end

  defp open(context, opts), do: start(context, options(context, opts))

  defp options(context, opts) do
    {plugins, opts} = Keyword.pop(opts, :plugins, [])
    [plugins: plugins ++ Forked.plugins(), toolbox: context.toolbox] ++ opts
  end

  defp waiting(name) do
    assert_receive {:waiting, ^name, pid, context}
    {pid, context}
  end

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
end
