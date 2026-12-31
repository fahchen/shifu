defmodule Shifu.Examples.KeepUnclearTest do
  use Shifu.SessionCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Examples.KeepUnclear

  # Pays, checks the balance, and says what it was told last.
  defp model(_args, %{session: %{assigns: %{messages: messages}}}) do
    tools = for name <- ["pay", "balance"], do: %{name: name, args: %{}}
    said = List.last(messages).content

    if length(messages) == 1,
      do: {:ok, %{text: nil, tools: tools}},
      else: {:ok, %{text: inspect(said), tools: []}}
  end

  test "a Run waits until a person has looked", context do
    test = self()

    pay = fn _args, _context ->
      send(test, :paid)
      {:unknown, :no_answer}
    end

    session =
      start(context,
        plugins: [{KeepUnclear, tools: ["pay"]}, DefaultLoop],
        toolbox: %{
          "model" => [run: &model/2],
          "pay" => [run: pay],
          "balance" => [run: fn _args, _context -> {:unknown, :no_answer} end]
        }
      )

    :ok = send_and_wait(session, "m1", "pay the bill")
    await(fn -> match?(%{wait: {:unknown_outcome, [{"main", 5}]}}, Shifu.status(session)) end)
    assert Shifu.status(session).run != nil

    # Also after a restart: it comes from the Tape.
    crash(context)
    await(fn -> match?(%{wait: {:unknown_outcome, [{"main", 5}]}}, Shifu.status(session)) end)

    :ok = send_and_wait(session, "m2", "It was paid, go on.")
    await(fn -> List.last(types(context)) == :run_finished end)
    assert [_input, answer] = Enum.take(Shifu.status(session).assigns.messages, -2)
    assert answer.content.text == inspect("It was paid, go on.")
    assert_received :paid
    refute_received :paid
  end
end
