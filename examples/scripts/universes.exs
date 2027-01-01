# Ask something, get three answers from three forks, and go on with the one you like. The other
# two have never happened then. This asks DeepSeek, which charges for it, three times for each
# question:
#
#     DEEPSEEK_API_KEY=... mix run scripts/universes.exs
#
# SHIFU_MODEL is the model to ask, `deepseek-flash` without it.

defmodule Shifu.Examples.UniversesChat do
  @moduledoc "Takes questions at the terminal, and has the person choose between the answers."

  alias Shifu.Examples.Universes

  @styles %{"a" => "down-to-earth", "b" => "poetic", "c" => "crazy"}

  @spec await_ready(Shifu.session()) :: :ok
  def await_ready(session) do
    unless Shifu.status(session).state == :ready do
      Process.sleep(5)
      await_ready(session)
    end

    :ok
  end

  @spec ask(Shifu.session(), pos_integer()) :: :ok
  def ask(session, round \\ 1) do
    case read("\nYou, or q to quit: ") do
      "q" ->
        say("\nBye.")

      "" ->
        ask(session, round)

      text ->
        say("Three universes are thinking ...")
        {:ok, from} = Universes.split(session, round, text, Map.values(@styles))

        session |> answers(round, %{}, %{}) |> choose(session, from)
        ask(session, round + 1)
    end
  end

  # `lines` has the style of each fork by its name, and `answers` has the forks that are done,
  # by their style.
  defp answers(_session, _round, _lines, answers) when map_size(answers) == map_size(@styles),
    do: answers

  defp answers(id, round, lines, answers) do
    receive do
      {:shifu, ^id, {:entry, %{line: "main", type: :call_requested} = entry}} ->
        {:app, {^round, style}} = entry.data.source
        answers(id, round, Map.put(lines, "#{entry.number}", style), answers)

      {:shifu, ^id, {:entry, %{line: "main", type: :call_finished, data: data}}} ->
        {"main", number} = data.call_id
        line = "#{number}"
        answer = {line, data.outcome, data.value}
        answers(id, round, lines, Map.put(answers, lines[line], answer))

      {:shifu, ^id, _other} ->
        answers(id, round, lines, answers)
    after
      180_000 -> raise "The model did not answer"
    end
  end

  defp choose(answers, session, from) do
    for {key, style} <- @styles, do: say("\n[#{key}] #{style}\n#{text(answers[style])}")
    pick(answers, session, from)
  end

  defp text({_line, :ok, answer}), do: answer
  defp text({_line, _outcome, reason}), do: "This universe broke: #{inspect(reason)}"

  defp pick(answers, session, from) do
    case answers[@styles[read("\nGo on in a, b or c, or in none (n)? ")]] do
      {line, :ok, _answer} ->
        :ok = Universes.adopt(session, line)

      _none ->
        :ok = Shifu.rewind(session, {:none, from}, from)
        say("As if you had never asked.")
    end
  end

  defp read(prompt) do
    case IO.gets(prompt) do
      line when is_binary(line) -> String.trim(line)
      _end_of_input -> "q"
    end
  end

  # The person is at the terminal.
  # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
  defp say(text), do: IO.puts(text)
end

alias Shifu.Examples.UniversesChat
alias Shifu.Plugins.Model.OpenAI
alias Shifu.Plugins.Secrets
alias Shifu.Tape

System.get_env("DEEPSEEK_API_KEY") || raise "DEEPSEEK_API_KEY isn't set"

system = """
Each message of the user ends with a style. Answer in that style, in the language of the
user, in at most three sentences of plain text. Don't name the style.
"""

{:ok, server} = Tape.Memory.start_link([])

{:ok, session} =
  Shifu.start_session(
    id: "universes",
    tape: {Tape.Memory, server: server},
    plugins:
      Shifu.Plugins.default(
        provider:
          {OpenAI, base_url: "https://api.deepseek.com", api_key: Secrets.secret("deepseek")},
        system: system,
        model_params: %{model: System.get_env("SHIFU_MODEL", "deepseek-flash")},
        plugins: [{Secrets, secrets: %{"deepseek" => {:env, "DEEPSEEK_API_KEY"}}}]
      )
  )

:ok = Shifu.subscribe(session)
:ok = UniversesChat.await_ready(session)
:ok = UniversesChat.ask(session)
:ok = Shifu.close_session(session)
