defmodule Shifu.Examples.Dungeon.PuzzleTest do
  use ExUnit.Case, async: true

  alias Shifu.Examples.Dungeon.Puzzle

  test "whatever the seed, the clues leave one solution" do
    for kind <- [:levers, :doors, :lock], seed <- 1..100 do
      puzzle = Puzzle.new(kind, seed)
      assert Puzzle.fitting(puzzle) == [puzzle.solution], "#{kind}, seed #{seed}"
      assert Puzzle.check(puzzle, puzzle.solution) == :right
    end
  end

  test "one inscription on the doors is true, and two are not" do
    for seed <- 1..100 do
      %{clues: clues, solution: [safe]} = Puzzle.new(:doors, seed)

      assert Enum.count(clues, fn
               {:safe, door} -> door == safe
               {:not_safe, door} -> door != safe
             end) == 1
    end
  end

  test "there are not more clues than fit on a page" do
    for seed <- 1..100 do
      assert length(Puzzle.new(:levers, seed).clues) in 2..6
      assert length(Puzzle.new(:lock, seed).clues) in 2..6
    end
  end

  test "a seed stands for one puzzle, and others for others" do
    for kind <- [:levers, :doors, :dial, :lock] do
      assert Puzzle.new(kind, 1) == Puzzle.new(kind, 1)
      assert 1..20 |> Enum.uniq_by(&Puzzle.new(kind, &1)) |> length() > 5
    end
  end

  test "the numbers of the dial follow a rule" do
    for seed <- 1..100 do
      %{clues: clues, solution: [next]} = Puzzle.new(:dial, seed)
      [a, b, c, d, e] = clues
      f = String.to_integer(next)
      steps = [b - a, c - b, d - c, e - d, f - e]
      grows = Enum.zip_with(steps, tl(steps), &(&2 - &1))

      doubles? = for {step, next} <- Enum.zip(steps, tl(steps)), uniq: true, do: next == 2 * step

      assert match?([_same], Enum.uniq(grows)) or doubles? == [true] or
               {c, d, e, f} == {a + b, b + c, c + d, d + e}
    end
  end

  test "the same numbers on the dial always go on with the same one" do
    puzzles = for seed <- 1..1000, do: Puzzle.new(:dial, seed)

    for {clues, solutions} <- Enum.group_by(puzzles, & &1.clues, & &1.solution),
        do: assert(length(Enum.uniq(solutions)) == 1, inspect(clues))
  end

  test "a wrong answer says what is right about it" do
    levers = %{kind: :levers, clues: [], solution: ["red", "blue", "green", "yellow"]}
    assert Puzzle.check(levers, [" Red", "blue", "yellow", "green"]) == {:wrong, {:places, 2}}

    lock = %{kind: :lock, clues: [], solution: ["1", "2", "3"]}
    assert Puzzle.check(lock, ["1", "3", "5"]) == {:wrong, {:digits, 1, 1}}
    assert Puzzle.check(lock, ["4", "5", "6"]) == {:wrong, {:digits, 0, 0}}

    dial = %{kind: :dial, clues: [], solution: ["20"]}
    assert Puzzle.check(dial, ["9"]) == {:wrong, :too_low}
    assert Puzzle.check(dial, ["100"]) == {:wrong, :too_high}

    doors = %{kind: :doors, clues: [], solution: ["left"]}
    assert Puzzle.check(doors, ["right"]) == {:wrong, nil}
  end

  test "what can't be an answer is no wrong one" do
    for {kind, answer} <- [
          levers: ["red", "blue"],
          levers: ["red", "red", "green", "yellow"],
          doors: ["top"],
          doors: [],
          dial: ["many"],
          dial: ["1", "2"],
          lock: ["1", "2", "9"],
          lock: ["1", "2"]
        ],
        do: assert(Puzzle.check(Puzzle.new(kind, 1), answer) == :invalid)
  end
end
