defmodule Shifu.Examples.Dungeon.Screen do
  @moduledoc """
  The page that the player of `Shifu.Examples.Dungeon` sees, as text.

  A scene is made of pixels. Each of its characters stands for a material, and is drawn as two
  block characters, which is about a square in a terminal. What the model has written is shown
  without control characters, or it could do things to the terminal.

  The player always looks the same, wherever and however the model has drawn its `@`.
  """

  alias Shifu.Examples.Dungeon
  alias Shifu.Examples.Dungeon.Words

  @typedoc """
  What is on a page. `hero`, `outcome` and `note` may be left out. A `story` has a paragraph in each
  line.
  """
  @type page :: %{
          required(:title) => String.t(),
          required(:scene) => [String.t()],
          required(:story) => String.t(),
          required(:keys) => String.t(),
          optional(:hero) => Dungeon.hero(),
          optional(:outcome) => Dungeon.outcome() | nil,
          optional(:note) => String.t() | nil
        }

  # The color, the one behind it, both of the 256 that terminals have, and what it is drawn with.
  # Several are mixed, so that an area doesn't look flat.
  @dark {236, 233, ["  "]}
  @materials %{
    " " => @dark,
    "#" => {240, 236, ["▓▓", "▓▒", "▓▓", "▒▓"]},
    "=" => {137, 94, ["▒▒", "▒░", "░▒"]},
    "." => {239, 233, ["░░", "░ ", " ░"]},
    "~" => {45, 25, ["≈≈", "~≈", "≈~"]},
    "*" => {226, 202, ["▓▒", "▒▓"]},
    "|" => {130, 52, ["║║"]},
    "+" => {120, 22, ["▚▞", "▞▚"]},
    "&" => {160, 52, ["▓▓", "▒▓", "▓█", "▓▒"]},
    "^" => {196, 233, ["▲▲"]},
    "%" => {251, 241, ["▓▓", "▓█", "▒▓"]},
    "$" => {228, 178, ["◆◇", "◇◆"]},
    ">" => {250, 233, ["▶▶"]}
  }

  # The player, from top to bottom: the color of each row and its three pixels.
  @player [
    {223, [" ▗", "██", "▖ "]},
    {51, ["▗▟", "██", "▙▖"]},
    {33, [" ▐", "▌▐", "▌ "]}
  ]

  # In the order of the pages of the tutorial in `Words`.
  @tutorial [
    [
      "####################",
      "#              ##  #",
      "#  @           ##  #",
      "# @@@   >>>    ## $#",
      "#  @           ## $#",
      "# @ @          ## $#",
      "===================="
    ],
    [
      "####################",
      "#  ^    +    ~    $#",
      "#  |    |    |    |#",
      "#  |    |    |    |#",
      "# %%%  %%%  %%%  %%#",
      "#                  #",
      "===================="
    ],
    [
      "      %%%%%%%%      ",
      "     %        %     ",
      "    %  % %%%%  %    ",
      "    %  %    %  %    ",
      "    %  %   %   %    ",
      "     % %  %   %     ",
      "      %%%%%%%%      "
    ],
    [
      "    +               ",
      "   ++            .  ",
      "  ++++++++++    ... ",
      " +++++++++++     .  ",
      "  ++++++++++    . . ",
      "   ++               ",
      "    +               "
    ],
    [
      "   *    *    *      ",
      "    *  ***  *     @ ",
      "     *******     @@@",
      "  *****@*@*****   @ ",
      "     *******     @ @",
      "    *  ***  *       ",
      "   *    *    *      "
    ]
  ]

  @entrance [
    "####################",
    "########    ########",
    "######        ######",
    "######        ######",
    "######   *    ######",
    "######        ######",
    "===================="
  ]

  @won [
    "    $$$$$$$$$$$$    ",
    "  $ $$$$$$$$$$$$ $  ",
    "  $ $$$$$$$$$$$$ $  ",
    "   $ $$$$$$$$$$ $   ",
    "      $$$$$$$$      ",
    "         $$         ",
    "      ========      "
  ]

  @dead [
    "      %%%%%%%%      ",
    "     %%%%%%%%%%     ",
    "     %%%%..%%%%     ",
    "     %%      %%     ",
    "     %%%%..%%%%     ",
    "     %%%%..%%%%     ",
    "  ================  "
  ]

  @doc "The pages that explain the game, one after the other."
  @spec tutorial(Words.t()) :: [page()]
  def tutorial(words) do
    for {{title, story}, scene} <- Enum.zip(words.tutorial, @tutorial),
        do: %{title: title, scene: scene, story: story, keys: words.next_page}
  end

  @doc "The first page, where the player chooses the language."
  @spec languages() :: page()
  def languages do
    title = "#{Words.get(:en).title}   #{Words.get(:zh).title}"
    %{title: title, scene: @entrance, story: "1  English\n2  中文", keys: "[1] [2] [q]"}
  end

  @doc "The picture for the end of the game."
  @spec ending(:won | :dead) :: [String.t()]
  def ending(:won), do: @won
  def ending(:dead), do: @dead

  @doc """
  The page as text. `width` is how many pixels a row of a scene has, and with `colors?` there are
  codes for colors in it.
  """
  @spec render(page(), Words.t(), pos_integer(), boolean()) :: String.t()
  def render(page, words, width, colors?) do
    text = &text(&1, 2 * width, colors?)
    line = String.duplicate("═", 2 * width)
    between = "╠#{line}╣"

    [
      ["╔#{line}╗"],
      text.({228, title(page, words)}),
      [between],
      picture(page.scene, width, colors?),
      [between],
      page |> status(words) |> Enum.flat_map(text),
      text.({nil, page.story}),
      [between],
      text.({245, page.keys}),
      ["╚#{line}╝"]
    ]
    |> Enum.concat()
    |> Enum.join("\n")
  end

  defp title(%{hero: hero, title: title}, words) do
    room = min(hero.room, Dungeon.last_room())
    %{name: name} = Enum.at(words.rooms, room - 1)
    "◆ #{title} ◆ #{room}/#{Dungeon.last_room()} #{name}"
  end

  defp title(%{title: title}, _words), do: "◆ #{title}"

  @doc "Takes out what could do something to the terminal."
  @spec clean(String.t()) :: String.t()
  def clean(text), do: String.replace(text, ~r/[^\P{C}\n]/u, "")

  defp picture(scene, width, colors?) do
    scene = Enum.map(scene, &widen(&1, width))
    player = player(scene)

    for {row, y} <- Enum.with_index(scene) do
      pixels = row |> without_player() |> Enum.with_index(&pixel(&1, {&2, y}, player, colors?))
      "║#{pixels}#{if colors?, do: IO.ANSI.reset()}║"
    end
  end

  defp pixel(key, {x, y} = at, player, colors?) do
    # Anything that isn't a material is shown as it is.
    {color, behind, blocks} = @materials[key] || {252, 233, [key <> key]}
    block = Enum.at(blocks, rem(7 * x + 3 * y + div(x * y, 3), length(blocks)))
    {color, block} = player[at] || {color, block}
    if colors?, do: [IO.ANSI.color_background(behind), paint(color, block)], else: block
  end

  # A scene that is narrower than the page is in the middle, and the first and the last pixel of
  # each row go on to the sides. That is mostly rock, floor or the dark.
  defp widen(row, width) do
    row = String.graphemes(row)
    missing = max(width - length(row), 0)
    left = div(missing, 2)

    Enum.concat([
      row |> List.first() |> side(left),
      row,
      row |> List.last() |> side(missing - left)
    ])
  end

  defp side(edge, count) when edge in [nil, "@"], do: side(" ", count)
  defp side(edge, count), do: List.duplicate(edge, count)

  # Its pixels by their place. It stands on the lowest row that has an `@`.
  defp player(scene) do
    feet =
      for {row, y} <- Enum.with_index(scene), {"@", x} <- Enum.with_index(row), do: {y, x}

    case Enum.max(feet, fn -> nil end) do
      nil ->
        %{}

      {bottom, _x} ->
        columns = for {^bottom, x} <- feet, do: x
        middle = div(Enum.sum(columns), length(columns))

        for {{color, blocks}, up} <- @player |> Enum.reverse() |> Enum.with_index(),
            {block, x} <- Enum.with_index(blocks, middle - 1),
            into: %{},
            do: {{x, bottom - up}, {color, block}}
    end
  end

  # What is to the left of it goes on behind it.
  defp without_player(row) do
    {row, _last} =
      Enum.map_reduce(row, " ", fn
        "@", last -> {last, last}
        key, _last -> {key, key}
      end)

    row
  end

  defp paint(color, text), do: [IO.ANSI.color(color), text]

  defp status(page, words) do
    lines =
      Enum.concat([hero(page[:hero], words), outcome(page[:outcome], words), note(page[:note])])

    if lines == [], do: [], else: Enum.concat(lines, [{nil, ""}])
  end

  defp hero(nil, _words), do: []

  defp hero(hero, %{labels: labels} = words) do
    max = Dungeon.max_hp()
    way = Enum.map_join(1..Dungeon.last_room(), "━━", &mark(&1, hero.room))

    Enum.concat([
      [{250, "#{labels.way} #{way}"}],
      task(hero, words),
      [
        {203, "#{labels.hp} #{bar("██", hero.hp, "░░", max)} #{hero.hp}/#{max}"},
        {180, "#{labels.bag} #{Enum.map_join(hero.bag, " ", &"[#{&1}]")}"}
      ]
    ])
  end

  defp task(%{puzzle: nil, move: nil}, _words), do: []

  defp task(%{puzzle: nil} = hero, %{labels: labels} = words) do
    room = Enum.at(words.rooms, hero.room - 1)
    hits = bar("▲", hero.guard, "△", Dungeon.guard(hero.room))

    [
      {209, "#{labels.guard} #{hits} #{room.thing}"},
      {215, "#{labels.move} #{room.moves[hero.move]}"}
    ]
  end

  defp task(hero, words),
    do: [{159, "#{words.labels.puzzle} #{words.question.(hero.puzzle)}"}]

  defp bar(full, count, empty, max),
    do: String.duplicate(full, count) <> String.duplicate(empty, max - count)

  # Square for a puzzle, round for a fight.
  defp mark(room, here) do
    {done, now, open} = if Dungeon.guard(room) == 0, do: {"■", "▣", "□"}, else: {"●", "◉", "○"}

    cond do
      room < here -> done
      room == here -> now
      true -> open
    end
  end

  defp outcome(nil, _words), do: []

  defp outcome(outcome, words) do
    color = if outcome.lost == 0, do: 120, else: 203
    [{color, "#{words.labels.outcome} #{words.outcome.(outcome)}"}]
  end

  defp note(nil), do: []
  defp note(text), do: [{45, "▶ #{text}"}]

  # Rows within the frame, with a column free on both sides.
  defp text({color, text}, width, colors?) do
    for paragraph <- text |> clean() |> String.trim_trailing() |> String.split("\n"),
        row <- wrap(paragraph, width - 2) do
      row = row <> String.duplicate(" ", width - 2 - columns(row))
      painted = if colors? and color != nil, do: [paint(color, row), IO.ANSI.reset()], else: row
      "║ #{painted} ║"
    end
  end

  # Chinese and the like may be broken anywhere, other words only if they don't fit in a row.
  defp wrap(paragraph, width) do
    ~r/[\x{2E80}-\x{10FFFF}]|[^\s\x{2E80}-\x{10FFFF}]+|\s+/u
    |> Regex.scan(paragraph)
    |> Enum.flat_map(fn [word] ->
      if columns(word) > width, do: String.graphemes(word), else: [word]
    end)
    |> Enum.reduce([""], fn word, [row | rows] ->
      cond do
        columns(row <> word) <= width -> [row <> word | rows]
        String.trim(word) == "" -> ["", row | rows]
        true -> [word, row | rows]
      end
    end)
    |> Enum.reverse()
  end

  # shortcut: everything from the CJK radicals on takes two columns, and nothing before them
  # does. A table of widths is needed once other scripts have to line up, too.
  defp columns(text),
    do: text |> String.to_charlist() |> Enum.sum_by(&if(&1 >= 0x2E80, do: 2, else: 1))
end
