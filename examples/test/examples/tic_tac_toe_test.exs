defmodule Shifu.Examples.TicTacToeTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Examples.TicTacToe
  alias Shifu.Plugins.DefaultLoop

  # A model that tries one cell after the other, one in each answer, and then says "done".
  defp play(context, board, cells) do
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      case Enum.at(cells, Enum.count(messages, &(&1.role == :tool))) do
        nil -> {:ok, %{text: "done", tools: []}}
        cell -> {:ok, %{text: nil, tools: [%{name: "place", args: %{"cell" => cell}}]}}
      end
    end

    session =
      start(context, plugins: [TicTacToe, DefaultLoop], toolbox: %{"model" => [run: model]})

    :ok = Shifu.assign(session, :board, board)
    {:ok, _ref} = Shifu.push(session, {:user, "Your turn"})
    await(fn -> Shifu.status(session).assigns[:conclusion] == "done" end)

    %{board: board, messages: messages} = Shifu.status(session).assigns
    {board, for(%{role: :tool, content: content} <- messages, do: content)}
  end

  test "the model moves once, and only to a free cell", context do
    {board, answers} = play(context, %{5 => "X"}, [5, 1, 2])

    assert board == %{5 => "X", 1 => "O"}
    assert [{:error, taken}, {:ok, "Placed." <> _board}, {:error, not_its_turn}] = answers
    assert taken =~ "cell 5 is taken"
    assert not_its_turn =~ "it is not your turn"
  end

  test "the model can't move once the game is over", context do
    won = %{1 => "X", 2 => "X", 3 => "X", 4 => "O", 5 => "O"}

    assert {^won, [{:error, over}]} = play(context, won, [6])
    assert over =~ "the game is over"
  end

  test "three in a line win" do
    for line <- [[1, 2, 3], [4, 5, 6], [7, 8, 9], [1, 4, 7], [2, 5, 8], [3, 6, 9]] do
      assert TicTacToe.result(Map.from_keys(line, "O")) == {:won, "O"}
    end

    for line <- [[1, 5, 9], [3, 5, 7]] do
      assert TicTacToe.result(Map.from_keys(line, "X")) == {:won, "X"}
    end
  end

  test "a full board without a line is a draw, and any other is open" do
    full = Map.new(Enum.zip(1..9, ~w(X O X X O O O X X)))

    assert TicTacToe.result(full) == :draw
    assert TicTacToe.result(Map.delete(full, 9)) == :open
    assert TicTacToe.result(%{}) == :open
  end

  test "a free cell shows its number" do
    assert TicTacToe.show(%{1 => "X", 5 => "O"}) == """
            X | 2 | 3
           ---+---+---
            4 | O | 6
           ---+---+---
            7 | 8 | 9\
           """
  end
end
