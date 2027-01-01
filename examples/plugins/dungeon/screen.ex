defmodule Shifu.Examples.Dungeon.Screen do
  @moduledoc """
  The page that the player of `Shifu.Examples.Dungeon` sees, as text.

  A scene is made of pixels: each of its characters is drawn twice, which is about a square in
  a terminal, and has the color of what it stands for. What the model has written is shown
  without control characters, or it could do things to the terminal.
  """

  alias Shifu.Examples.Dungeon
  alias Shifu.Examples.Dungeon.Words

  @typedoc """
  What is on a page. `hero`, `roll` and `note` may be left out. A `story` has a paragraph in each
  line.
  """
  @type page :: %{
          required(:title) => String.t(),
          required(:scene) => [String.t()],
          required(:story) => String.t(),
          required(:keys) => String.t(),
          optional(:hero) => Dungeon.hero(),
          optional(:roll) => map() | nil,
          optional(:note) => String.t() | nil
        }

  @colors %{
    "#" => :light_black,
    "=" => :yellow,
    "." => :light_black,
    "@" => :light_cyan,
    "$" => :light_yellow,
    "*" => :light_red,
    "~" => :blue,
    "|" => :magenta,
    "+" => :green,
    "&" => :red,
    "^" => :red
  }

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
      "      ########      ",
      "     #        #     ",
      "    #  # ####  #    ",
      "    #  #    #  #    ",
      "    #  #   #   #    ",
      "     # #  #   #     ",
      "      ########      "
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
    "      ########      ",
    "     ##########     ",
    "     ####..####     ",
    "     ##......##     ",
    "     ####..####     ",
    "     ####..####     ",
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
    edge = String.duplicate("#", 2 * width + 4)
    text = &text(&1, 2 * width)

    [
      [edge],
      text.(page.title),
      [edge],
      Enum.map(page.scene, &pixels(&1, width, colors?)),
      [edge],
      page |> status(words) |> Enum.flat_map(text),
      text.(page.story),
      [edge],
      text.(page.keys),
      [edge]
    ]
    |> Enum.concat()
    |> Enum.join("\n")
  end

  @doc "Takes out what could do something to the terminal."
  @spec clean(String.t()) :: String.t()
  def clean(text), do: String.replace(text, ~r/[^\P{C}\n]/u, "")

  # Smaller scenes, such as those in here, are in the middle.
  defp pixels(row, width, colors?) do
    left = max(div(width - String.length(row), 2), 0)
    row = row |> String.pad_leading(String.length(row) + left) |> String.pad_trailing(width)

    colored =
      for pixel <- String.graphemes(row),
          do: [@colors[pixel] || :default_color, pixel, pixel, :reset]

    "##" <> (colored |> IO.ANSI.format(colors?) |> IO.iodata_to_binary()) <> "##"
  end

  defp status(page, words) do
    lines = Enum.concat([hero(page[:hero], words), die(page[:roll], words), note(page[:note])])
    if lines == [], do: [], else: Enum.concat(lines, [""])
  end

  defp hero(nil, _words), do: []

  defp hero(hero, %{labels: labels}) do
    max = Dungeon.max_hp()
    bar = String.duplicate("##", hero.hp) <> String.duplicate("..", max - hero.hp)
    here = min(hero.room, Dungeon.last_room())
    way = Enum.map_join(1..Dungeon.last_room(), "==", &"[#{mark(&1, here)}]")

    [
      "#{labels.way} #{way}",
      "#{labels.hp} #{bar} #{hero.hp}/#{max}",
      "#{labels.bag} #{Enum.map_join(hero.bag, " ", &"[#{&1}]")}"
    ]
  end

  defp mark(room, room), do: "@"
  defp mark(room, here) when room < here, do: "x"
  defp mark(room, _here), do: if(room == Dungeon.last_room(), do: "$", else: " ")

  defp die(nil, _words), do: []
  defp die(roll, words), do: ["#{words.labels.die} #{words.roll.(roll)}"]

  defp note(nil), do: []
  defp note(text), do: ["!!! #{text}"]

  # Rows within the frame, with a column free on both sides.
  defp text(text, width) do
    for paragraph <- text |> clean() |> String.trim_trailing() |> String.split("\n"),
        row <- wrap(paragraph, width - 2),
        do: "## #{row}#{String.duplicate(" ", width - 2 - columns(row))} ##"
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
