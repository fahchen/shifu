defmodule Shifu.Examples.Dungeon do
  @moduledoc """
  A text adventure: the model tells the story, and this keeps the rules.

      plugins: [{Dungeon, language: :en, width: 36, height: 12}, MyModel, DefaultLoop]

  `assigns.hero` is how the player stands, and `assigns.outcome` what came of the last try. The
  application sets the hero to `new/2` once. After that only the tools change it, so the model
  can't make up a result, nor make the game easy.

  Puzzles and fights take turns in the 8 rooms:

    * A puzzle has one solution, see `Shifu.Examples.Dungeon.Puzzle`. The model hands over what
      the player answers with the tool `answer`, and doesn't know itself whether that is right.
    * In a fight the player sees what the guard is about to do. The model says with the tool
      `attempt` how the player goes about it and how good the plan is. The code knows whether that
      is the right thing to do against this move, how high the roll has to be, and rolls the die.

  In a simulation, somebody who is good at both wins two games out of three, and somebody who is
  right about every second time one out of seven.

  The seed of whatever comes next is part of the hero. After a rewind the same number is rolled
  again, so going back doesn't help to get a better one, only a better plan does. The roll also
  says whether there is something to find, and the model only what that is.

  The model draws the scene with the tool `draw`, and is told how many pixels fit: `:width`
  and `:height`, 36 and 12 by default. `assigns.scene` has the rows, cut and filled up to
  exactly that size, and only printable ASCII, one character for each pixel.
  `Shifu.Examples.Dungeon.Screen` shows them.

  See `scripts/dungeon.exs`.
  """

  use Shifu.Plugin

  alias Shifu.Examples.Dungeon.Puzzle
  alias Shifu.Examples.Dungeon.Words
  alias Shifu.Tool

  @typedoc "What a guard is about to do: to attack, to protect itself, or nothing, as it can't."
  @type move :: :charge | :shield | :open

  @typedoc "`guard` and `move` are for a room with a fight, `puzzle` for one with a puzzle."
  @type hero :: %{
          hp: non_neg_integer(),
          room: pos_integer(),
          guard: non_neg_integer(),
          move: move() | nil,
          puzzle: Puzzle.t() | nil,
          bag: [String.t()],
          seed: integer()
        }

  @type outcome ::
          %{
            die: 1..20,
            bonus: non_neg_integer(),
            item: String.t() | nil,
            needed: pos_integer(),
            countered?: boolean(),
            success?: boolean(),
            lost: non_neg_integer()
          }
          | %{
              answer: [String.t()],
              right?: boolean(),
              feedback: Puzzle.feedback(),
              lost: non_neg_integer()
            }

  @hp 10
  # A puzzle, or how many hits the guard takes.
  @rooms [:levers, 3, :doors, 4, :dial, 4, :lock, 5]
  @last_room length(@rooms)
  # The roll that is needed in the first fight, and the health that a failure costs there.
  @plans %{"clever" => {9, 1}, "fair" => {12, 2}, "reckless" => {16, 3}}
  @counters %{charge: "dodge", shield: "trick", open: "strike"}
  @moves Map.keys(@counters)
  # From here on a mistake costs one more.
  @deep 5
  @rest 2
  @item_bonus 4
  @find_from 18
  @bag_size 4

  @schema NimbleOptions.new!(
            language: [type: {:in, [:en, :zh]}, default: :en, redact: true],
            width: [type: :pos_integer, default: 36, redact: true],
            height: [type: :pos_integer, default: 12, redact: true]
          )

  @impl Shifu.Plugin
  def init(_thread, opts) do
    opts = NimbleOptions.validate!(opts, @schema)
    words = Words.get(opts[:language])

    attempt = %Tool{
      name: "attempt",
      description: """
      For a room with a guard. Rolls a 20-sided die for what the player does in the fight. A \
      success weakens the guard. Once it is beaten, the player is in the next room. A failure \
      costs health. Call it once for each action of the player.
      """,
      input_schema: %{
        type: "object",
        properties: %{
          approach: %{
            enum: ["strike", "dodge", "trick"],
            description:
              "What the player does, whether that is wise or not. strike: attacks the guard. " <>
                "dodge: gets out of its way, or lets it run into something. trick: lures, " <>
                "distracts, traps, or gets around its protection."
          },
          plan: %{
            enum: ["clever", "fair", "reckless"],
            description:
              "How good the plan is. clever: it uses a thing in this scene or in the bag, or a " <>
                "weakness of what guards the room, in a way that fits, and is not one that was " <>
                "tried in this room before. fair: it makes some sense, but is vague, is a " <>
                "plain attack, or was tried before. reckless: running or hitting blindly, or " <>
                "relying on something that isn't there."
          },
          use: %{
            type: "string",
            description:
              "The item from the bag that the player uses up, spelled as there. " <>
                "It adds #{@item_bonus} to the roll."
          },
          find: %{
            type: "string",
            description:
              "A small item that fits the scene. The player finds it on a success with a roll " <>
                "of #{@find_from} or more."
          }
        },
        required: ["approach", "plan"]
      },
      run: &attempt(&1, &2, words)
    }

    %{tools: [attempt, answer(words), draw(opts[:width], opts[:height])]}
  end

  defp answer(words) do
    %Tool{
      name: "answer",
      description: """
      For a room with a puzzle. Says whether the answer of the player is right. If it is, the \
      player is in the next room, and otherwise it costs health. Call it only with an answer \
      that the player has given, never with one of your own.
      """,
      input_schema: %{
        type: "object",
        properties: %{
          answer: %{
            type: "array",
            items: %{type: "string"},
            description:
              "For levers all four of red, blue, green and yellow in the order of the player, " <>
                "for doors one of left, middle and right, for the dial the number, and for the " <>
                "lock the three digits one by one. Always in these English words and in " <>
                "digits, whatever language the player writes in."
          }
        },
        required: ["answer"]
      },
      run: &answer(&1, &2, words)
    }
  end

  defp draw(width, height) do
    %Tool{
      name: "draw",
      description: """
      Shows the player a picture of the scene as pixel art. Each character is one square pixel. \
      The canvas is #{width} pixels wide and #{height} high. What goes beyond that is cut off, \
      and what isn't printable ASCII becomes a question mark. Use all of the canvas, and fill \
      areas instead of drawing outlines: # rock and walls, = floor, . mist and dust, ~ water, \
      * fire and light, | wood, doors and ropes, + plants and items, & creatures, ^ danger, \
      % bones, metal and carved stone, $ treasure, a space for the dark. The player is 3 pixels \
      wide and 3 high: " @ ", "@@@" and "@ @", and stands on the floor. What guards the room is \
      bigger than the player, and can be recognized by its shape.
      """,
      input_schema: %{
        type: "object",
        properties: %{
          rows: %{
            type: "array",
            items: %{type: "string"},
            description:
              "The rows from top to bottom: #{height} strings of #{width} characters each, " <>
                "one for each pixel."
          }
        },
        required: ["rows"]
      },
      run: fn %{"rows" => rows}, _context ->
        {:ok, "The player sees it.", assigns: %{scene: fit(rows, width, height)}}
      end
    }
  end

  defp fit(rows, width, height) do
    rows
    |> Stream.concat(Stream.cycle([""]))
    |> Stream.map(&(&1 |> printable() |> String.slice(0, width) |> String.pad_trailing(width)))
    |> Enum.take(height)
  end

  # The model could otherwise send the terminal codes that do something to it.
  defp printable(row), do: String.replace(row, ~r/[^ -~]/u, "?")

  @doc "A player at the entrance, with what is in the bag."
  @spec new(integer(), [String.t()]) :: hero()
  def new(seed, bag \\ ["torch", "rope"]),
    do: enter(%{hp: @hp, room: 1, guard: 0, move: nil, puzzle: nil, bag: bag, seed: seed}, 1)

  @doc "The same player in another room, which is made from the seed."
  @spec enter(hero(), pos_integer()) :: hero()
  def enter(hero, room) do
    hero = %{hero | room: room, guard: 0, move: nil, puzzle: nil}

    case Enum.at(@rooms, room - 1) do
      nil -> hero
      guard when is_integer(guard) -> %{hero | guard: guard, move: next(@moves, hero.seed)}
      kind -> %{hero | puzzle: Puzzle.new(kind, hero.seed)}
    end
  end

  defp next(moves, seed), do: Enum.at(moves, rem(seed, length(moves)))

  @doc "How the game stands."
  @spec result(hero()) :: :won | :dead | :open
  def result(%{hp: 0}), do: :dead
  def result(%{room: room}) when room > @last_room, do: :won
  def result(_hero), do: :open

  @doc "How the player stands and what is in the room, for the model."
  @spec show(hero(), Words.t()) :: String.t()
  def show(hero, words) do
    room = Enum.at(words.rooms, min(hero.room, @last_room) - 1)

    "Health #{hero.hp}/#{@hp}, bag: #{Enum.join(hero.bag, ", ")}. " <>
      "Room #{min(hero.room, @last_room)} of #{@last_room}, #{room.name}: #{room.thing}. " <>
      task(hero, room, words)
  end

  defp task(%{puzzle: nil, guard: 0}, _room, _words), do: ""

  defp task(%{puzzle: nil} = hero, room, _words),
    do: "A fight, #{hero.guard} more hits. What it is about to do: #{room.moves[hero.move]}"

  defp task(hero, _room, words), do: "A puzzle: #{words.question.(hero.puzzle)}"

  @spec max_hp() :: pos_integer()
  def max_hp, do: @hp

  @spec last_room() :: pos_integer()
  def last_room, do: @last_room

  @doc "How many hits the guard of a room takes, 0 if it has a puzzle."
  @spec guard(pos_integer()) :: non_neg_integer()
  def guard(room) do
    case Enum.at(@rooms, room - 1) do
      guard when is_integer(guard) -> guard
      _puzzle -> 0
    end
  end

  @doc "The roll that a seed stands for, and the seed of the one after it."
  @spec roll(integer()) :: {1..20, integer()}
  def roll(seed) do
    {roll, state} = :rand.uniform_s(20, :rand.seed_s(:exsss, seed))
    {next, _state} = :rand.uniform_s(1_000_000_000, state)
    {roll, next}
  end

  # Two calls in one answer start from the same hero, so the later one replaces the other, and
  # still only one of them counts.
  defp attempt(args, %{session: %{assigns: %{hero: hero, messages: messages}}}, words) do
    item = args["use"]

    cond do
      error = refusal(hero, messages) -> {:error, error}
      hero.puzzle -> {:error, "there is no guard here: the puzzle has to be solved, see `answer`"}
      item != nil and item not in hero.bag -> {:error, "there is no #{item} in the bag"}
      true -> fight(hero, args, item, words)
    end
  end

  defp answer(%{"answer" => answer}, %{session: %{assigns: assigns}}, words) do
    %{hero: hero, messages: messages} = assigns

    cond do
      error = refusal(hero, messages) -> {:error, error}
      hero.puzzle == nil -> {:error, "there is no puzzle here, but a guard: see `attempt`"}
      true -> solve(hero, answer, Puzzle.check(hero.puzzle, answer), words)
    end
  end

  defp refusal(hero, messages) do
    cond do
      result(hero) != :open -> "the game is over"
      tried?(messages) -> "the player has to say what to do next"
      true -> nil
    end
  end

  defp tried?(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1.role != :user))
    |> Enum.any?(fn message ->
      match?(%{role: :tool, content: {:ok, _text}}, message) and
        message.name in ["attempt", "answer"]
    end)
  end

  defp solve(_hero, _answer, :invalid, _words),
    do: {:error, "that can't be an answer. Ask the player for a complete one."}

  defp solve(hero, answer, :right, words) do
    outcome = %{answer: answer, right?: true, feedback: nil, lost: 0}
    done(go_on(hero), outcome, words)
  end

  defp solve(hero, answer, {:wrong, feedback}, words) do
    lost = min(cost(1, hero.room), hero.hp)
    outcome = %{answer: answer, right?: false, feedback: feedback, lost: lost}
    done(%{hero | hp: hero.hp - lost}, outcome, words)
  end

  defp fight(hero, args, item, words) do
    {die, seed} = roll(hero.seed)
    bonus = if item, do: @item_bonus, else: 0
    countered? = @counters[hero.move] == args["approach"]
    {needed, damage} = odds(args["plan"], countered?, hero.room)
    success? = die + bonus >= needed
    lost = if success?, do: 0, else: min(damage, hero.hp)
    hero = %{hero | seed: seed, bag: List.delete(hero.bag, item), hp: hero.hp - lost}

    outcome = %{
      die: die,
      bonus: bonus,
      item: item,
      needed: needed,
      countered?: countered?,
      success?: success?,
      lost: lost
    }

    hero =
      if success?,
        do: hero |> find(args["find"], die) |> weaken(if(countered?, do: 2, else: 1)),
        else: %{hero | move: next(@moves -- [hero.move], seed)}

    done(hero, outcome, words)
  end

  defp done(hero, outcome, words) do
    text = "Outcome: #{words.outcome.(outcome)}. #{show(hero, words)}#{ending(result(hero))}"
    {:ok, text, assigns: %{hero: hero, outcome: outcome}}
  end

  @doc """
  The roll that a plan needs in a room, and the health that it costs if it fails. It is easier if
  the player does what is right against the move of the guard.
  """
  @spec odds(String.t(), boolean(), pos_integer()) :: {pos_integer(), pos_integer()}
  def odds(plan, countered?, room) do
    {needed, damage} = Map.fetch!(@plans, plan)
    needed = needed + div(room, 2) - 1 + if(countered?, do: -3, else: 2)
    {min(needed, 20), cost(damage, room)}
  end

  defp cost(health, room) when room >= @deep, do: health + 1
  defp cost(health, _room), do: health

  defp weaken(%{guard: guard} = hero, hits) when hits >= guard, do: go_on(hero)

  defp weaken(hero, hits),
    do: %{hero | guard: hero.guard - hits, move: next(@moves -- [hero.move], hero.seed)}

  defp go_on(hero), do: enter(%{hero | hp: min(hero.hp + @rest, @hp)}, hero.room + 1)

  defp find(hero, item, die)
       when is_binary(item) and die >= @find_from and length(hero.bag) < @bag_size,
       do: %{hero | bag: Enum.concat(hero.bag, [item])}

  defp find(hero, _nothing, _die), do: hero

  defp ending(:won), do: " The player got out with the treasure and has won."
  defp ending(:dead), do: " The player is dead."
  defp ending(:open), do: ""
end
