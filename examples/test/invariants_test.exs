defmodule Shifu.InvariantsTest do
  use ExUnit.Case, async: true

  import Shifu.Entry

  alias Shifu.Plugins.DefaultLoop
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

  defp run(kind \\ :model), do: run_started(kind, true)
  defp done(run, status \\ :completed), do: run_finished({"main", run}, status)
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

  test "nothing is wrong with Runs that end by themselves, or by a stop" do
    assert check([
             run(),
             input(),
             ask(),
             answer(3, ["search"]),
             tool("search", 4),
             ok(5),
             done(1),
             run(),
             ask(),
             answer(9),
             done(8)
           ]) == []

    assert check([
             run(),
             input(),
             ask(),
             stop(:run),
             input("m2"),
             cancelled(3),
             done(1, :cancelled),
             run(),
             ask(),
             answer(9),
             done(8)
           ]) == []

    # Without a Run there is nothing to stop, and what is stopped twice is stopped.
    stopped = [stop(:run), run(), input(), stop(:run), stop(:run), done(2, :cancelled)]
    assert check(stopped) == []
  end

  test "of the start and the end of Runs" do
    assert "a Run starts in another one (2)" in check([run(), run()])
    assert "a Run ends that isn't open (1)" in check([done(1)])
    assert "a Run ends that isn't open (3)" in check([run(), done(1), done(1)])
    assert "a Run ends that isn't open (2)" in check([run(), done(5)])
    assert "a call without a Run (1)" in check([tool("a", 9)])
    refute "a call without a Run (2)" in check([run(), tool("a", 9)])

    problem = "a Run is stopped and not cancelled, or the other way round"
    assert "#{problem} (3)" in check([run(), stop(:run), done(1)])
    assert "#{problem} (2)" in check([run(), done(1, :cancelled)])
  end

  test "of the kernel" do
    assert "a call has two outcomes (1)" in check([tool("a", 9), ok(1), ok(1)])

    moves = [call_deferred({"main", 1}), call_deferred({"main", 1})]
    assert "a call is moved twice (1)" in check([tool("a", 9)] ++ moves)
    assert "a Run ends before its calls (3)" in check([run(), tool("a", 9), done(1)])

    background = call_requested("a", %{}, source: {{"main", 9}, 1}, background: true)
    problem = "a call for the background is in the foreground (1)"
    assert problem in check([background, ok(1)])
    refute problem in check([background, call_deferred({"main", 1}), ok(1)])
    refute problem in check([background, call_finished({"main", 1}, :denied, :no)])

    assert "a call starts in a Run that is being stopped (3)" in check([
             run(),
             stop(:run),
             ask()
           ])

    entries = [%{input() | line: "main", number: 2}]
    played = %{entries: entries, status: @rest, runs: %{}}
    result = Invariants.check(played, [])
    assert "a position is missing (0)" in result
  end

  test "a call can move between Runs more than once" do
    call = call_requested("deploy", %{}, source: {:app, "c1"}, background: true)
    deferred = call_deferred({"main", 2})
    awaited = call_awaited({"main", 2})
    tape = [run(:call), call, deferred, done(1), run(:call), awaited]

    assert check(Enum.concat(tape, [deferred, done(5), ok(2)])) == []
    assert check(Enum.concat(tape, [ok(2), done(5)])) == []
    assert "a Run ends before its calls (7)" in check(Enum.concat(tape, [done(5)]))
    assert "a call is moved twice (2)" in check(Enum.concat(tape, [awaited, ok(2), done(5)]))
  end

  test "of forks" do
    own = fn entries ->
      for {entry, number} <- Enum.with_index(entries, 1),
          do: put_position(entry, {"2", number}, DateTime.utc_now())
    end

    call = {"main", 2}
    reported = fork_reported("2", :ok, nil, calls: [call])
    closed = fork_closed(:closed)

    assert Invariants.forks(own.([fork_started({"main", 1}), reported, closed])) == []

    assert ["the fork 2 answers a call twice"] =
             Invariants.forks(own.([reported, reported]))

    assert ["something comes after the fork 2 was closed"] =
             Invariants.forks(own.([closed, closed]))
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
    asked = [run(), input(), ask()]
    assert "two model requests at once (4)" in check(Enum.concat(asked, [ask()]))

    assert "a Run asks the model too often (1)" in check(
             Enum.concat(asked, [answer(3), input("m2"), ask()])
           )

    assert "a Run asks the model too often (1)" in check([run(:call), input(), ask()])
    assert "the model is asked with nothing new (2)" in check([run(), ask()])

    assert "a request in the background (3)" in check(
             Enum.concat(asked, [call_deferred({"main", 3})])
           )

    failed = Enum.concat(asked, [failed(3)])
    assert check(Enum.concat(failed, [done(1, :failed)])) == []
    assert "a Run goes on after a failure (3)" in check(Enum.concat(failed, [done(1)]))

    kept = [run(), input(), ask(), stop(:run), answer(3), done(1, :cancelled)]
    assert check(kept) == []

    tools = Enum.concat(asked, [answer(3, ["a"])])

    assert "a tool starts twice ({4, 1})" in check(
             Enum.concat(tools, [tool("a", 4), tool("a", 4)])
           )

    late = [stop(:run), done(1, :cancelled), run(), tool("a", 4)]
    assert "a tool starts after a stop (8)" in check(tools ++ late)

    assert "a tool starts in another Run (7)" in check(
             Enum.concat(tools, [done(1), run(), tool("a", 4)])
           )
  end

  test "of what the model has yet to see" do
    unseen = "the model is asked with nothing new"
    asked = [run(), input(), ask()]

    # A Run that didn't get an answer takes along what it was about, but nothing newer.
    for {status, over} <- [failed: [failed(3)], cancelled: [stop(:run), cancelled(3)]] do
      tape = asked ++ over ++ [done(1, status), run(), ask()]
      last = length(tape)
      assert "#{unseen} (#{last})" in check(tape)

      newer = asked ++ [input("m2") | over] ++ [done(1, status), run(), ask()]
      refute "#{unseen} (#{last + 1})" in check(newer)
    end

    stopped = [run(), input(), stop(:run), done(1, :cancelled), run(), ask()]
    assert "#{unseen} (6)" in check(stopped)
    refute "#{unseen} (6)" in check([run(:call) | tl(stopped)])

    # The application may have it asked again after a failure, and only then.
    again = [DefaultLoop.retry_model(), run(), ask()]
    refute "#{unseen} (8)" in check(asked ++ [failed(3), done(1, :failed)] ++ again)
    assert "#{unseen} (8)" in check(asked ++ [answer(3), done(1)] ++ again)

    # Nor is a result if a stop came since, or if the application has started the call.
    call = fn opts -> call_requested("search", %{}, [source: {:app, "c1"}] ++ opts) end
    ended = &[run(:call), call.(&1), ok(2), done(1)]
    assert "#{unseen} (6)" in check(ended.([]) ++ [run(), ask()])
    refute "#{unseen} (6)" in check(ended.(wake: true) ++ [run(), ask()])
    assert "#{unseen} (7)" in check(ended.(wake: true) ++ [stop(:run), run(), ask()])

    alone = asked ++ [stop({"main", 3}), cancelled(3), done(1), run(), ask()]
    assert "#{unseen} (8)" in check(alone)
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
    status = [held: [1], calls: %{{"main", 1} => 1}, broken: [1], run: %{id: 1}]
    result = check([input()], [], status: status)
    assert "a call is held for ever (2)" in result
    assert "a call never ends (2)" in result
    assert "a plugin breaks (2)" in result
    assert "the Run never ends (2)" in result
    assert "the model never sees something (2)" in result
  end

  test "of lint and approval" do
    edit = [run(), input(), ask(), answer(3, ["edit_file", "deploy"])]
    edit = edit ++ [tool("edit_file", 4), ok(5)]
    deploy = tool("deploy", 4, 2)
    lint = call_requested("lint", %{}, source: AutoLint)
    plugins = [Approval, AutoLint]

    result = check(edit ++ [deploy, tool("edit_file", 4, 3), done(1)], plugins)
    assert "a change is deployed without a lint (7)" in result
    assert "nobody approved a deploy (7)" in result
    assert "a file changes while it is deployed (8)" in result

    assert "a lint starts while something else runs (8)" in check(edit ++ [ask(), lint], plugins)
    assert "a change is never linted (7)" in check(Enum.concat(edit, [done(1)]), plugins)

    fine = [
      decision("approved", {{"main", 4}, 2}),
      lint,
      call_finished({"main", 8}, :ok, []),
      deploy
    ]

    assert check(edit ++ fine, plugins) -- check(edit ++ fine) == []

    denied = [
      decision("approved", {{"main", 4}, 2}),
      decision("denied", {{"main", 4}, 2}),
      deploy
    ]

    assert "nobody approved a deploy (9)" in check(edit ++ denied, plugins)
  end

  test "of tests in the background" do
    edit = [run(), input(), ask(), answer(3, ["edit_file"]), tool("edit_file", 4)]
    tests = call_requested("run_tests", %{}, source: BackgroundTests)
    plugins = [BackgroundTests]

    result = check(edit ++ [tests, tests, stop({"main", 5}, nil)], plugins)
    assert "tests start during a change (6)" in result
    assert "tests run twice at the same time (7)" in result
    assert "a plugin stops a call of others (8)" in result
    assert "tests never end (6)" in result

    stopped = [ok(5), tests, stop(:run), cancelled(7), done(1, :cancelled)]
    again = [run(), input("m2"), ask(), answer(13), done(11)]
    assert "a change is never tested (15)" in check(edit ++ stopped ++ again, plugins)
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

    stopped = asked ++ [stop(:run), done(1, :cancelled), run(), input("m2"), backup]
    assert "a backup nobody needs (8)" in check(stopped, plugins)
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
      assert "an answer is never posted (3)" in posted([done(1)])
      refute "an answer is never posted (3)" in posted([stop(:run)])
      refute "an answer is never posted (3)" in posted([post("answer 2")])
    end

    test "none after a stop" do
      assert "an answer is posted after a stop (3)" in posted([stop(:run), post("answer 2")])
    end

    test "none that came after a stop" do
      late = [run(), input(), ask(), stop(:run), answer(3), done(1, :cancelled)]
      result = check(Enum.concat(late, [post("answer 3")]), [SlackBridge])
      assert "an answer that came after a stop is posted (7)" in result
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
