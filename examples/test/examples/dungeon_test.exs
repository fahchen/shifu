defmodule Shifu.Examples.DungeonTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Examples.Dungeon
  alias Shifu.Plugins.DefaultLoop

  # A model that calls `attempt` with what the user says, one after the other, and then says
  # "done".
  defp open_session(context, hero) do
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      {results, [%{content: attempts} | _older]} =
        messages |> Enum.reverse() |> Enum.split_while(&(&1.role != :user))

      case Enum.at(attempts, Enum.count(results, &(&1.role == :tool))) do
        nil -> {:ok, %{text: "done", tools: []}}
        args -> {:ok, %{text: nil, tools: [%{name: "attempt", args: args}]}}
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
  defp hero(roll), do: Dungeon.new(seed_of(roll))

  defp args(difficulty, more \\ %{}),
    do: Map.merge(%{"difficulty" => difficulty, "damage" => 3}, more)

  test "a roll that is high enough leads to the next room, and may find something", context do
    session = open_session(context, hero(10))

    assert {%{hp: 10, room: 2, bag: ["torch", "rope", "key"]},
            [{:ok, "Rolled 10, needed 10" <> _rest}]} =
             turn(context, session, "t1", [args(10, %{"find" => "key"})])
  end

  test "one that is too low costs health, and finds nothing", context do
    session = open_session(context, hero(10))

    assert {%{hp: 7, room: 1, bag: ["torch", "rope"]}, [{:ok, _text}]} =
             turn(context, session, "t1", [args(11, %{"find" => "key"})])
  end

  test "an item is used up and helps, if the player has it", context do
    session = open_session(context, hero(10))

    assert {%{room: 2, bag: ["torch"]}, [{:error, no_sword}, {:ok, _text}]} =
             turn(context, session, "t1", [
               args(14, %{"use" => "sword"}),
               args(14, %{"use" => "rope"})
             ])

    assert no_sword =~ "there is no sword in the bag"
  end

  test "the model gets one attempt for each turn of the player", context do
    session = open_session(context, hero(20))

    assert {%{room: 2}, [{:ok, _text}, {:error, refused}]} =
             turn(context, session, "t1", [args(2), args(2)])

    assert refused =~ "the player has to say what to do next"

    :ok = Shifu.assign(session, :hero, hero(20))
    assert {%{room: 2}, [{:ok, _text}]} = turn(context, session, "t2", [args(2)])
  end

  test "health doesn't go below 0, and nothing is attempted after the end", context do
    session = open_session(context, %{hero(1) | hp: 2})

    assert {%{hp: 0} = dead, [{:ok, text}]} = turn(context, session, "t1", [args(20)])
    assert text =~ "The player is dead"
    assert Dungeon.result(dead) == :dead

    assert {^dead, [{:error, over}]} = turn(context, session, "t2", [args(2)])
    assert over =~ "the game is over"
  end

  test "who gets out of the last room wins", context do
    session = open_session(context, %{hero(20) | room: 5})

    assert Dungeon.result(hero(20)) == :open
    assert {won, [{:ok, text}]} = turn(context, session, "t1", [args(20)])
    assert text =~ "has won"
    assert Dungeon.result(won) == :won
    assert Dungeon.show(won) =~ "room 5 of 5"
  end

  test "after a rewind the same number is rolled again", context do
    session = open_session(context, hero(10))
    position = Shifu.status(session).position
    {%{hp: 7} = failed, [{:ok, "Rolled 10," <> _rest}]} = turn(context, session, "t1", [args(11)])

    :ok = Shifu.rewind(session, "r1", position)
    await(fn -> Shifu.status(session).behind == 0 end)
    assert Shifu.status(session).assigns.hero == hero(10)

    assert {%{hp: 10, room: 2, seed: seed}, [{:ok, "Rolled 10," <> _rest}]} =
             turn(context, session, "t2", [args(9)])

    assert seed == failed.seed
    assert seed != hero(10).seed
  end

  test "the hero survives a crash of the Session", context do
    session = open_session(context, hero(10))
    {hero, _answers} = turn(context, session, "t1", [args(11, %{"use" => "rope"})])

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
