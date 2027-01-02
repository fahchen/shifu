# A text adventure that can't be killed. This asks DeepSeek, which charges for it:
#
#     DEEPSEEK_API_KEY=... mix run scripts/dungeon.exs
#
# It can be played in English and in Chinese, and begins with a short tutorial, which can be
# skipped.
#
# SHIFU_MODEL is the model to ask, `deepseek-flash` without it.

defmodule Shifu.Examples.DungeonGame do
  @moduledoc "Takes what the player writes to the Session, and shows what comes of it."

  alias Shifu.Examples.Dungeon
  alias Shifu.Examples.Dungeon.Screen
  alias Shifu.Examples.Dungeon.Words

  # For each row of a page, so about half a second for all of it.
  @beam_ms 15
  @clear_below "\e[J"
  @spinner String.graphemes("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
  @spin_ms 100
  @give_up_ms 180_000

  @spec choose_language(pos_integer()) :: Words.language() | :quit
  def choose_language(width) do
    show_page(%{width: width, words: Words.get(:en)}, Screen.languages())

    case read("> ") do
      "1" -> :en
      "2" -> :zh
      "q" -> :quit
      _other -> choose_language(width)
    end
  end

  @spec play(Shifu.session(), Words.t(), pos_integer()) :: :ok
  def play(session, words, width) do
    # `seen` is the last entry that was looked at, and `turns` where each turn began.
    game = %{
      session: session,
      words: words,
      width: width,
      seen: 0,
      turns: [],
      note: nil,
      asked: 0,
      frame: nil
    }

    :ok = Shifu.subscribe(session)
    teach(game, Screen.tutorial(words))
    hero = caught_up(session).assigns.hero
    tell(game, "Begin. Nothing is tried yet. #{Dungeon.show(hero, words)}", false)
  end

  defp tell(game, text, crash?, retries \\ 2) do
    unless IO.ANSI.enabled?(), do: say(game.words.thinking)
    game = %{game | asked: now(), frame: nil}
    start = Shifu.status(game.session).position
    {:ok, ref} = Shifu.push(game.session, {:user, text})
    :ok = Shifu.await_reply(ref)

    case follow(game, crash?, :not_started) do
      {:ok, game} ->
        if retries > 0 and garbled?(game),
          do: game |> go_back(start) |> tell(text, false, retries - 1),
          else: next(game)

      {{:failed, reason}, _game} ->
        say("The model can't be asked: #{inspect(reason)}")
    end
  end

  # Now and then a model writes the call of a tool into its answer instead of making it. Asked
  # again from before the turn it does better, and as the die falls the same way, nothing else
  # changes.
  defp garbled?(game) do
    conclusion = caught_up(game.session).assigns.conclusion
    is_binary(conclusion) and conclusion =~ ~r/<[^>]*(invoke|parameter|tool_call)/
  end

  defp go_back(game, position) do
    :ok = Shifu.rewind(game.session, make_ref(), position)
    game
  end

  defp teach(_game, []), do: :ok

  defp teach(game, [page | pages]) do
    show_page(game, page)
    if read("> ") == "", do: teach(game, pages), else: :ok
  end

  defp next(%{words: words} = game) do
    %{hero: hero} = assigns = caught_up(game.session).assigns
    result = Dungeon.result(hero)

    show_page(game, %{
      title: words.title,
      scene: scene(assigns, result),
      hero: hero,
      outcome: assigns[:outcome],
      note: game.note,
      story: "#{assigns.conclusion}\n\n#{words.ending[result]}",
      keys: keys(words, hero, result)
    })

    if result != :won, do: "> " |> read() |> command(%{game | note: nil}, result), else: :ok
  end

  defp keys(words, %{puzzle: nil}, :open), do: words.keys.fight
  defp keys(words, _hero, :open), do: words.keys.puzzle
  defp keys(words, _hero, result), do: words.keys[result]

  defp scene(assigns, :open), do: assigns[:scene] || []
  defp scene(_assigns, result), do: Screen.ending(result)

  defp show_page(game, page) do
    if IO.ANSI.enabled?(),
      do: page |> Screen.render(game.words, game.width, true) |> scan(game.width),
      else: page |> Screen.render(game.words, game.width, false) |> say()
  end

  # As on an old monitor: a beam goes from top to bottom, and leaves the new page in the place of
  # the one before it.
  defp scan(page, width) do
    beam = [IO.ANSI.color(194), String.duplicate("▀", 2 * width + 2), IO.ANSI.reset()]
    IO.write(IO.ANSI.home())

    for row <- String.split(page, "\n") do
      IO.write([IO.ANSI.clear_line(), beam, "\r"])
      Process.sleep(@beam_ms)
      IO.write([IO.ANSI.clear_line(), row, "\n"])
    end

    IO.write(@clear_below)
  end

  defp read(prompt) do
    case IO.gets(prompt) do
      line when is_binary(line) -> String.trim(line)
      _end_of_input -> "q"
    end
  end

  defp command("q", game, _result), do: say("\n#{game.words.bye}")

  defp command("help", game, _result) do
    teach(game, Screen.tutorial(game.words))
    next(game)
  end

  defp command("undo", %{turns: []} = game, _result),
    do: next(%{game | note: game.words.nothing_to_undo})

  defp command("undo", %{turns: [position | turns]} = game, _result) do
    game = go_back(game, position)
    next(%{game | turns: turns, note: game.words.undone})
  end

  defp command("crash", game, _result), do: game |> crash() |> next()

  defp command(text, game, result) when text == "" or result == :dead, do: next(game)
  defp command("crash " <> action, game, :open), do: turn(game, action, true)
  defp command(action, game, :open), do: turn(game, action, false)

  defp turn(game, action, crash?) do
    position = Shifu.status(game.session).position
    tell(%{game | turns: [position | game.turns]}, action, crash?)
  end

  # Until the model has told what happens. The notice that it was idle before this turn may
  # come only now, so that doesn't count.
  defp follow(game, crash?, state) do
    %{session: id, seen: seen} = game = spin(game)

    receive do
      {:shifu, ^id, {:entry, %{number: number} = entry}} when number > seen ->
        game = %{game | seen: number}
        state = show(entry, game.words, state)

        if crash? and match?(%{data: %{tool: "model"}}, entry),
          do: follow(crash(game), false, state),
          else: follow(game, crash?, state)

      {:shifu, ^id, {:notice, {:idle, "main"}}} when state != :not_started ->
        {state, game}

      {:shifu, ^id, _other} ->
        follow(game, crash?, state)
    after
      @spin_ms -> follow(game, crash?, state)
    end
  end

  # Each part of the answer wakes `follow`, so a frame that is there already isn't drawn again.
  defp spin(%{frame: frame} = game) do
    waited = now() - game.asked
    if waited > @give_up_ms, do: raise("The model did not answer")

    case div(waited, @spin_ms) do
      ^frame ->
        game

      frame ->
        sign = Enum.at(@spinner, rem(frame, length(@spinner)))
        seconds = div(waited, 1000)
        if IO.ANSI.enabled?(), do: rewrite_line("#{sign} #{game.words.thinking} #{seconds} s")
        %{game | frame: frame}
    end
  end

  defp rewrite_line(text), do: IO.write(["\r", IO.ANSI.clear_line(), text])

  defp now, do: System.monotonic_time(:millisecond)

  defp show(%{type: :run_started}, _words, _state), do: :ok

  defp show(%{type: :run_finished, data: %{status: :failed, reason: reason}}, _words, _state),
    do: {:failed, reason}

  defp show(%{type: :assigns_changed, data: %{assigns: %{outcome: outcome}}}, words, state) do
    say(Screen.clean(words.outcome.(outcome)))
    state
  end

  defp show(_entry, _words, state), do: state

  # The next process reads the Tape, and knows nobody who followed the one before it.
  defp crash(game) do
    thread = Shifu.thread(game.session)
    killed = GenServer.whereis(thread)
    Process.exit(killed, :kill)
    await(fn -> GenServer.whereis(thread) not in [nil, killed] end)
    :ok = Shifu.subscribe(game.session, %{"main" => game.seen})
    %{game | note: game.words.killed.(killed, GenServer.whereis(thread))}
  end

  # After a rewind and after a crash, `assigns` may be older than the Tape for a moment.
  defp caught_up(session) do
    await(fn -> match?(%{state: :ready, behind: 0}, Shifu.status(session)) end)
    Shifu.status(session)
  end

  defp await(ready?) do
    unless ready?.() do
      Process.sleep(5)
      await(ready?)
    end
  end

  defp say(text) do
    if IO.ANSI.enabled?(), do: rewrite_line("")
    # The game is played at the terminal.
    # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
    IO.puts(text)
  end
end

alias Shifu.Examples.Dungeon
alias Shifu.Examples.Dungeon.Words
alias Shifu.Examples.DungeonGame
alias Shifu.Plugins.Model.OpenAI
alias Shifu.Plugins.Secrets
alias Shifu.Tape

System.get_env("DEEPSEEK_API_KEY") || raise "DEEPSEEK_API_KEY isn't set"

size = fn
  {:ok, size}, _no_terminal -> size
  {:error, :enotsup}, no_terminal -> no_terminal
end

# The page takes the whole width of the terminal, and a pixel two columns. The picture has at most
# half of the height, and leaves room for the text below it. What the model draws is no wider than
# 44 pixels, as more takes long and gets out of line. `Screen` fills the rest.
rows = size.(:io.rows(), 24)
width = max(div(size.(:io.columns(), 80), 2) - 1, 20)
canvas = min(width, 44)
height = rows |> div(2) |> min(rows - 22) |> max(6) |> min(14)

# It would end up in the middle of the page.
Logger.configure(level: :warning)

language = DungeonGame.choose_language(width)
if language == :quit, do: System.halt(0)
words = Words.get(language)

system = """
You are the game master of a text adventure that is hard to win. The player looks for the
treasure of a dungeon. It has 8 rooms, and puzzles and fights take turns. The first message and
the results of `attempt` and `answer` say where the player is, and what is in that room. Nobody
gets past it, or sees the treasure, in any other way.

A puzzle: the player sees the text of it, so don't repeat it. Tell what the place looks like. You
don't know the solution: don't solve it, don't hint at one, and don't comment on what the player
thinks. Call `answer` once the player gives a complete answer, and not before.

A fight: call `attempt` once for each action of the player. The player sees what the guard is
about to do. Make the fight different each time: let the surroundings break, burn, flood or fall,
and put things into the scene that could be used. Don't say what would be the right thing to do.

After `attempt` and `answer`, and at the very beginning, call `draw` once with what the player
sees now, seen from the side. Then tell in two or three sentences what happened, in line with the
result, and what the player faces now, in line with what the guard is about to do. Never decide
yourself whether something works, and don't name numbers of the rules. If the player only asks or
looks at something, answer without any tool. End with what is there, not with a list of choices.
Talk to the player as "you". Write in #{words.language}, in plain text, and name items that are
found in #{words.language}, too.
"""

{:ok, server} = Tape.Memory.start_link([])

{:ok, session} =
  Shifu.start_session(
    id: "dungeon",
    tape: {Tape.Memory, server: server},
    plugins:
      Shifu.Plugins.default(
        provider:
          {OpenAI, base_url: "https://api.deepseek.com", api_key: Secrets.secret("deepseek")},
        system: system,
        model_params: %{model: System.get_env("SHIFU_MODEL", "deepseek-flash")},
        plugins: [
          {Secrets, secrets: %{"deepseek" => {:env, "DEEPSEEK_API_KEY"}}},
          {Dungeon, language: language, width: canvas, height: height}
        ]
      )
  )

:ok = Shifu.assign(session, :hero, Dungeon.new(:rand.uniform(1_000_000_000), words.bag))
:ok = DungeonGame.play(session, words, width)
:ok = Shifu.close_session(session)
