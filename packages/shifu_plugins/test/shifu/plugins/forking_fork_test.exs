defmodule Shifu.Plugins.ForkingForkTest do
  @moduledoc "`Shifu.Plugins.Forking`: the model works in forks, and goes back in one."

  use Shifu.SessionCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Forking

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

  defp fork(task, args \\ %{}), do: {"fork", Map.put(args, "task", task)}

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

  defp results(session, name),
    do:
      for(%{role: :tool, name: ^name, content: content} <- session.assigns.messages, do: content)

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

  test "a list of plugins is not for the model to give", context do
    session = open_session(context)
    forks(context, [fork("a", %{"config" => ["Shifu.Plugins.Forking"]})])
    :ok = send_and_wait(session, "m1", "go")

    assert [denied: {:invalid_args, _errors}] = results(over(context, session), "fork")
    refute_received {:waiting, "a", _pid}
  end

  describe "rewind in a fork" do
  end
end
