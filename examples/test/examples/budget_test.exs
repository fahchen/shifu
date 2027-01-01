defmodule Shifu.Examples.BudgetTest do
  use Shifu.SessionCase, async: true

  import Shifu.ExampleCase, only: [break_everywhere: 2]

  alias Shifu.BuildService
  alias Shifu.Entry
  alias Shifu.Examples.Approval
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Budget
  alias Shifu.Examples.Builds
  alias Shifu.Plugins.DefaultLoop

  defmodule Generous do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def prepare_entry(_session, %{type: :call_finished} = entry),
      do: {entry, [custom("budget_reset", nil)]}
  end

  @plugins [{Budget, max: 2}, Approval, AutoLint, BackgroundTests, DefaultLoop]

  @scenarios %{
    "a long Run" => [plan: [["search"], ["search"], ["search"], ["search"]]],
    "a long Run, other inputs and a stop" => [
      plan: [["search"], ["search"], ["search"]],
      inputs: 3,
      stops: 1
    ],
    "a model that asks for what isn't there" => [
      plan: [["nothing"], ["model"], ["nothing"], ["nothing"]],
      inputs: 2
    ],
    "a model that fails, and a stop" => [plan: [["search"]], model_errors: 3, stops: 1],
    "edits and a deploy" => [
      plan: [["edit_file"], ["edit_file", "deploy"], ["search"]],
      findings: 1,
      inputs: 2,
      stops: 1
    ],
    "tools that break or move to the background" => [
      plan: [["search"], ["edit_file", "search"], ["deploy"]],
      moves: 1,
      crashes: 1,
      unknowns: 1,
      stops: 1
    ],
    "a plugin that breaks" => [plan: [["edit_file"], ["search"], ["deploy"]], stops: 1, faults: 3]
  }

  for {name, scenario} <- @scenarios do
    test "#{name}, broken everywhere" do
      assert break_everywhere(@plugins, unquote(Macro.escape(scenario))) == []
    end
  end

  # Asks for a tool in every answer, whatever comes back.
  defp start_with(context, tool, opts \\ []) do
    model = fn _args, _context -> {:ok, %{text: nil, tools: [%{name: tool, args: %{}}]}} end
    {plugins, opts} = Keyword.pop(opts, :plugins, [])

    toolbox = %{"model" => [run: model], "edit_file" => [run: fn _args, _context -> {:ok, 1} end]}
    plugins = Enum.concat([[{Budget, max: 3}], plugins, [DefaultLoop]])
    start(context, [plugins: plugins, toolbox: toolbox] ++ opts)
  end

  defp asked(context),
    do: Enum.count(entries(context), &match?(%{data: %{tool: "model", source: DefaultLoop}}, &1))

  defp over_budget(session), do: status(session, &match?([%{reason: :over_budget}], &1.held))

  defp status(session, fun) do
    await(fn ->
      status = Shifu.status(session)
      if fun.(status), do: status
    end)
  end

  defp allow(session, id),
    do: Shifu.append(session, id, Entry.custom_recorded("budget_reset", nil))

  test "a model that insists on what is denied is stopped at the limit", context do
    session = start_with(context, "nothing")
    :ok = send_and_wait(session, "m1", "go")

    assert %{run: %{}, calls: calls} = over_budget(session)
    assert calls == %{}
    assert asked(context) == 3

    :ok = allow(session, "r1")
    await(fn -> asked(context) == 6 end)
    over_budget(session)
    assert asked(context) == 6
  end

  test "a request that is denied doesn't count", context do
    # The model asks for a tool with that name, and there is none.
    session = start_with(context, "model")
    :ok = send_and_wait(session, "m1", "go")
    over_budget(session)
    assert asked(context) == 3
  end

  test "a request that a fork has left counts once, until it is known how it ended" do
    %{private: private} = Budget.init(:none, max: 2)
    session = %{Shifu.Session.new("s_1") | private: private}

    asked = [
      {Entry.call_requested("model", %{}), {"main", 4}},
      {Entry.call_finished({"main", 4}, :cancelled, :forked), {"3", 2}}
    ]

    used = fn later ->
      Enum.reduce(Enum.concat(asked, later), session, fn {entry, position}, session ->
        Budget.apply_entry(session, Entry.put_position(entry, position, DateTime.utc_now()))
      end).private.used
    end

    assert used.([]) == 1
    assert used.([{Entry.call_finished({"main", 4}, :ok, "hi"), {"main", 5}}]) == 1
    assert used.([{Entry.call_finished({"main", 4}, :denied, :no), {"main", 5}}]) == 0
  end

  test "a request is still held after another input and after a restart", context do
    session = start_with(context, "nothing", snapshot_every: 4)
    :ok = send_and_wait(session, "m1", "go")
    over_budget(session)

    :ok = send_on(session, "m2", "and?")
    over_budget(session)
    crash(context)
    over_budget(session)
    assert asked(context) == 3
  end

  test "a plugin can't agree in place of the application", context do
    session = start_with(context, "nothing", plugins: [Generous])
    :ok = send_and_wait(session, "m1", "go")
    over_budget(session)
    assert asked(context) == 3
  end

  test "a stop ends the Run, and the next one is held as well", context do
    session = start_with(context, "nothing")
    :ok = send_and_wait(session, "m1", "go")
    over_budget(session)

    :ok = Shifu.stop(session, "s1", :run)
    status(session, &(&1.run == nil and &1.held == []))
    :ok = send_and_wait(session, "m2", "once more")
    over_budget(session)
    assert asked(context) == 3
  end

  test "an application may agree with each message of a person", context do
    session = start_with(context, "nothing")

    for {id, count} <- [{"m1", 3}, {"m2", 6}, {"m3", 9}] do
      # The second and the third come while a request is held. Twice is once.
      for _again <- 1..2 do
        :ok = allow(session, {:budget, id})
        :ok = send_and_wait(session, id, "go")
      end

      await(fn -> asked(context) == count end)
      over_budget(session)
      assert asked(context) == count
    end
  end

  test "counts on when a call in the background wakes the model", context do
    # Changes something, finishes the Run, and is woken by tests that fail.
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      edit? =
        match?(%{role: role} when role != :tool, List.last(messages)) or
          match?(%{name: "run_tests", content: {:error, _red}}, List.last(messages))

      {:ok, %{text: "done", tools: if(edit?, do: [%{name: "edit_file", args: %{}}], else: [])}}
    end

    # The Run that asked for it has to be over, or the result wakes nobody.
    test = fn ->
      await(fn ->
        entries = entries(context)
        asked = entries |> Enum.filter(&(&1.data[:tool] == "run_tests")) |> List.last()
        Enum.any?(entries, &(&1.type == :run_finished and &1.number > asked.number))
      end)

      {:error, "red"}
    end

    session =
      start(context,
        plugins: [{Budget, max: 7}, {BackgroundTests, test: test}, DefaultLoop],
        toolbox: %{
          "model" => [run: model],
          "edit_file" => [run: fn _args, _context -> {:ok, 1} end]
        }
      )

    :ok = send_and_wait(session, "m1", "go")
    over_budget(session)
    assert Enum.count(types(context), &(&1 == :run_finished)) > 1
    assert asked(context) == 7
  end

  test "counts on when a build is over", context do
    service = start_supervised!(BuildService)

    # Starts another build whenever one is over.
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      build = %{name: "start_build", args: %{"branch" => "main"}}
      tools = if List.last(messages).role == :user, do: [build], else: []
      {:ok, %{text: "done", tools: tools}}
    end

    session =
      start(context,
        plugins: [{Budget, max: 5}, {Builds, service: {BuildService, service}}, DefaultLoop],
        toolbox: %{"model" => [run: model]}
      )

    :ok = send_and_wait(session, "m1", "go")

    for build <- 1..2 do
      await(fn -> Enum.count(types(context), &(&1 == :input_received)) == build end)
      await_idle(context)
      :ok = BuildService.finish(service, build, "red")
    end

    over_budget(session)
    assert asked(context) == 5
    assert BuildService.builds(service) == [{"main", "red"}, {"main", "red"}, {"main", nil}]
  end
end
