defmodule Shifu.Examples.Dungeon.ScreenTest do
  use ExUnit.Case, async: true

  alias Shifu.Examples.Dungeon
  alias Shifu.Examples.Dungeon.Screen
  alias Shifu.Examples.Dungeon.Words

  @page %{title: "T", scene: ["   ", "#  ", "#@ ", "#=="], story: "", keys: "K"}

  @roll %{die: 9, bonus: 4, item: "rope", needed: 15, success?: false, lost: 2}

  defp render(page, width, language \\ :en),
    do: Screen.render(page, Words.get(language), width, false)

  defp rows(page, width), do: page |> render(width) |> String.split("\n")

  test "a page has the picture in pixels of two columns, and how the player stands" do
    page =
      Map.merge(@page, %{
        hero: %{Dungeon.new(1) | hp: 7, room: 3, guard: 1},
        roll: @roll,
        note: "Killed",
        story: "It is dark here, and a cold wind blows."
      })

    assert render(page, 16) == """
           ╔════════════════════════════════╗
           ║ ◆ T ◆ 3/7 the nest             ║
           ╠════════════════════════════════╣
           ║             ▗██▖               ║
           ║            ▗▟██▙▖              ║
           ║             ▐▌▐▌               ║
           ║            ▓▒░▒▒░              ║
           ╠════════════════════════════════╣
           ║ WAY ●━━●━━◉━━○━━○━━○━━◆        ║
           ║ FOE ▲△ a giant spider          ║
           ║ HP  ██████████████░░░░░░ 7/10  ║
           ║ BAG [torch] [rope]             ║
           ║ DIE 9 + 4 (rope), needed 15:   ║
           ║ failure, 2 health lost         ║
           ║ ▶ Killed                       ║
           ║                                ║
           ║ It is dark here, and a cold    ║
           ║ wind blows.                    ║
           ╠════════════════════════════════╣
           ║ K                              ║
           ╚════════════════════════════════╝\
           """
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
    page = Map.merge(@page, %{hero: Dungeon.new(1, Words.get(:zh).bag), roll: @roll})
    page = render(page, 30, :zh)

    assert page =~ "背包 [火把] [绳子]"
    assert page =~ "骰子 9 + 4 (rope)，需要 15：失败，掉 2 点血"
  end

  test "all pages that come with it fit in the smallest picture, in both languages" do
    tutorials = Enum.flat_map([:en, :zh], &(&1 |> Words.get() |> Screen.tutorial()))
    assert length(tutorials) == 8

    scenes =
      [Screen.ending(:won), Screen.ending(:dead)] ++
        Enum.map([Screen.languages() | tutorials], & &1.scene)

    for scene <- scenes, row <- scene, do: assert(String.length(row) == 20, row)
  end
end
