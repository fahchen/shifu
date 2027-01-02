defmodule Shifu.Examples.Dungeon.Puzzle do
  @moduledoc """
  The puzzles of `Shifu.Examples.Dungeon`. Each is made from a seed, and has one solution.

    * `:levers` - four levers, to be pulled in the order that the clues allow
    * `:doors` - three doors with inscriptions, of which exactly one is true. One door is safe.
    * `:dial` - five numbers, and the one that comes next
    * `:lock` - three different digits from 1 to 6, and what is right about some wrong ones

  The model gets to see the clues, never the solution. So it can't give it away, nor take a wrong
  answer for a right one.
  """

  @type kind :: :levers | :doors | :dial | :lock
  @type clue :: tuple() | pos_integer()
  @type t :: %{kind: kind(), clues: [clue()], solution: [String.t()]}

  @typedoc "What is right about a wrong answer, if the puzzle tells that."
  @type feedback ::
          {:places, non_neg_integer()}
          | {:digits, non_neg_integer(), non_neg_integer()}
          | :too_low
          | :too_high
          | nil

  @levers ["red", "blue", "green", "yellow"]
  @doors ["left", "middle", "right"]
  @digits Enum.map(1..6, &Integer.to_string/1)
  # From how many wrong codes the next one of the lock is chosen.
  @choice 4

  @spec new(kind(), integer()) :: t()
  def new(kind, seed), do: make(kind, :rand.seed_s(:exsss, seed))

  @doc """
  Whether an answer is right. It is `:invalid` if it can't be one, such as a lever that isn't
  there.
  """
  @spec check(t(), [String.t()]) :: :right | {:wrong, feedback()} | :invalid
  def check(%{solution: solution} = puzzle, answer) do
    answer = Enum.map(answer, &(&1 |> String.trim() |> String.downcase()))

    cond do
      answer == solution -> :right
      valid?(puzzle.kind, answer) -> {:wrong, feedback(puzzle.kind, answer, solution)}
      true -> :invalid
    end
  end

  @doc "All answers that fit the clues, which is only the solution."
  @spec fitting(t()) :: [[String.t()]]
  def fitting(%{kind: :dial, solution: solution}), do: [solution]

  def fitting(%{kind: :doors, clues: clues}), do: fitting_doors(clues)

  def fitting(%{kind: kind, clues: clues}), do: fitting(candidates(kind), clues)

  defp fitting(candidates, clues),
    do: Enum.filter(candidates, fn answer -> Enum.all?(clues, &fits?(&1, answer)) end)

  defp fitting_doors(inscriptions),
    do: for(door <- @doors, Enum.count(inscriptions, &fits?(&1, [door])) == 1, do: [door])

  defp candidates(:levers), do: arrangements(@levers, 4)
  defp candidates(:lock), do: arrangements(@digits, 3)

  defp arrangements(_from, 0), do: [[]]

  defp arrangements(from, count),
    do: for(first <- from, rest <- arrangements(from -- [first], count - 1), do: [first | rest])

  defp make(:levers, rand) do
    {solution, rand} = pick(candidates(:levers), rand)
    pairs = for a <- @levers, b <- @levers, a != b, do: {a, b}

    clues =
      Enum.map(pairs, fn {a, b} -> {:before, a, b} end) ++
        for({a, b} <- pairs, a < b, do: {:next_to, a, b}) ++
        for(lever <- @levers, place <- 1..4, do: {:not_at, lever, place})

    {clues, _rand} = clues |> Enum.filter(&fits?(&1, solution)) |> shuffle(rand)
    %{kind: :levers, clues: needed(clues, candidates(:levers)), solution: solution}
  end

  defp make(:doors, rand) do
    says = for what <- [:safe, :not_safe], door <- @doors, do: {what, door}

    all =
      for a <- says,
          b <- says,
          c <- says,
          [solution] <- [fitting_doors([a, b, c])],
          do: %{kind: :doors, clues: [a, b, c], solution: solution}

    {puzzle, _rand} = pick(all, rand)
    puzzle
  end

  defp make(:dial, rand) do
    {rule, rand} = pick([:growing, :doubling, :adding], rand)
    {a, rand} = :rand.uniform_s(5, rand)
    {b, rand} = :rand.uniform_s(4, rand)
    {c, _rand} = :rand.uniform_s(4, rand)
    {clues, [next]} = rule |> numbers(a, b, c) |> Enum.take(6) |> Enum.split(5)
    %{kind: :dial, clues: clues, solution: ["#{next}"]}
  end

  defp make(:lock, rand) do
    {solution, rand} = pick(candidates(:lock), rand)
    {codes, _rand} = shuffle(candidates(:lock) -- [solution], rand)
    clues = Enum.map(codes, &{&1, feedback(:lock, &1, solution)})
    %{kind: :lock, clues: telling(clues, candidates(:lock)), solution: solution}
  end

  defp numbers(:growing, start, step, more) do
    Stream.unfold({start, step}, fn {number, step} -> {number, {number + step, step + more}} end)
  end

  defp numbers(:doubling, start, plus, _more), do: Stream.iterate(start, &(2 * &1 + plus))

  defp numbers(:adding, first, more, _more),
    do: Stream.unfold({first, first + more}, fn {a, b} -> {a, {b, a + b}} end)

  # Those that are left when each one that says nothing new is dropped.
  defp needed(clues, candidates) do
    Enum.reduce(clues, clues, fn clue, left ->
      fewer = List.delete(left, clue)
      if length(fitting(candidates, fewer)) == 1, do: fewer, else: left
    end)
  end

  # The one that says most of the next few, until only one code is left.
  defp telling(_clues, [_solution]), do: []

  defp telling(clues, candidates) do
    clue = clues |> Enum.take(@choice) |> Enum.min_by(&length(fitting(candidates, [&1])))
    [clue | telling(List.delete(clues, clue), fitting(candidates, [clue]))]
  end

  defp fits?({:before, a, b}, answer), do: place(answer, a) < place(answer, b)
  defp fits?({:next_to, a, b}, answer), do: abs(place(answer, a) - place(answer, b)) == 1
  defp fits?({:not_at, lever, place}, answer), do: place(answer, lever) != place
  defp fits?({:safe, door}, [safe]), do: door == safe
  defp fits?({:not_safe, door}, [safe]), do: door != safe
  defp fits?({code, feedback}, answer), do: feedback(:lock, code, answer) == feedback

  defp place(answer, lever), do: Enum.find_index(answer, &(&1 == lever)) + 1

  defp valid?(:levers, answer), do: Enum.sort(answer) == Enum.sort(@levers)
  defp valid?(:doors, answer), do: match?([door] when door in @doors, answer)
  defp valid?(:dial, [number]), do: match?({_number, ""}, Integer.parse(number))
  defp valid?(:dial, _answer), do: false
  defp valid?(:lock, answer), do: length(answer) == 3 and Enum.all?(answer, &(&1 in @digits))

  defp feedback(:levers, answer, solution), do: {:places, in_place(answer, solution)}

  defp feedback(:lock, answer, solution) do
    in_place = in_place(answer, solution)
    {:digits, in_place, length(solution -- (solution -- answer)) - in_place}
  end

  defp feedback(:dial, [number], [solution]),
    do: if(String.to_integer(number) < String.to_integer(solution), do: :too_low, else: :too_high)

  defp feedback(:doors, _answer, _solution), do: nil

  defp in_place(answer, solution),
    do: answer |> Enum.zip(solution) |> Enum.count(fn {a, b} -> a == b end)

  defp pick(list, rand) do
    {at, rand} = :rand.uniform_s(length(list), rand)
    {Enum.at(list, at - 1), rand}
  end

  defp shuffle(list, rand) do
    {keyed, rand} =
      Enum.map_reduce(list, rand, fn item, rand ->
        {key, rand} = :rand.uniform_s(rand)
        {{key, item}, rand}
      end)

    {keyed |> Enum.sort() |> Enum.map(&elem(&1, 1)), rand}
  end
end
