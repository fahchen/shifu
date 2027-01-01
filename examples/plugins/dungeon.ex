defmodule Shifu.Examples.Dungeon do
  @moduledoc """
  A text adventure: the model tells the story, and this keeps the rules.

      plugins: [{Dungeon, width: 36, height: 12}, MyModel, DefaultLoop]

  `assigns.hero` is how the player stands, and `assigns.roll` what was rolled last. The application sets it to `new/1` once. After that
  only the tool `attempt` changes it: the model says how good the plan is, and the code knows how
  hard that makes it, rolls the die and counts. So the model can't make up a result, nor make
  the game easy.

  Each of the 7 rooms has something that guards it, which takes one to three successes. The
  deeper the room, the higher the roll that is needed. In a simulation, somebody who has clever
  plans nine times out of ten wins every second game, and who mostly has fair ones every
  seventh.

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
          guard: non_neg_integer(),
          bag: [String.t()],
          seed: integer()
        }

  @hp 10
  # How many successes what guards each room takes.
  @guards [1, 2, 2, 2, 2, 2, 3]
  @last_room length(@guards)
  # The roll that is needed in the first room, and the health that a failure costs there.
  @plans %{"clever" => {6, 1}, "fair" => {10, 2}, "reckless" => {14, 3}}
  # From here on a failure costs one more.
  @deep 4
  @rest 2
  @item_bonus 4
  @bag_size 4

  @impl Shifu.Plugin
  def init(_thread, opts) do
    attempt = %Tool{
      name: "attempt",
      description: """
      Rolls a 20-sided die for what the player tries. A success weakens what guards the room. \
      Once that is beaten, the player is in the next room. A failure costs health. Call it once \
      for each action of the player.
      """,
      input_schema: %{
        type: "object",
        properties: %{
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
            description: "A small item that the player finds on a success. Rarely."
          }
        },
        required: ["plan"]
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
    do: %{hp: @hp, room: 1, guard: hd(@guards), bag: bag, seed: seed}

  @doc "How the game stands."
  @spec result(hero()) :: :won | :dead | :open
  def result(%{hp: 0}), do: :dead
  def result(%{room: room}) when room > @last_room, do: :won
  def result(_hero), do: :open

  @doc "The player as text."
  @spec show(hero()) :: String.t()
  def show(hero) do
    "Health #{hero.hp}/#{@hp}, room #{min(hero.room, @last_room)} of #{@last_room}, " <>
      "successes until what guards it is beaten: #{hero.guard}, bag: #{Enum.join(hero.bag, ", ")}"
  end

  @spec max_hp() :: pos_integer()
  def max_hp, do: @hp

  @spec last_room() :: pos_integer()
  def last_room, do: @last_room

  @doc "How many successes what guards a room takes, 0 behind the last one."
  @spec guard(pos_integer()) :: non_neg_integer()
  def guard(room), do: Enum.at(@guards, room - 1, 0)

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

  defp decide(hero, %{"plan" => plan} = args, item) do
    {die, seed} = roll(hero.seed)
    bonus = if item, do: @item_bonus, else: 0
    {needed, damage} = odds(plan, hero.room)
    hero = %{hero | seed: seed, bag: List.delete(hero.bag, item)}
    success? = die + bonus >= needed
    lost = if success?, do: 0, else: min(damage, hero.hp)
    roll = %{die: die, bonus: bonus, item: item, needed: needed, success?: success?, lost: lost}

    hero =
      if success?,
        do: hero |> weaken() |> find(args["find"]),
        else: %{hero | hp: hero.hp - lost}

    text = "#{Words.get(:en).roll.(roll)}. #{show(hero)}.#{ending(result(hero))}"
    {:ok, "Rolled " <> text, assigns: %{hero: hero, roll: roll}}
  end

  @doc "The roll that a plan needs in a room, and the health that it costs if it fails."
  @spec odds(String.t(), pos_integer()) :: {pos_integer(), pos_integer()}
  def odds(plan, room) do
    {needed, damage} = Map.fetch!(@plans, plan)
    {min(needed + room - 1, 20), if(room >= @deep, do: damage + 1, else: damage)}
  end

  defp weaken(%{guard: 1} = hero) do
    room = hero.room + 1
    %{hero | room: room, guard: guard(room), hp: min(hero.hp + @rest, @hp)}
  end

  defp weaken(hero), do: %{hero | guard: hero.guard - 1}

  defp find(hero, item) when is_binary(item) and length(hero.bag) < @bag_size,
    do: %{hero | bag: Enum.concat(hero.bag, [item])}

  defp find(hero, _nothing), do: hero

  defp ending(:won), do: " The player got out with the treasure and has won."
  defp ending(:dead), do: " The player is dead."
  defp ending(:open), do: ""
end
