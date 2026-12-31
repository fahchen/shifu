defmodule Shifu.InvariantsTest do
  use ExUnit.Case, async: true

  import Shifu.Entry

  alias Shifu.DefaultLoop
  alias Shifu.Examples.Approval
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Backup
  alias Shifu.Examples.Budget
  alias Shifu.Examples.Guard
  alias Shifu.Examples.Redactor
  alias Shifu.Examples.SlackBridge
  alias Shifu.Invariants

  @rest %{held: [], calls: %{}, broken: [], run: nil}

  defp check(entries, plugins \\ [], opts \\ []) do
    entries =
      for {entry, number} <- Enum.with_index(entries, 1),
          do: %{entry | line: "main", number: number}

    status = Map.merge(@rest, Map.new(opts[:status] || []))

    Invariants.check(%{entries: entries, status: status, runs: opts[:runs] || %{}}, plugins)
  end

  defp input(id \\ "m1"), do: input_received(id, "go")
  defp ask, do: call_requested("model", %{}, source: DefaultLoop)

  # All is on the main line, so these take the number of a call or an answer there.
  defp ok(id), do: call_finished({"main", id}, :ok, :done)
  defp failed(id), do: call_finished({"main", id}, :error, :broken)
  defp not_posted(id), do: call_finished({"main", id}, :error, {:not_posted, :offline})
  defp cancelled(id), do: call_finished({"main", id}, :cancelled, nil)

  defp tool(name, answer, index \\ 1),
    do: call_requested(name, %{}, source: {{"main", answer}, index})

  defp done, do: run_finished(:done)
  defp stop(target, id \\ "s1"), do: stop_requested(target, id)

  defp answer(id, tools \\ []),
    do:
      call_finished({"main", id}, :ok, %{
        text: "answer #{id}",
        tools: Enum.map(tools, &%{name: &1, args: %{}})
      })

  defp decision(name, source),
    do: put_in(custom_recorded(name, %{source: source, args: %{}}).data.by, :app)

  defp post(text),
    do: call_requested("slack_post", %{"text" => text}, source: SlackBridge, wake: false)

  test "nothing is wrong with a Run that ends by itself, or by a stop" do
    assert check([
             input(),
             ask(),
             answer(2, ["search"]),
             tool("search", 3),
             ok(4),
             ask(),
             answer(6),
             done()
           ]) == []

    assert check([
             input(),
             ask(),
             stop(:run),
             input("m2"),
             cancelled(2),
             run_finished(:stopped),
             ask(),
             answer(7),
             done()
           ]) == []

    # Without a Run there is nothing to stop, and what is stopped twice is stopped.
    assert check([stop(:run), input(), stop(:run), stop(:run), run_finished(:stopped)]) == []
  end

  test "of the kernel" do
    assert "a call has two outcomes (1)" in check([tool("a", 9), ok(1), ok(1)])

    moves = [call_deferred({"main", 1}), call_deferred({"main", 1})]
    assert "a call is moved twice (1)" in check([tool("a", 9)] ++ moves)
    assert "a Run ends before its calls (2)" in check([tool("a", 9), done()])

    background = call_requested("a", %{}, source: {{"main", 9}, 1}, background: true)
    problem = "a call for the background is in the foreground (1)"
    assert problem in check([background, ok(1)])
    refute problem in check([background, call_deferred({"main", 1}), ok(1)])
    refute problem in check([background, call_finished({"main", 1}, :denied, :no)])

    assert "a call starts in a Run that is being stopped (3)" in check([
             input(),
             stop(:run),
             ask()
           ])

    entries = [%{input() | line: "main", number: 2}]
    played = %{entries: entries, status: @rest, runs: %{}}
    result = Invariants.check(played, [])
    assert "a position is missing (0)" in result
  end

  test "of the tools" do
    entries = [
      tool("deploy", 9),
      ok(1),
      tool("run_tests", 9, 2),
      ok(3),
      tool("a", 9, 3),
      call_finished({"main", 5}, :denied, 1)
    ]

    runs = %{
      {"s", {"main", 1}} => 2,
      {"s", {"main", 5}} => 1,
      {:unanswered, [{{"main", 3}, 1}]} => 1
    }

    result = check(entries, [], runs: runs)
    assert "deploy runs again (1)" in result
    assert "a runs again (5)" in result
    assert "tests are in the foreground (3)" in result
    assert "the model is asked without the results of its tools ([{3, 1}])" in result
  end

  test "of what a tool did" do
    entries = [tool("deploy", 9), ok(1), tool("deploy", 9, 2), not_posted(3)]
    entries = entries ++ [tool("deploy", 9, 3), failed(5)]
    lies = check(entries, [], runs: %{{:done, {"main", 3}} => 1, {:done, {"main", 5}} => 1})
    assert "the Tape says what isn't true (1)" in lies
    assert "the Tape says what isn't true (3)" in lies
    refute "the Tape says what isn't true (5)" in lies
  end

  test "of tools that keep failing" do
    fails = for round <- 1..3, entry <- [tool("a", 9, round), failed(2 * round - 1)], do: entry
    denied = [tool("a", 9, 4), call_finished({"main", 7}, :denied, {:keeps_failing, 3})]
    assert "a tool keeps failing (7)" in check(Enum.concat(fails, [tool("a", 9, 4)]))
    refute "a tool keeps failing (8)" in check(fails ++ [input(), tool("a", 9, 4)])
    refute "a tool is denied too early (7)" in check(fails ++ denied)
    early = [tool("a", 9), call_finished({"main", 1}, :denied, {:keeps_failing, 3})]
    assert "a tool is denied too early (1)" in check(early)
  end

  test "of the loop" do
    assert "two model requests at once (3)" in check([input(), ask(), ask()])
    assert "the model is asked with nothing new (1)" in check([ask()])
    assert "a request in the background (1)" in check([ask(), call_deferred({"main", 1})])
    assert "a Run ends with news for the model (2)" in check([input(), done()])

    fails = [input(), ask(), failed(2)]
    assert check(fails, [], status: [run: %{}]) == []
    assert "the model is asked after a failure (4)" in check(Enum.concat(fails, [ask()]))
    again = [DefaultLoop.retry_model(), ask()]
    refute "the model is asked after a failure (5)" in check(Enum.concat(fails, again))

    kept = [input(), ask(), stop(:run), answer(2), run_finished(:stopped)]
    assert check(kept) == []

    asked = [input(), ask(), answer(2, ["a"])]
    assert "a tool starts twice ({3, 1})" in check(asked ++ [tool("a", 3), tool("a", 3)])

    stopped = [stop(:run), run_finished(:stopped), tool("a", 3)]
    assert "a tool starts after a stop (6)" in check(asked ++ stopped)
  end

  test "of a budget of two" do
    failing = fn ids -> Enum.flat_map(ids, &[ask(), failed(&1)]) end
    reset = put_in(custom_recorded("budget_reset", nil).data.by, :app)
    used = [input() | failing.([2, 4])]

    assert "a request too many (6)" in check(Enum.concat(used, [ask()]), [Budget])
    assert "a request too many (7)" in check(used ++ [input("m2"), ask()], [Budget])
    refute "a request too many (6)" in check(Enum.concat(used, [ask()]))
    refute "a request too many (7)" in check(used ++ [reset, ask()], [Budget])

    pretended = put_in(reset.data.by, SomePlugin)
    assert "a request too many (7)" in check(used ++ [pretended, ask()], [Budget])

    denied =
      [input() | failing.([2])] ++ [ask(), call_finished({"main", 4}, :denied, "no"), ask()]

    refute "a request too many (6)" in check(denied, [Budget])
  end

  test "of a Session at rest" do
    status = [held: [1], calls: %{{"main", 1} => 1}, broken: [1], run: %{}]
    result = check([input()], [], status: status)
    assert "a call is held for ever (2)" in result
    assert "a call never ends (2)" in result
    assert "a plugin breaks (2)" in result
    assert "the Run never ends (2)" in result
    assert "the model never sees something (2)" in result
  end

  test "of lint and approval" do
    edit = [input(), ask(), answer(2, ["edit_file", "deploy"]), tool("edit_file", 3), ok(4)]
    deploy = tool("deploy", 3, 2)
    lint = call_requested("lint", %{}, source: AutoLint)
    plugins = [Approval, AutoLint]

    result = check(edit ++ [deploy, tool("edit_file", 3, 3), done()], plugins)
    assert "a change is deployed without a lint (6)" in result
    assert "nobody approved a deploy (6)" in result
    assert "a file changes while it is deployed (7)" in result

    assert "a lint starts while something else runs (7)" in check(edit ++ [ask(), lint], plugins)
    assert "a change is never linted (6)" in check(Enum.concat(edit, [done()]), plugins)

    fine = [
      decision("approved", {{"main", 3}, 2}),
      lint,
      call_finished({"main", 7}, :ok, []),
      deploy
    ]

    assert check(edit ++ fine, plugins) -- check(edit ++ fine) == []

    denied = [
      decision("approved", {{"main", 3}, 2}),
      decision("denied", {{"main", 3}, 2}),
      deploy
    ]

    assert "nobody approved a deploy (8)" in check(edit ++ denied, plugins)
  end

  test "of tests in the background" do
    edit = [input(), ask(), answer(2, ["edit_file"]), tool("edit_file", 3)]
    tests = call_requested("run_tests", %{}, source: BackgroundTests)
    plugins = [BackgroundTests]

    result = check(edit ++ [tests, tests, stop({"main", 4}, nil)], plugins)
    assert "tests start during a change (5)" in result
    assert "tests run twice at the same time (6)" in result
    assert "a plugin stops a call of others (7)" in result
    assert "tests never end (5)" in result

    stopped = [ok(4), tests, stop(:run), cancelled(6), run_finished(:stopped)]
    again = [input("m2"), ask(), answer(11), done()]
    assert "a change is never tested (13)" in check(edit ++ stopped ++ again, plugins)
  end

  test "of the backup" do
    backup = call_requested("backup", %{}, source: Backup)
    asked = [input(), ask(), answer(2, ["edit_file"])]
    plugins = [Backup]

    result = check([backup | tl(asked)] ++ [tool("edit_file", 3)], plugins)
    assert "a backup nobody needs (1)" in result
    assert "a file changes without a backup (4)" in result

    fine = asked ++ [backup, ok(4), tool("edit_file", 3)]
    assert check(fine, plugins) -- check(fine) == []

    stopped = asked ++ [stop(:run), run_finished(:stopped), input("m2"), backup]
    assert "a backup nobody needs (7)" in check(stopped, plugins)
  end

  test "of secrets" do
    entries = [tool("read", 9), call_finished({"main", 1}, :unknown, "a secret")]
    assert "a secret is on the Tape (1)" in check(entries, [Guard])
    assert "a secret is on the Tape (1)" not in check([tool("read", 9), ok(1)], [Guard])

    assert "a secret is on the Tape (2)" in check([input(), custom_recorded("a", "secret")], [
             Redactor
           ])
  end

  test "of what plugins add" do
    beside = &put_in(custom_recorded("a", nil).data.beside, &1)
    problem = "what a plugin added is in the wrong place"
    call = call_requested("run_tests", %{}, source: {{"main", 9}, 1})

    fine = [
      input(),
      beside.({"main", 1}),
      beside.({"main", 2}),
      beside.({"main", 1}),
      call,
      call_deferred({"main", 5}),
      beside.({"main", 5})
    ]

    refute Enum.any?(check(fine), &(&1 =~ problem))

    assert "#{problem} (1)" in check([beside.({"main", 1})])
    assert "#{problem} (3)" in check([input(), input("m2"), beside.({"main", 1})])

    assert "#{problem} (4)" in check([
             input(),
             input("m2"),
             beside.({"main", 2}),
             beside.({"main", 1})
           ])

    assert "#{problem} (4)" in check([
             call,
             input(),
             call_deferred({"main", 1}),
             beside.({"main", 1})
           ])
  end

  test "of values that are assigned" do
    by = &put_in(assigns_changed(%{n: &1}).data.by, "search")
    after_result = &put_in(by.(1), [Access.key(:data), :beside], &1)
    ran = [input(), call_requested("search", %{}, source: {{"main", 9}, 1})]
    given = [status: [assigns: %{n: 1}], runs: %{{:assigns, {"main", 2}} => 1}]
    problems = fn entries -> Enum.filter(check(entries, [], given), &(&1 =~ ~r/a value|sets/)) end

    assert problems.(ran ++ [ok(2), after_result.({"main", 3})]) == []
    assert problems.(Enum.concat(ran, [cancelled(2)])) == []
    assert problems.(Enum.concat(ran, [ok(2)])) == ["what a tool sets is missing (2)"]

    assert problems.([put_in(by.(2), [Access.key(:data), :by], :app)]) == [
             "a value isn't the last one that was set (:n)"
           ]

    problem = "a value is set by a tool without a result (4)"
    assert problems.(ran ++ [cancelled(2), after_result.({"main", 3})]) == [problem]
  end

  describe "of the answers that are posted:" do
    defp posted(entries), do: check([input(), ask(), answer(2) | entries], [SlackBridge])

    test "each is posted" do
      assert "an answer is never posted (3)" in posted([done()])
      refute "an answer is never posted (3)" in posted([stop(:run)])
      refute "an answer is never posted (3)" in posted([post("answer 2")])
    end

    test "none after a stop" do
      assert "an answer is posted after a stop (3)" in posted([stop(:run), post("answer 2")])
    end

    test "none that came after a stop" do
      late = [input(), ask(), stop(:run), answer(2), run_finished(:stopped)]
      result = check(Enum.concat(late, [post("answer 2")]), [SlackBridge])
      assert "an answer that came after a stop is posted (6)" in result
    end

    test "each once, unless it certainly failed" do
      tries = fn count ->
        Enum.flat_map(1..count, &[post("answer 2"), not_posted(2 * &1 + 2)])
      end

      assert "an answer is tried too often (3)" in posted(tries.(4))
      assert "an answer is given up too early (3)" in posted(tries.(2))
      refute "an answer is given up too early (3)" in posted(tries.(3))
      refute "an answer is given up too early (3)" in posted(Enum.concat(tries.(2), [stop(:run)]))

      twice = [post("answer 2"), ok(4), post("answer 2")]
      assert "an answer may be posted twice (3)" in posted(twice)
      crashed = [post("answer 2"), failed(4), post("answer 2")]
      assert "an answer may be posted twice (3)" in posted(crashed)
    end

    test "one at a time, in order" do
      entries = [input("m2"), ask(), answer(5), post("answer 5"), post("answer 2")]
      result = posted(entries)
      assert "answers are out of order (9)" in result
      assert "two answers are posted at once (8)" in result
    end
  end
end
