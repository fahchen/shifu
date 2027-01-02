defmodule Shifu.Examples.DungeonTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Examples.Dungeon
  alias Shifu.Plugins.DefaultLoop

  # A model that calls the tools that the user says, one after the other, and then says "done".
  defp open_session(context, hero) do
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      {results, [%{content: calls} | _older]} =
        messages |> Enum.reverse() |> Enum.split_while(&(&1.role != :user))

      case Enum.at(calls, Enum.count(results, &(&1.role == :tool))) do
        nil -> {:ok, %{text: "done", tools: []}}
        {tool, args} -> {:ok, %{text: nil, tools: [%{name: tool, args: args}]}}
      end
    end

    session = start(context, plugins: [Dungeon, DefaultLoop], toolbox: %{"model" => [run: model]})
    :ok = Shifu.assign(session, :hero, hero)
    session
  end

  # Returns the hero and what the tool has answered in this turn.
  defp turn(context, session, id, attempts) do
    :ok = send_and_wait(session, id, attempts)
    :ok = await_idle(context)
    %{hero: hero, messages: messages} = Shifu.status(session).assigns
    answers = messages |> Enum.reverse() |> Enum.take_while(&(&1.role != :user))
    {hero, for(%{role: :tool, content: content} <- Enum.reverse(answers), do: content)}
  end

  defp seed_of(roll), do: Enum.find(1..10_000, &match?({^roll, _next}, Dungeon.roll(&1)))

  # In the first fight, against a guard that attacks.
  defp fighter(roll) do
    hero = roll |> seed_of() |> Dungeon.new() |> Dungeon.enter(2)
    %{hero | guard: 3, move: :charge}
  end

  # Dodging is right against that. A clever plan needs 6 then, and 11 if it does anything else.
  defp attempt(approach, plan, more \\ %{}),
    do: {"attempt", Map.merge(more, %{"approach" => approach, "plan" => plan})}

  defp answer(answer), do: {"answer", %{"answer" => answer}}

  @wrong_levers ["red", "blue", "green", "yellow"]

  # At the entrance, with a puzzle that has another solution than the one above.
  defp thinker do
    hero = Dungeon.new(1)
    assert hero.puzzle.kind == :levers
    assert hero.puzzle.solution != @wrong_levers
    hero
  end

  test "the right answer to a puzzle leads to the guard of the next room", context do
    hero = %{thinker() | hp: 5}
    session = open_session(context, hero)

    assert {%{hp: 7, room: 2, guard: 3, puzzle: nil, move: move}, [{:ok, text}]} =
             turn(context, session, "t1", [answer(hero.puzzle.solution)])

    assert move in [:charge, :shield, :open]
    assert text =~ "the way is open"
    assert text =~ "the flooded hall"
  end

  test "a wrong answer costs health, and the puzzle stays", context do
    %{puzzle: puzzle} = hero = thinker()
    session = open_session(context, hero)

    assert {%{hp: 9, room: 1, puzzle: ^puzzle}, [{:ok, text}]} =
             turn(context, session, "t1", [answer(@wrong_levers)])

    assert text =~ "wrong, 1 health lost. In the right place:"
    assert %{right?: false, lost: 1} = Shifu.status(session).assigns.outcome
  end

  test "from the fifth room on a wrong answer costs more", context do
    session = open_session(context, Dungeon.enter(Dungeon.new(1), 3))

    [wrong | _others] =
      ["left", "middle", "right"] -- Dungeon.enter(Dungeon.new(1), 3).puzzle.solution

    assert {%{hp: 9}, [{:ok, _text}]} = turn(context, session, "t1", [answer([wrong])])

    :ok = Shifu.assign(session, :hero, Dungeon.enter(Dungeon.new(1), 5))
    assert {%{hp: 8}, [{:ok, _text}]} = turn(context, session, "t2", [answer(["0"])])
  end

  test "the model never gets to see the solution", context do
    hero = Dungeon.enter(Dungeon.new(1), 7)
    session = open_session(context, hero)
    wrong = Enum.find([["1", "2", "3"], ["4", "5", "6"]], &(&1 != hero.puzzle.solution))
    {%{hp: 8}, [{:ok, text}]} = turn(context, session, "t1", [answer(wrong)])

    assert text =~ "Three different digits"
    refute text =~ Enum.join(hero.puzzle.solution)
    refute text =~ Enum.join(hero.puzzle.solution, " ")
  end

  test "an incomplete answer costs nothing", context do
    hero = thinker()
    session = open_session(context, hero)

    assert {^hero, [{:error, refused}]} = turn(context, session, "t1", [answer(["red"])])
    assert refused =~ "that can't be an answer"
  end

  test "a puzzle can't be fought, and a guard has no answer", context do
    hero = thinker()
    session = open_session(context, hero)

    assert {^hero, [{:error, no_guard}]} =
             turn(context, session, "t1", [attempt("strike", "clever")])

    assert no_guard =~ "there is no guard here"

    fighter = fighter(20)
    :ok = Shifu.assign(session, :hero, fighter)
    assert {^fighter, [{:error, no_puzzle}]} = turn(context, session, "t2", [answer(["red"])])
    assert no_puzzle =~ "there is no puzzle here"
  end

  test "what is right against the move of the guard counts twice, anything else once", context do
    session = open_session(context, fighter(11))

    assert {%{guard: 1, hp: 10, move: move}, [{:ok, _text}]} =
             turn(context, session, "t1", [attempt("dodge", "clever")])

    assert move in [:shield, :open]

    :ok = Shifu.assign(session, :hero, fighter(11))

    assert {%{guard: 2, hp: 10}, [{:ok, _text}]} =
             turn(context, session, "t2", [attempt("strike", "clever")])
  end

  test "each move has its own answer", context do
    session = open_session(context, fighter(20))

    for {move, right} <- [charge: "dodge", shield: "trick", open: "strike"],
        approach <- ["dodge", "trick", "strike"] do
      :ok = Shifu.assign(session, :hero, %{fighter(20) | move: move})
      {hero, _answers} = turn(context, session, {move, approach}, [attempt(approach, "fair")])
      assert hero.guard == if(approach == right, do: 1, else: 2), "#{approach} against #{move}"
    end
  end

  test "a roll that is too low costs health, finds nothing, and the guard moves on", context do
    session = open_session(context, fighter(10))

    assert {%{hp: 9, room: 2, guard: 3, move: move, bag: ["torch", "rope"]}, [{:ok, text}]} =
             turn(context, session, "t1", [attempt("strike", "clever", %{"find" => "key"})])

    assert text =~ "rolled 10, needed 11: failure, 1 health lost"
    assert move in [:shield, :open]
  end

  test "a beaten guard lets the player rest, and go on to a puzzle", context do
    session = open_session(context, %{fighter(20) | guard: 1, hp: 5})

    assert {%{hp: 7, room: 3, guard: 0, move: nil, puzzle: %{kind: :doors}}, [{:ok, _text}]} =
             turn(context, session, "t1", [attempt("strike", "fair")])
  end

  test "it gets harder the deeper the player is, but is never impossible" do
    assert Dungeon.odds("clever", true, 2) == {6, 1}
    assert Dungeon.odds("clever", false, 2) == {11, 1}
    assert Dungeon.odds("fair", true, 4) == {10, 2}
    assert Dungeon.odds("fair", true, 6) == {11, 3}
    assert Dungeon.odds("reckless", false, 8) == {20, 4}
  end

  test "only a high roll finds something, whatever the model says", context do
    session = open_session(context, fighter(17))

    assert {%{guard: 2, bag: ["torch", "rope"]}, [{:ok, _text}]} =
             turn(context, session, "t1", [attempt("strike", "fair", %{"find" => "key"})])
  end

  test "what is found goes into the bag, unless that is full", context do
    session = open_session(context, fighter(20))
    strike = attempt("strike", "fair", %{"find" => "key"})
    assert {%{bag: ["torch", "rope", "key"]}, _answers} = turn(context, session, "t1", [strike])

    bag = ["a", "b", "c", "d"]
    :ok = Shifu.assign(session, :hero, %{fighter(20) | bag: bag})
    assert {%{bag: ^bag}, [{:ok, _text}]} = turn(context, session, "t2", [strike])
  end

  test "an item is used up and helps, if the player has it", context do
    session = open_session(context, fighter(7))

    assert {%{guard: 2, bag: ["torch"]}, [{:error, no_sword}, {:ok, _text}]} =
             turn(context, session, "t1", [
               attempt("strike", "clever", %{"use" => "sword"}),
               attempt("strike", "clever", %{"use" => "rope"})
             ])

    assert no_sword =~ "there is no sword in the bag"
  end

  test "the model gets one try for each turn of the player", context do
    hero = thinker()
    session = open_session(context, hero)

    assert {%{room: 2, guard: 3}, [{:ok, _text}, {:error, refused}]} =
             turn(context, session, "t1", [
               answer(hero.puzzle.solution),
               attempt("strike", "fair")
             ])

    assert refused =~ "the player has to say what to do next"

    :ok = Shifu.assign(session, :hero, fighter(20))

    assert {%{guard: 2}, [{:ok, _text}]} =
             turn(context, session, "t2", [attempt("strike", "fair")])
  end

  test "health doesn't go below 0, and nothing is tried after the end", context do
    session = open_session(context, %{fighter(1) | hp: 1})

    assert {%{hp: 0} = dead, [{:ok, text}]} =
             turn(context, session, "t1", [attempt("strike", "fair")])

    assert text =~ "1 health lost"
    assert text =~ "The player is dead"
    assert Dungeon.result(dead) == :dead

    assert {^dead, [{:error, over}]} =
             turn(context, session, "t2", [attempt("strike", "fair")])

    assert over =~ "the game is over"
  end

  test "who beats the last guard wins", context do
    hero = %{Dungeon.enter(fighter(20), 8) | guard: 2, move: :open}
    session = open_session(context, hero)

    assert Dungeon.result(hero) == :open

    assert {won, [{:ok, text}]} =
             turn(context, session, "t1", [attempt("strike", "fair")])

    assert text =~ "has won"
    assert Dungeon.result(won) == :won
  end

  test "after a rewind the same number is rolled again", context do
    session = open_session(context, fighter(10))
    position = Shifu.status(session).position

    {%{hp: 9} = failed, [{:ok, text}]} =
      turn(context, session, "t1", [attempt("strike", "clever")])

    assert text =~ "rolled 10,"

    :ok = Shifu.rewind(session, "r1", position)
    await(fn -> Shifu.status(session).behind == 0 end)
    assert Shifu.status(session).assigns.hero == fighter(10)

    assert {%{hp: 10, guard: 1, seed: seed}, [{:ok, text}]} =
             turn(context, session, "t2", [attempt("dodge", "clever")])

    assert text =~ "rolled 10,"
    assert seed == failed.seed
    assert seed != fighter(10).seed
  end

  test "the hero survives a crash of the Session", context do
    session = open_session(context, fighter(10))

    {hero, _answers} =
      turn(context, session, "t1", [attempt("dodge", "fair", %{"use" => "rope"})])

    :ok = crash(context)
    assert Shifu.status(session).assigns.hero == hero
  end

  test "a picture is cut and filled up to the size of the canvas, which the model knows",
       context do
    model = fn _args, %{session: %{assigns: %{messages: messages}, tools: tools}} ->
      case List.last(messages) do
        %{role: :user, content: rows} ->
          {:ok, %{text: nil, tools: [%{name: "draw", args: %{"rows" => rows}}]}}

        %{role: :tool} ->
          {:ok, %{text: tools["draw"].description, tools: []}}
      end
    end

    session =
      start(context,
        plugins: [{Dungeon, width: 4, height: 3}, DefaultLoop],
        toolbox: %{"model" => [run: model]}
      )

    draw = fn id, rows ->
      :ok = send_and_wait(session, id, rows)
      :ok = await_idle(context)
      Shifu.status(session).assigns
    end

    assert %{scene: ["/--\\", "|@  ", "    "], conclusion: told} =
             draw.("t1", ["/--\\--", "|@"])

    assert told =~ "4 pixels wide and 3 high"
    assert %{scene: ["?[2J", "a?b ", "1   "]} = draw.("t2", ["\e[2J", "a墙b", "1", "2"])
  end
end
