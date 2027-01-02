defmodule Shifu.Examples.UniversesTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Examples.Universes
  alias Shifu.Plugins.DefaultLoop

  # A model that answers with all that it was told.
  setup context do
    model = fn _args, %{session: %{assigns: %{messages: messages}}} ->
      told = for %{role: :user, content: content} <- messages, do: content
      {:ok, %{text: Enum.join(told, " | "), tools: []}}
    end

    %{session: start(context, plugins: [DefaultLoop], toolbox: %{"model" => [run: model]})}
  end

  # The name of each fork and its answer, by its style.
  defp split(context, id, text, styles) do
    {:ok, from} = Universes.split(context.session, id, text, styles)
    await(fn -> Enum.count(answers(context, id)) == length(styles) end)
    {from, answers(context, id)}
  end

  defp answers(context, id) do
    entries = entries(context)

    for %{type: :call_requested, number: number, data: %{source: {:app, {^id, style}}}} <- entries,
        %{line: "main", type: :call_finished, data: %{call_id: {"main", ^number}} = data} <-
          entries,
        into: %{},
        do: {style, {"#{number}", data.value}}
  end

  defp messages(context), do: Map.get(Shifu.status(context.session).assigns, :messages, [])

  defp await_closed(context, line),
    do: await(fn -> Shifu.status(context.session, line: line) == {:rejected, :fork_closed} end)

  test "each fork is asked in its style, and knows nothing of the others", context do
    {_from, answers} = split(context, "q1", "Name it", ["plain", "poetic"])

    assert %{
             "plain" => {_line, "Name it\n\nStyle: plain"},
             "poetic" => {_other, "Name it\n\nStyle: poetic"}
           } =
             answers
  end

  test "the main line goes on with what was chosen, and the others are closed", context do
    {_from, %{"poetic" => {poetic, _answer}, "plain" => {plain, _other}}} =
      split(context, "q1", "Name it", ["plain", "poetic"])

    assert Universes.adopt(context.session, poetic) == :ok
    :ok = await_idle(context)

    assert [%{role: :user, content: "Name it\n\nStyle: poetic"}, %{role: :assistant}] =
             messages(context)

    for line <- [poetic, plain], do: await_closed(context, line)

    assert {_from, %{"plain" => {_line, "Name it\n\nStyle: poetic | Shorter\n\nStyle: plain"}}} =
             split(context, "q2", "Shorter", ["plain"])
  end

  test "going back to before the question leaves nothing of it", context do
    {from, answers} = split(context, "q1", "Name it", ["plain", "poetic"])

    assert Shifu.rewind(context.session, "none", from) == :ok
    :ok = await_idle(context)
    assert messages(context) == []

    for {_style, {line, _answer}} <- answers do
      await_closed(context, line)
      assert Universes.adopt(context.session, line) == {:rejected, :fork_closed}
    end
  end

  test "says so if there is no Session to ask" do
    assert {:error, _reason} = Universes.split("universes-nobody-started", "q1", "Name it", ["a"])
  end
end
