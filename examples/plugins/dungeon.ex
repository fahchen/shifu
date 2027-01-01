defmodule Shifu.Examples.Dungeon do
  @moduledoc """
  A text adventure: the model tells the story, and this keeps the rules.

      plugins: [{Dungeon, width: 36, height: 12}, MyModel, DefaultLoop]

  `assigns.hero` is how the player stands, and `assigns.roll` what was rolled last. The application sets it to `new/1` once. After that
  only the tool `attempt` changes it: the model says what is tried and how hard that is, and
  the code rolls the die and counts. So the model can't make up a result.

  The seed of the next roll is part of the hero. After a rewind the same number is rolled
  again, so going back doesn't help to get a better one, only a better plan does.

  The model draws the scene with the tool `draw`, and is told how many pixels fit: `:width`
  and `:height`, 36 and 12 by default. `assigns.scene` has the rows, cut and filled up to
  exactly that size, and only printable ASCII, one
  character for each pixel. `Shifu.Examples.Dungeon.Screen` shows them.

  See `scripts/dungeon.exs`.
  """

  use Shifu.Plugin

  alias Shifu.Examples.Dungeon.Words
  alias Shifu.Tool

  @type hero :: %{
          hp: non_neg_integer(),
          room: pos_integer(),
          bag: [String.t()],
          seed: integer()
        }

  @hp 10
  @last_room 5
  @item_bonus 4

  @impl Shifu.Plugin
  def init(_thread, opts) do
    attempt = %Tool{
      name: "attempt",
      description: """
      Rolls a 20-sided die for what the player tries. A success takes the player to the next \
      room, a failure costs health. Call it once for each action of the player.
      """,
      input_schema: %{
        type: "object",
        properties: %{
          difficulty: %{
            type: "integer",
            minimum: 2,
            maximum: 20,
            description:
              "The roll that is needed. Clever plans are easier: 5 easy, 10 fair, 15 hard."
          },
          damage: %{
            type: "integer",
            minimum: 1,
            maximum: 4,
            description: "The health that a failure costs."
          },
          use: %{
            type: "string",
            description:
              "The item from the bag that the player uses up, spelled as there. " <>
                "It adds #{@item_bonus} to the roll."
          },
          find: %{type: "string", description: "An item that the player finds on a success."}
        },
        required: ["difficulty", "damage"]
      },
      run: &attempt/2
    }

    %{tools: [attempt, draw(opts[:width] || 36, opts[:height] || 12)]}
  end

  defp draw(width, height) do
    %Tool{
      name: "draw",
      description: """
      Shows the player a picture of the scene as pixel art. Each character is one square pixel. \
      The canvas is #{width} pixels wide and #{height} high. What goes beyond that is cut off, \
      and what isn't printable ASCII becomes a question mark. Use all of the canvas, and fill \
      areas instead of drawing outlines: # rock and walls, = floor, . dust and shade, ~ water, \
      * fire and light, | wood, doors and ropes, + plants and items, & creatures, ^ danger, \
      $ treasure, a space for the dark. The player is 3 pixels wide and 3 high: " @ ", "@@@" \
      and "@ @", and stands on the floor. Creatures and things are several pixels big, too.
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
  def new(seed, bag \\ ["torch", "rope"]), do: %{hp: @hp, room: 1, bag: bag, seed: seed}

  @doc "How the game stands."
  @spec result(hero()) :: :won | :dead | :open
  def result(%{hp: 0}), do: :dead
  def result(%{room: room}) when room > @last_room, do: :won
  def result(_hero), do: :open

  @doc "The player as text."
  @spec show(hero()) :: String.t()
  def show(hero) do
    "Health #{hero.hp}/#{@hp}, room #{min(hero.room, @last_room)} of #{@last_room}, " <>
      "bag: #{Enum.join(hero.bag, ", ")}"
  end

  @spec max_hp() :: pos_integer()
  def max_hp, do: @hp

  @spec last_room() :: pos_integer()
  def last_room, do: @last_room

  @doc "The roll that a seed stands for, and the seed of the one after it."
  @spec roll(integer()) :: {1..20, integer()}
  def roll(seed) do
    {roll, state} = :rand.uniform_s(20, :rand.seed_s(:exsss, seed))
    {next, _state} = :rand.uniform_s(1_000_000_000, state)
    {roll, next}
  end

  # Two calls in one answer start from the same hero, so the later one replaces the other, and
  # still only one of them counts.
  defp attempt(args, %{session: %{assigns: %{hero: hero, messages: messages}}}) do
    item = args["use"]

    cond do
      result(hero) != :open -> {:error, "the game is over"}
      attempted?(messages) -> {:error, "the player has to say what to do next"}
      item != nil and item not in hero.bag -> {:error, "there is no #{item} in the bag"}
      true -> decide(hero, args, item)
    end
  end

  defp attempted?(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1.role != :user))
    |> Enum.any?(&match?(%{role: :tool, name: "attempt", content: {:ok, _text}}, &1))
  end

  defp decide(hero, %{"difficulty" => needed} = args, item) do
    {die, seed} = roll(hero.seed)
    bonus = if item, do: @item_bonus, else: 0
    hero = %{hero | seed: seed, bag: List.delete(hero.bag, item)}
    success? = die + bonus >= needed
    roll = %{die: die, bonus: bonus, item: item, needed: needed, success?: success?}

    hero =
      if success?,
        do: succeed(hero, args["find"]),
        else: %{hero | hp: max(hero.hp - args["damage"], 0)}

    text = "#{Words.get(:en).roll.(roll)}. #{show(hero)}.#{ending(result(hero))}"
    {:ok, "Rolled " <> text, assigns: %{hero: hero, roll: roll}}
  end

  defp succeed(hero, nil), do: %{hero | room: hero.room + 1}
  defp succeed(hero, found), do: %{succeed(hero, nil) | bag: Enum.concat(hero.bag, [found])}

  defp ending(:won), do: " The player got out with the treasure and has won."
  defp ending(:dead), do: " The player is dead."
  defp ending(:open), do: ""
end
