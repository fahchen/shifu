defmodule Shifu.Examples.Dungeon.Words do
  @moduledoc "What the game itself says, in English and in Chinese."

  alias Shifu.Examples.Dungeon
  alias Shifu.Examples.Dungeon.Puzzle

  @type language :: :en | :zh

  @type t :: %{
          # For the model, which tells the story in it.
          language: String.t(),
          title: String.t(),
          bag: [String.t()],
          # From the first to the last. In a room with a fight, `moves` has what its guard may be
          # about to do. What to do about that is left to the player to find out.
          rooms: [
            %{
              required(:name) => String.t(),
              required(:thing) => String.t(),
              optional(:moves) => %{Dungeon.move() => String.t()}
            }
          ],
          question: (Puzzle.t() -> String.t()),
          labels: %{
            way: String.t(),
            guard: String.t(),
            move: String.t(),
            puzzle: String.t(),
            hp: String.t(),
            bag: String.t(),
            outcome: String.t()
          },
          outcome: (Dungeon.outcome() -> String.t()),
          tutorial: [{title :: String.t(), story :: String.t()}],
          next_page: String.t(),
          keys: %{puzzle: String.t(), fight: String.t(), dead: String.t(), won: String.t()},
          ending: %{open: String.t(), dead: String.t(), won: String.t()},
          thinking: String.t(),
          undone: String.t(),
          nothing_to_undo: String.t(),
          killed: (pid(), pid() -> String.t()),
          bye: String.t()
        }

  @spec get(language()) :: t()
  def get(:en) do
    %{
      language: "English",
      title: "THE DUNGEON",
      bag: ["torch", "rope"],
      rooms: [
        %{name: "the gate", thing: "a portcullis with four levers"},
        %{
          name: "the flooded hall",
          thing: "a giant eel",
          moves: %{
            charge: "It dives, and the water swells up in your direction.",
            shield: "It coils up under a rock, and only its teeth stick out.",
            open: "It has bitten into a pillar, and its jaws are stuck."
          }
        },
        %{name: "the hall of doors", thing: "three doors with inscriptions"},
        %{
          name: "the nest",
          thing: "a giant spider",
          moves: %{
            charge: "It hangs right above you, and its thread gets longer.",
            shield: "It hides behind a thick curtain of webs.",
            open: "It lies on its back, and its legs kick at the air."
          }
        },
        %{name: "the observatory", thing: "a stone dial with numbers"},
        %{
          name: "the forge",
          thing: "a golem of glowing iron",
          moves: %{
            charge: "It lifts both fists over its head and takes a step.",
            shield: "It folds its arms, and its plates close without a gap.",
            open: "It cools down, and a crack opens in its chest."
          }
        },
        %{name: "the vault door", thing: "a lock with three digits"},
        %{
          name: "the treasury",
          thing: "an old dragon",
          moves: %{
            charge: "It takes a deep breath, and its throat begins to glow.",
            shield: "It wraps its wings around itself, scale on scale.",
            open: "It coughs smoke, and its neck hangs down to the floor."
          }
        }
      ],
      question: &question_en/1,
      labels: %{
        way: "WAY",
        guard: "FOE",
        move: "NOW",
        puzzle: "???",
        hp: "HP ",
        bag: "BAG",
        outcome: "TRY"
      },
      outcome: fn
        %{die: _die} = roll ->
          "rolled #{roll.die}#{bonus(roll)}, needed #{roll.needed}: " <>
            cond do
              not roll.success? -> "failure, #{roll.lost} health lost"
              roll.countered? -> "success, and right when it counts (2 hits)"
              true -> "success (1 hit)"
            end

        %{right?: true} = answer ->
          "#{Enum.join(answer.answer, " ")}: right, the way is open"

        answer ->
          "#{Enum.join(answer.answer, " ")}: wrong, #{answer.lost} health lost" <>
            case answer.feedback do
              {:places, count} -> ". In the right place: #{count}"
              {:digits, places, others} -> ". #{digits_en({places, others})}"
              :too_low -> ". Too low"
              :too_high -> ". Too high"
              nil -> ""
            end
      end,
      tutorial: [
        {"1/5  WRITE WHAT YOU DO",
         """
         8 rooms: puzzles and fights, one after the other. Behind the last one is the treasure.
         Write what you do in your own words, such as: I tie the rope to the pillar and climb \
         down. You can also just ask what you see.
         """},
        {"2/5  PUZZLES",
         """
         No die here, only your head: each has exactly one solution, and the clues are enough. \
         A wrong answer costs health, but often tells what was right about it.
         The game master doesn't know the solution either.
         """},
        {"3/5  FIGHTS",
         """
         Look at what the guard is about to do. Is it coming at you, hiding, or helpless? The \
         right answer to that makes the roll easier, and counts twice.
         A 20-sided die decides. Low: you lose health. An item from your bag adds 4 and is used up.
         """},
        {"4/5  undo",
         """
         Goes back to before your last turn: the story, your health and your bag.
         The next roll stays the same, so try another plan.
         """},
        {"5/5  crash",
         """
         Not a move, but a trick to show: you never need it to win.
         Type crash, and the process of the game is really killed. A new one reads the record of \
         the game and goes on. Your health, the room and the story are as before.
         Type crash I roll aside, and it is killed in the middle of that move. The move still counts.
         """}
      ],
      next_page: "[Enter] next   [s] skip",
      keys: %{
        puzzle: "PUZZLE: write your answer, no die is rolled. Or: [undo] [crash] [help] [q]",
        fight: "FIGHT: write what you do, then the die is rolled. Or: [undo] [crash] [help] [q]",
        dead: "[undo] [help] [q]",
        won: "The end."
      },
      ending: %{
        open: "",
        dead: "YOU ARE DEAD. But the Tape remembers what was before: undo.",
        won: "YOU GOT OUT WITH THE TREASURE!"
      },
      thinking: "The game master is thinking",
      undone: "Back to before your last turn. The next roll stays the same.",
      nothing_to_undo: "There is nothing to undo.",
      killed: &"#{inspect(&1)} was killed. #{inspect(&2)} goes on from the Tape.",
      bye: "Bye."
    }
  end

  def get(:zh) do
    %{
      language: "Chinese",
      title: "地牢",
      bag: ["火把", "绳子"],
      rooms: [
        %{name: "大门", thing: "连着四根拉杆的铁闸"},
        %{
          name: "水淹大厅",
          thing: "巨型电鳗",
          moves: %{
            charge: "它潜了下去，水面朝你这边鼓起来。",
            shield: "它盘在石头底下，只露出一圈牙。",
            open: "它一口咬进石柱，牙卡住了。"
          }
        },
        %{name: "三门厅", thing: "三扇刻着铭文的门"},
        %{
          name: "蛛巢",
          thing: "巨型蜘蛛",
          moves: %{
            charge: "它悬在你正上方，丝越放越长。",
            shield: "它躲在厚厚的蛛网帘子后面。",
            open: "它翻倒在地，八条腿朝天乱蹬。"
          }
        },
        %{name: "观星室", thing: "刻着数字的石转盘"},
        %{
          name: "熔炉",
          thing: "烧红的铁魔像",
          moves: %{
            charge: "它把双拳举过头顶，向前迈了一步。",
            shield: "它抱起双臂，甲片合得没有一丝缝。",
            open: "它渐渐冷却，胸口裂开一道缝。"
          }
        },
        %{name: "宝库大门", thing: "三位数字的密码锁"},
        %{
          name: "宝库",
          thing: "老龙",
          moves: %{
            charge: "它深吸一口气，喉咙亮了起来。",
            shield: "它用双翼裹住自己，鳞片层层相扣。",
            open: "它咳出黑烟，脖子垂到了地上。"
          }
        }
      ],
      question: &question_zh/1,
      labels: %{
        way: "路线",
        guard: "守卫",
        move: "动向",
        puzzle: "谜题",
        hp: "血量",
        bag: "背包",
        outcome: "结果"
      },
      outcome: fn
        %{die: _die} = roll ->
          "掷出 #{roll.die}#{bonus(roll)}，需要 #{roll.needed}：" <>
            cond do
              not roll.success? -> "失败，掉 #{roll.lost} 点血"
              roll.countered? -> "成功，时机正好，算两下"
              true -> "成功，算一下"
            end

        %{right?: true} = answer ->
          "#{names_zh(answer.answer)}：对了，路开了"

        answer ->
          "#{names_zh(answer.answer)}：错了，掉 #{answer.lost} 点血" <>
            case answer.feedback do
              {:places, count} -> "。位置对的有 #{count} 个"
              {:digits, places, others} -> "。#{digits_zh({places, others})}"
              :too_low -> "。小了"
              :too_high -> "。大了"
              nil -> ""
            end
      end,
      tutorial: [
        {"1/5  写下你要做什么",
         """
         8 个房间，解谜和战斗交替。宝藏在最后一间。
         用自己的话写要做什么，比如：我把绳子系在柱子上，爬下去。也可以只问看到了什么。
         """},
        {"2/5  解谜",
         """
         这里不掷骰子，只靠脑子：每题只有一个答案，线索足够推出来。
         答错会掉血，但多半会告诉你哪里对了。地下城主也不知道答案。
         """},
        {"3/5  战斗",
         """
         先看守卫的动向：它是要扑过来、缩起来，还是露出了破绽？应对对了，更容易成功，还算两下。
         20 面的骰子决定成败。点数不够会掉血。用掉背包里的一件东西，点数加 4。
         """},
        {"4/5  undo",
         """
         回到上一回合之前：故事、血量和背包都退回去。
         下一次的点数不变，所以要换个办法。
         """},
        {"5/5  crash",
         """
         这不是招式，是给你看的戏法，通关用不到。
         输入 crash：游戏的进程真的被杀掉，新进程读取记录接着玩。血量、房间和故事都不变。
         输入 crash 我往旁边一滚：这一招出到一半时杀掉进程，这一招照样算数。
         """}
      ],
      next_page: "[Enter] 下一页   [s] 跳过",
      keys: %{
        puzzle: "解谜：写下答案，不掷骰子。或者：[undo] [crash] [help] [q]",
        fight: "战斗：写下你要做什么，然后掷骰子。或者：[undo] [crash] [help] [q]",
        dead: "[undo] [help] [q]",
        won: "完。"
      },
      ending: %{
        open: "",
        dead: "你死了。但 Tape 记得之前的一切：undo。",
        won: "你带着宝藏出来了！"
      },
      thinking: "地下城主在想",
      undone: "回到了上一回合之前。下一次的点数不变。",
      nothing_to_undo: "没有可以撤销的。",
      killed: &"#{inspect(&1)} 被杀掉了，#{inspect(&2)} 从 Tape 接着玩。",
      bye: "再见。"
    }
  end

  defp bonus(%{item: nil}), do: ""
  defp bonus(roll), do: " + #{roll.bonus} (#{roll.item})"

  defp question_en(%{kind: :levers, clues: clues}) do
    "Pull the levers red, blue, green and yellow in the right order. " <>
      Enum.map_join(clues, " ", fn
        {:before, a, b} -> "#{String.capitalize(a)} comes before #{b}."
        {:next_to, a, b} -> "#{String.capitalize(a)} and #{b} follow each other, either way."
        {:not_at, lever, place} -> "#{String.capitalize(lever)} isn't number #{place}."
      end)
  end

  defp question_en(%{kind: :doors, clues: clues}) do
    says = fn
      {:safe, door} -> "the #{door} door is safe"
      {:not_safe, door} -> "the #{door} door is not safe"
    end

    [left, middle, right] = Enum.map(clues, says)

    "One door is safe, and exactly one inscription is true. " <>
      "Left: \"#{left}\". Middle: \"#{middle}\". Right: \"#{right}\"."
  end

  defp question_en(%{kind: :dial, clues: clues}),
    do: "Which number comes next? #{Enum.join(clues, ", ")}, ..."

  defp question_en(%{kind: :lock, clues: clues}) do
    "Three different digits from 1 to 6. " <>
      Enum.map_join(clues, " ", fn {code, {:digits, places, others}} ->
        "#{Enum.join(code)}: #{digits_en({places, others})}."
      end)
  end

  defp digits_en({0, 0}), do: "nothing is right"
  defp digits_en({places, 0}), do: "#{places} right and in place"
  defp digits_en({0, others}), do: "#{others} right but elsewhere"

  defp digits_en({places, others}),
    do: "#{places} right and in place, #{others} right but elsewhere"

  @names_zh %{
    "red" => "红",
    "blue" => "蓝",
    "green" => "绿",
    "yellow" => "黄",
    "left" => "左门",
    "middle" => "中门",
    "right" => "右门"
  }

  defp names_zh(answer), do: Enum.map_join(answer, " ", &name_zh/1)
  defp name_zh(part), do: Map.get(@names_zh, part, part)

  defp question_zh(%{kind: :levers, clues: clues}) do
    "按正确顺序拉红、蓝、绿、黄四根拉杆。" <>
      Enum.map_join(clues, fn
        {:before, a, b} -> "#{name_zh(a)}在#{name_zh(b)}之前。"
        {:next_to, a, b} -> "#{name_zh(a)}和#{name_zh(b)}相邻，先后不定。"
        {:not_at, lever, place} -> "#{name_zh(lever)}不是第 #{place} 个。"
      end)
  end

  defp question_zh(%{kind: :doors, clues: clues}) do
    says = fn
      {:safe, door} -> "#{name_zh(door)}安全"
      {:not_safe, door} -> "#{name_zh(door)}不安全"
    end

    [left, middle, right] = Enum.map(clues, says)
    "只有一扇门安全，三句铭文只有一句是真的。左门：“#{left}”。中门：“#{middle}”。右门：“#{right}”。"
  end

  defp question_zh(%{kind: :dial, clues: clues}),
    do: "下一个数是多少？#{Enum.join(clues, "、")}、……"

  defp question_zh(%{kind: :lock, clues: clues}) do
    "三个不同的数字，都在 1 到 6 之间。" <>
      Enum.map_join(clues, fn {code, {:digits, places, others}} ->
        "#{Enum.join(code)}：#{digits_zh({places, others})}。"
      end)
  end

  defp digits_zh({0, 0}), do: "全错"
  defp digits_zh({places, 0}), do: "#{places} 个数字和位置都对"
  defp digits_zh({0, others}), do: "#{others} 个数字对但位置不对"

  defp digits_zh({places, others}),
    do: "#{places} 个数字和位置都对，#{others} 个数字对但位置不对"
end
