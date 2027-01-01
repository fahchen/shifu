# Play tic-tac-toe against a real model. This asks DeepSeek, which charges for it:
#
#     DEEPSEEK_API_KEY=... mix run scripts/tic_tac_toe.exs
#
# SHIFU_MODEL is the model to ask, `deepseek-flash` without it.

defmodule Shifu.Examples.TicTacToeGame do
  @moduledoc "Takes turns between the person at the terminal and the model."

  alias Shifu.Examples.TicTacToe

  # How often the model is told that it is its turn, if it answers without a move.
  @tries 3

  @spec play(Shifu.session(), String.t(), TicTacToe.board()) :: :ok
  def play(session, id, board) do
    say("\n#{TicTacToe.show(board)}\n")

    case {TicTacToe.result(board), TicTacToe.turn(board)} do
      {{:won, "X"}, _turn} -> say("You win!")
      {{:won, "O"}, _turn} -> say("The model wins.")
      {:draw, _turn} -> say("A draw.")
      {:open, "X"} -> your_turn(session, id, board)
      {:open, "O"} -> model_turn(session, id, board, @tries)
    end
  end

  defp your_turn(session, id, board) do
    case read_cell(board) do
      :quit ->
        say("\nBye.")

      cell ->
        board = Map.put(board, cell, "X")
        :ok = Shifu.assign(session, :board, board)
        play(session, id, board)
    end
  end

  defp read_cell(board) do
    case IO.gets("You are X. Which cell, 1 to 9, or q to quit? ") do
      line when is_binary(line) -> line |> String.trim() |> parse(board)
      _end_of_input -> :quit
    end
  end

  defp parse("q", _board), do: :quit

  defp parse(text, board) do
    with {cell, ""} <- Integer.parse(text),
         true <- TicTacToe.free?(board, cell) do
      cell
    else
      _no_free_cell ->
        say("That isn't a free cell.")
        read_cell(board)
    end
  end

  defp model_turn(_session, _id, _board, 0), do: say("The model doesn't move. Game over.")

  defp model_turn(session, id, board, tries) do
    say("The model is thinking ...")
    text = "Your turn. A number is a free cell:\n" <> TicTacToe.show(board)
    {:ok, ref} = Shifu.push(session, {:user, text})
    :ok = Shifu.await_reply(ref)

    case await_idle(id, :not_started) do
      :ok -> look(session, id, board, tries)
      {:failed, reason} -> say("The model can't be asked: #{inspect(reason)}")
    end
  end

  defp look(session, id, board, tries) do
    case Shifu.status(session).assigns do
      %{board: ^board} ->
        model_turn(session, id, board, tries - 1)

      %{board: moved} = assigns ->
        say("Model: #{assigns[:conclusion]}")
        play(session, id, moved)
    end
  end

  # The notice that it was idle before this turn may come only now, so that doesn't count.
  defp await_idle(id, state) do
    receive do
      {:shifu, ^id, {:entry, %{type: :run_started}}} ->
        await_idle(id, :ok)

      {:shifu, ^id, {:entry, %{type: :run_finished, data: %{status: :failed, reason: reason}}}} ->
        await_idle(id, {:failed, reason})

      {:shifu, ^id, {:notice, {:idle, "main"}}} when state != :not_started ->
        state

      {:shifu, ^id, _other} ->
        await_idle(id, state)
    after
      180_000 -> raise "The model did not answer"
    end
  end

  # The game is played at the terminal.
  # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
  defp say(text), do: IO.puts(text)
end

alias Shifu.Examples.TicTacToe
alias Shifu.Examples.TicTacToeGame
alias Shifu.Plugins.Model.OpenAI
alias Shifu.Plugins.Secrets
alias Shifu.Tape

System.get_env("DEEPSEEK_API_KEY") || raise "DEEPSEEK_API_KEY isn't set"

system = """
You play tic-tac-toe as O against the user, who is X. Play to win: take a cell that wins,
else block the user, else take the best one. In your turn call `place` once. When it says
"Placed", your turn is over: don't call it again, and say one short sentence about your move.
"""

{:ok, server} = Tape.Memory.start_link([])
id = "tic-tac-toe"

{:ok, session} =
  Shifu.start_session(
    id: id,
    tape: {Tape.Memory, server: server},
    plugins:
      Shifu.Plugins.default(
        provider:
          {OpenAI, base_url: "https://api.deepseek.com", api_key: Secrets.secret("deepseek")},
        system: system,
        model_params: %{model: System.get_env("SHIFU_MODEL", "deepseek-flash")},
        plugins: [{Secrets, secrets: %{"deepseek" => {:env, "DEEPSEEK_API_KEY"}}}, TicTacToe]
      )
  )

:ok = Shifu.subscribe(session)
:ok = TicTacToeGame.play(session, id, %{})
:ok = Shifu.close_session(id)
