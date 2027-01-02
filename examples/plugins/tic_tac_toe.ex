defmodule Shifu.Examples.TicTacToe do
  @moduledoc """
  A game of tic-tac-toe between a person, who is X and begins, and the model, which is O.

      plugins: [TicTacToe, MyModel, DefaultLoop]

  The board is in `assigns.board`: a map of the cells that are taken, 1 to 9, to `"X"` or
  `"O"`. The application writes the moves of the person, and the model moves with the tool
  `place`, which refuses a move that is against the rules:

      :ok = Shifu.assign(session, :board, %{5 => "X"})
      {:ok, ref} = Shifu.push(session, {:user, "Your turn.\\n" <> TicTacToe.show(%{5 => "X"})})

  See `scripts/tic_tac_toe.exs`.
  """

  use Shifu.Plugin

  alias Shifu.Tool

  @type board :: %{optional(1..9) => String.t()}

  @lines [
    [1, 2, 3],
    [4, 5, 6],
    [7, 8, 9],
    [1, 4, 7],
    [2, 5, 8],
    [3, 6, 9],
    [1, 5, 9],
    [3, 5, 7]
  ]

  @impl Shifu.Plugin
  def init(_thread, _opts) do
    place = %Tool{
      name: "place",
      description: "Puts your O on a free cell. Call it exactly once in each of your turns.",
      input_schema: %{
        type: "object",
        properties: %{cell: %{type: "integer", minimum: 1, maximum: 9}},
        required: ["cell"]
      },
      run: &place/2
    }

    %{tools: [place]}
  end

  # Two calls in one answer start from the same board, so the later one replaces the other,
  # and there is still only one new O.
  defp place(%{"cell" => cell}, %{session: %{assigns: %{board: board}}}) do
    cond do
      result(board) != :open -> {:error, "the game is over"}
      turn(board) != "O" -> {:error, "it is not your turn"}
      not free?(board, cell) -> {:error, "cell #{cell} is taken"}
      true -> placed(Map.put(board, cell, "O"))
    end
  end

  defp placed(board),
    do: {:ok, "Placed. The board is now:\n" <> show(board), assigns: %{board: board}}

  @doc "Whose turn it is."
  @spec turn(board()) :: String.t()
  def turn(board), do: if(rem(map_size(board), 2) == 0, do: "X", else: "O")

  @doc "Whether there is such a cell, and nobody has it."
  @spec free?(board(), integer()) :: boolean()
  def free?(board, cell), do: cell in 1..9 and not is_map_key(board, cell)

  @doc "How the game stands."
  @spec result(board()) :: {:won, String.t()} | :draw | :open
  def result(board) do
    winner = Enum.find(["X", "O"], fn mark -> Enum.any?(@lines, &all?(board, &1, mark)) end)

    cond do
      winner -> {:won, winner}
      map_size(board) == 9 -> :draw
      true -> :open
    end
  end

  defp all?(board, line, mark), do: Enum.all?(line, &(board[&1] == mark))

  @doc "The board as text. A free cell shows its number."
  @spec show(board()) :: String.t()
  def show(board) do
    1..9
    |> Enum.map(&Map.get(board, &1, "#{&1}"))
    |> Enum.chunk_every(3)
    |> Enum.map_join("\n---+---+---\n", &(" " <> Enum.join(&1, " | ")))
  end
end
