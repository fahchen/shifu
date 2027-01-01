# A text adventure that can't be killed. This asks DeepSeek, which charges for it:
#
#     DEEPSEEK_API_KEY=... mix run scripts/dungeon.exs
#
# Write what you do, in any language. Besides that there are:
#
#     undo             goes back to before your last turn
#     crash            kills the process of the Session, which goes on from its Tape
#     crash <action>   does something, and kills it while the model thinks about that
#     q                quits
#
# SHIFU_MODEL is the model to ask, `deepseek-flash` without it.

defmodule Shifu.Examples.DungeonGame do
  @moduledoc "Takes what the player writes to the Session, and shows what comes of it."

  alias Shifu.Examples.Dungeon

  @spec play(Shifu.session()) :: :ok
  def play(session) do
    # `seen` is the last entry that was shown, and `turns` where each turn began.
    game = %{session: session, seen: 0, turns: []}
    :ok = Shifu.subscribe(session)
    tell(game, "Begin. Describe the entrance. Nothing is attempted yet.", false)
  end

  defp tell(game, text, crash?) do
    say("...")
    {:ok, ref} = Shifu.push(game.session, {:user, text})
    :ok = Shifu.await_reply(ref)

    case follow(game, crash?, :not_started) do
      {:ok, game} ->
        say("\n#{Shifu.status(game.session).assigns.conclusion}")
        next(game)

      {{:failed, reason}, _game} ->
        say("The model can't be asked: #{inspect(reason)}")
    end
  end

  defp next(game) do
    hero = caught_up(game.session).assigns.hero
    say("\n[#{Dungeon.show(hero)}]")

    case Dungeon.result(hero) do
      :won -> say("You win!")
      :dead -> "You are dead. undo or q? " |> read() |> command(game, :dead)
      :open -> "> " |> read() |> command(game, :open)
    end
  end

  defp read(prompt) do
    case IO.gets(prompt) do
      line when is_binary(line) -> String.trim(line)
      _end_of_input -> "q"
    end
  end

  defp command("q", _game, _result), do: say("\nBye.")

  defp command("undo", %{turns: []} = game, _result) do
    say("There is nothing to undo.")
    next(game)
  end

  defp command("undo", %{turns: [position | turns]} = game, _result) do
    :ok = Shifu.rewind(game.session, make_ref(), position)
    say("Back to before your last turn. The next roll stays the same.")
    next(%{game | turns: turns})
  end

  defp command("crash", game, _result) do
    crash(game)
    next(game)
  end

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
        state = show(entry, state)
        crash_now? = crash? and match?(%{data: %{tool: "model"}}, entry)
        if crash_now?, do: crash(game)
        follow(game, crash? and not crash_now?, state)

      {:shifu, ^id, {:notice, {:idle, "main"}}} when state != :not_started ->
        {state, game}

      {:shifu, ^id, _other} ->
        follow(game, crash?, state)
    after
      180_000 -> raise "The model did not answer"
    end
  end

  defp show(%{type: :run_started}, _state), do: :ok

  defp show(%{type: :run_finished, data: %{status: :failed, reason: reason}}, _state),
    do: {:failed, reason}

  defp show(%{type: :call_finished, data: %{value: "Rolled " <> _rest = text}}, state) do
    say("* #{text}")
    state
  end

  defp show(_entry, state), do: state

  # The next process reads the Tape, and knows nobody who followed the one before it.
  defp crash(game) do
    thread = Shifu.thread(game.session)
    killed = GenServer.whereis(thread)
    Process.exit(killed, :kill)
    await(fn -> GenServer.whereis(thread) not in [nil, killed] end)
    :ok = Shifu.subscribe(game.session, %{"main" => game.seen})
    say("Killed #{inspect(killed)}. #{inspect(GenServer.whereis(thread))} goes on from the Tape.")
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
alias Shifu.Examples.DungeonGame
alias Shifu.Plugins.Model.OpenAI
alias Shifu.Plugins.Secrets
alias Shifu.Tape

System.get_env("DEEPSEEK_API_KEY") || raise "DEEPSEEK_API_KEY isn't set"

system = """
You are the game master of a short text adventure. The player is in a dungeon of 5 rooms and
looks for the treasure in the last one. They begin with a torch and a rope.

For each action of the player call `attempt` once, and then tell what happens in two or three
sentences that fit the result, and what the player faces now. Never decide yourself whether
something works, and don't name numbers. If the player only asks something, answer without
`attempt`. End with what is there, not with a list of choices. Write in the language of the
player's last action, in plain text. Names of items stay in English in `attempt`.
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
        plugins: [{Secrets, secrets: %{"deepseek" => {:env, "DEEPSEEK_API_KEY"}}}, Dungeon]
      )
  )

:ok = Shifu.assign(session, :hero, Dungeon.new(:rand.uniform(1_000_000_000)))
:ok = DungeonGame.play(session)
:ok = Shifu.close_session(session)
