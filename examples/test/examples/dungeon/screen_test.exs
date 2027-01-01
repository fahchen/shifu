defmodule Shifu.Examples.Dungeon.ScreenTest do
  use ExUnit.Case, async: true

  alias Shifu.Examples.Dungeon
  alias Shifu.Examples.Dungeon.Screen
  alias Shifu.Examples.Dungeon.Words

  @page %{title: "T", scene: ["   ", "#  ", "#@ ", "#=="], story: "", keys: "K"}

  @outcome %{
    die: 9,
    bonus: 4,
    item: "rope",
    needed: 15,
    countered?: false,
    success?: false,
    lost: 2
  }

  defp render(page, width, language \\ :en),
    do: Screen.render(page, Words.get(language), width, false)

  defp rows(page, width), do: page |> render(width) |> String.split("\n")

  test "a page has the picture in pixels of two columns, and how the player stands" do
    page =
      Map.merge(@page, %{
        hero: %{Dungeon.enter(Dungeon.new(1), 4) | hp: 7, guard: 1, move: :open},
        outcome: @outcome,
        note: "Killed",
        story: "It is dark here, and a cold wind blows."
      })

    assert render(page, 16) == """
           ╔════════════════════════════════╗
           ║ ◆ T ◆ 4/8 the nest             ║
           ╠════════════════════════════════╣
           ║             ▗██▖               ║
           ║▒▓▓▓▓▒▓▒▓▓▒▓▗▟██▙▖              ║
           ║▓▓▓▒▓▒▓▒▓▓▓▓ ▐▌▐▌               ║
           ║▓▒▓▒▓▒▓▒▓▒▓▒▓▒░▒▒░▒▒░▒▒░▒▒░▒▒░▒▒║
           ╠════════════════════════════════╣
           ║ WAY ■━━●━━■━━◉━━□━━○━━□━━○     ║
           ║ FOE ▲△△△ a giant spider        ║
           ║ NOW It lies on its back, and   ║
           ║ its legs kick at the air.      ║
           ║ HP  ██████████████░░░░░░ 7/10  ║
           ║ BAG [torch] [rope]             ║
           ║ TRY rolled 9 + 4 (rope),       ║
           ║ needed 15: failure, 2 health   ║
           ║ lost                           ║
           ║ ▶ Killed                       ║
           ║                                ║
           ║ It is dark here, and a cold    ║
           ║ wind blows.                    ║
           ╠════════════════════════════════╣
           ║ K                              ║
           ╚════════════════════════════════╝\
           """
  end

  test "a narrow scene goes on to the sides, but not with the player" do
    scene = ["~|", "  ", "  ", "@ ", "=="]
    [sea, _head, _body, feet, floor] = %{@page | scene: scene} |> rows(6) |> Enum.slice(3, 5)

    assert sea |> String.graphemes() |> Enum.frequencies() |> Map.take(["║"]) == %{"║" => 2 + 6}
    assert String.length(sea) == 14
    assert feet == "║   ▐▌▐▌     ║"
    assert floor =~ ~r/^║[▒░]{12}║$/u
  end

  test "the player looks the same however the model has drawn it" do
    picture = fn scene -> %{@page | scene: scene} |> rows(10) |> Enum.slice(3, 4) end

    assert picture.(["    ", " @@ ", "@@@@", "===="]) ==
             picture.(["    ", "    ", " @  ", "===="])

    assert Enum.all?(rows(@page, 10), &(not String.contains?(&1, "@")))
  end

  test "Chinese takes two columns, and a word that is too long is broken" do
    # 10 pixels are 20 columns, of which 18 are for the text.
    rows = rows(%{@page | story: "火把的光照亮了石廊深处\n" <> String.duplicate("a", 20)}, 10)

    assert "║ 火把的光照亮了石廊 ║" in rows
    assert ("║ 深处" <> String.duplicate(" ", 14) <> " ║") in rows
    assert "║ #{String.duplicate("a", 18)} ║" in rows
  end

  test "what the model writes can't do anything to the terminal" do
    page = %{@page | story: "a\e[2Jb\u009Bc"}

    assert Enum.any?(rows(page, 10), &(&1 =~ "a[2Jbc "))
  end

  test "there are colors only if they are wanted" do
    assert Screen.render(@page, Words.get(:en), 10, true) =~ IO.ANSI.color(51) <> "██"
    refute render(@page, 10) =~ "\e"
  end

  test "a page is in the language that the player has chosen" do
    page = Map.merge(@page, %{hero: Dungeon.new(1, Words.get(:zh).bag), outcome: @outcome})
    page = render(page, 30, :zh)

    assert page =~ "背包 [火把] [绳子]"
    assert page =~ "掷出 9 + 4 (rope)，需要 15：失败，掉 2"
    assert page =~ "谜题 按正确顺序拉红、蓝、绿、黄四根拉杆。"
  end

  test "every puzzle and every answer to it has words in both languages" do
    for language <- [:en, :zh],
        words = Words.get(language),
        room <- [1, 3, 5, 7],
        seed <- 1..30 do
      %{puzzle: puzzle} = Dungeon.enter(Dungeon.new(seed), room)
      assert String.length(words.question.(puzzle)) > 15
      outcome = %{answer: puzzle.solution, right?: true, feedback: nil, lost: 0}
      assert words.outcome.(outcome) != ""

      for feedback <- [{:places, 1}, {:digits, 0, 0}, {:digits, 1, 2}, :too_low, :too_high, nil],
          do: assert(words.outcome.(%{outcome | right?: false, feedback: feedback}) != "")
    end
  end

  test "both languages say the same about a puzzle" do
    puzzle = %{
      kind: :levers,
      clues: [{:before, "red", "blue"}, {:not_at, "green", 2}],
      solution: []
    }

    assert Words.get(:en).question.(puzzle) =~ "Red comes before blue. Green isn't number 2."
    assert Words.get(:zh).question.(puzzle) =~ "红在蓝之前。绿不是第 2 个。"

    puzzle = %{
      kind: :doors,
      clues: [safe: "left", not_safe: "right", safe: "middle"],
      solution: []
    }

    assert Words.get(:en).question.(puzzle) =~
             "Left: \"the left door is safe\". Middle: \"the right door is not safe\""

    assert Words.get(:zh).question.(puzzle) =~ "左门：“左门安全”。中门：“右门不安全”"

    puzzle = %{kind: :lock, clues: [{["1", "2", "3"], {:digits, 1, 1}}], solution: []}
    assert Words.get(:en).question.(puzzle) =~ "123: 1 right and in place, 1 right but elsewhere."
    assert Words.get(:zh).question.(puzzle) =~ "123：1 个数字和位置都对，1 个数字对但位置不对。"
  end

  test "all pages that come with it fit in the smallest picture, in both languages" do
    tutorials = Enum.flat_map([:en, :zh], &(&1 |> Words.get() |> Screen.tutorial()))
    assert length(tutorials) == 10

    scenes =
      [Screen.ending(:won), Screen.ending(:dead)] ++
        Enum.map([Screen.languages() | tutorials], & &1.scene)

    for scene <- scenes, row <- scene, do: assert(String.length(row) == 20, row)
  end
end
