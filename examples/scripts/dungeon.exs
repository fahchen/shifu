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
    game = %{session: session, words: words, width: width, seen: 0, turns: [], note: nil}
    :ok = Shifu.subscribe(session)
    teach(game, Screen.tutorial(words))
    tell(game, "Begin. Describe the entrance. Nothing is attempted yet.", false)
  end

  defp tell(game, text, crash?, retries \\ 2) do
    say(game.words.thinking)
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
  defp garbled?(game),
    do: caught_up(game.session).assigns.conclusion =~ ~r/<[^>]*(invoke|parameter|tool_call)/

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
      roll: assigns[:roll],
      note: game.note,
      story: "#{assigns.conclusion}\n\n#{words.ending[result]}",
      keys: words.keys[result]
    })

    if result != :won, do: "> " |> read() |> command(%{game | note: nil}, result), else: :ok
  end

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
  defp follow(%{session: id, seen: seen} = game, crash?, state) do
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
      180_000 -> raise "The model did not answer"
    end
  end

  defp show(%{type: :run_started}, _words, _state), do: :ok

  defp show(%{type: :run_finished, data: %{status: :failed, reason: reason}}, _words, _state),
    do: {:failed, reason}

  defp show(%{type: :assigns_changed, data: %{assigns: %{roll: roll}}}, words, state) do
    say(Screen.clean(words.roll.(roll)))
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

  # The game is played at the terminal.
  # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
  defp say(text), do: IO.puts(text)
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

# A pixel takes two columns. The picture has at most half of the height, and leaves room for the
# text below it.
rows = size.(:io.rows(), 24)
width = (div(size.(:io.columns(), 80), 2) - 1) |> max(20) |> min(40)
height = rows |> div(2) |> min(rows - 18) |> max(6) |> min(20)

# It would end up in the middle of the page.
Logger.configure(level: :warning)

language = DungeonGame.choose_language(width)
if language == :quit, do: System.halt(0)
words = Words.get(language)

rooms =
  words.rooms
  |> Enum.with_index(1)
  |> Enum.map_join("\n", fn {{name, guard}, room} -> "#{room}. #{name}, guarded by #{guard}" end)

system = """
You are the game master of a text adventure that is hard to win. The player looks for the
treasure of a dungeon, and begins with what is in the bag: #{Enum.join(words.bag, ", ")}.
These are the rooms, one behind the other:

#{rooms}

The player is in the room that the last result of `attempt` names, and in the first one at the
beginning. What guards a room stands in the way until it is beaten, and fights back. Nobody gets
past it, or sees the treasure, before that. Give each room things that could be used against its
guard, and hint at a weakness without saying what to do.

For each action of the player call `attempt` once. Then call `draw` once with what the player
sees now, seen from the side. Then tell what happens in two or three sentences that fit the
result, and what the player faces now. Never decide yourself whether something works, and don't
name numbers. At the very beginning draw the entrance, without `attempt`. If the player only
asks something, answer without both tools. End with what is there, not with a list of choices.
Write in #{words.language}, in plain text, and name items that are found in #{words.language}, too.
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
          {Dungeon, width: width, height: height}
        ]
      )
  )

:ok = Shifu.assign(session, :hero, Dungeon.new(:rand.uniform(1_000_000_000), words.bag))
:ok = DungeonGame.play(session, words, width)
:ok = Shifu.close_session(session)
