defmodule Shifu.Examples.Dungeon.Words do
  @moduledoc "What the game itself says, in English and in Chinese."

  @type language :: :en | :zh

  @type t :: %{
          # For the model, which tells the story in it.
          language: String.t(),
          title: String.t(),
          bag: [String.t()],
          labels: %{way: String.t(), hp: String.t(), bag: String.t(), die: String.t()},
          roll: (map() -> String.t()),
          tutorial: [{title :: String.t(), story :: String.t()}],
          next_page: String.t(),
          keys: %{open: String.t(), dead: String.t(), won: String.t()},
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
      labels: %{way: "WAY", hp: "HP ", bag: "BAG", die: "DIE"},
      roll: fn roll ->
        "#{roll.die}#{bonus(roll)}, needed #{roll.needed}: " <>
          if(roll.success?, do: "success", else: "failure")
      end,
      tutorial: [
        {"1/4  WRITE WHAT YOU DO",
         """
         You are the @. Get through 5 rooms to the treasure.
         Write what you do in your own words, such as: I tie the rope to the pillar and climb \
         down. You can also just ask what you see.
         """},
        {"2/4  A DIE DECIDES",
         """
         It has 20 sides. High: you get to the next room. Low: you lose health.
         A clever plan needs a lower roll. An item from your bag adds 4, and is used up.
         """},
        {"3/4  undo",
         """
         Goes back to before your last turn: the story, your health and your bag.
         The next roll stays the same, so try another plan.
         """},
        {"4/4  crash",
         """
         Kills the process of the game. It goes on from its Tape, as if nothing had happened.
         crash <action> does something, and kills it while the model thinks about that.
         """}
      ],
      next_page: "[Enter] next   [s] skip",
      keys: %{
        open: "Write what you do, or: [undo] [crash] [crash <action>] [help] [q]",
        dead: "[undo] [help] [q]",
        won: "The end."
      },
      ending: %{
        open: "",
        dead: "YOU ARE DEAD. But the Tape remembers what was before: undo.",
        won: "YOU GOT OUT WITH THE TREASURE!"
      },
      thinking: "The game master is thinking ...",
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
      labels: %{way: "路线", hp: "血量", bag: "背包", die: "骰子"},
      roll: fn roll ->
        "#{roll.die}#{bonus(roll)}，需要 #{roll.needed}：" <>
          if(roll.success?, do: "成功", else: "失败")
      end,
      tutorial: [
        {"1/4  写下你要做什么",
         """
         你是 @。闯过 5 个房间，拿到宝藏。
         用自己的话写要做什么，比如：我把绳子系在柱子上，爬下去。也可以只问看到了什么。
         """},
        {"2/4  骰子决定成败",
         """
         骰子有 20 面。点数够高，进下一个房间；不够，掉血。
         办法越聪明，需要的点数越低。用掉背包里的一件东西，点数加 4。
         """},
        {"3/4  undo",
         """
         回到上一回合之前：故事、血量和背包都退回去。
         下一次的点数不变，所以要换个办法。
         """},
        {"4/4  crash",
         """
         杀掉游戏的进程。它从 Tape 接着玩，像什么都没发生过。
         crash <行动>：先行动，趁模型在想的时候杀掉。
         """}
      ],
      next_page: "[Enter] 下一页   [s] 跳过",
      keys: %{
        open: "写下你要做什么，或者：[undo] [crash] [crash <行动>] [help] [q]",
        dead: "[undo] [help] [q]",
        won: "完。"
      },
      ending: %{
        open: "",
        dead: "你死了。但 Tape 记得之前的一切：undo。",
        won: "你带着宝藏出来了！"
      },
      thinking: "地下城主在想 ...",
      undone: "回到了上一回合之前。下一次的点数不变。",
      nothing_to_undo: "没有可以撤销的。",
      killed: &"#{inspect(&1)} 被杀掉了，#{inspect(&2)} 从 Tape 接着玩。",
      bye: "再见。"
    }
  end

  defp bonus(%{item: nil}), do: ""
  defp bonus(roll), do: " + #{roll.bonus} (#{roll.item})"
end
