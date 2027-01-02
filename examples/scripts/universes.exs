# Ask something, get three answers from three forks, and go on with the one you like. The other
# two have never happened then. This asks DeepSeek, which charges for it, three times for each
# question:
#
#     DEEPSEEK_API_KEY=... mix run scripts/universes.exs
#
# It begins with the choice between English and Chinese.
#
# SHIFU_MODEL is the model to ask, `deepseek-flash` without it.

defmodule Shifu.Examples.UniversesChat do
  @moduledoc "Takes questions at the terminal, and has the person choose between the answers."

  alias Shifu.Examples.Universes

  # The keys of `styles` are what the person types to choose an answer.
  @words %{
    "1" => %{
      language: "English",
      styles: %{"a" => "down-to-earth", "b" => "poetic", "c" => "crazy"},
      ask: "\nYou, or q to quit: ",
      thinking: "Three universes are thinking ...",
      broke: "This universe broke: ",
      pick: "\nGo on in a, b or c, or in none (n)? ",
      none: "As if you had never asked.",
      failed: "That didn't work: ",
      bye: "\nBye."
    },
    "2" => %{
      language: "Chinese",
      styles: %{"a" => "务实", "b" => "诗意", "c" => "疯狂"},
      ask: "\n你（q 退出）：",
      thinking: "三个宇宙在想 ...",
      broke: "这个宇宙坏掉了：",
      pick: "\n接着走哪个：a、b、c，还是都不要（n）？",
      none: "就当你没问过。",
      failed: "没成功：",
      bye: "\n再见。"
    }
  }

  @type words :: %{
          language: String.t(),
          styles: %{String.t() => String.t()},
          ask: String.t(),
          thinking: String.t(),
          broke: String.t(),
          pick: String.t(),
          none: String.t(),
          failed: String.t(),
          bye: String.t()
        }

  @spec choose_language() :: words() | :quit
  def choose_language do
    case read("1  English\n2  中文\n[1] [2] [q] ") do
      "q" -> :quit
      key -> @words[key] || choose_language()
    end
  end

  @spec await_ready(Shifu.session()) :: :ok
  def await_ready(session) do
    unless Shifu.status(session).state == :ready do
      Process.sleep(5)
      await_ready(session)
    end

    :ok
  end

  @spec ask(Shifu.session(), words(), pos_integer()) :: :ok
  def ask(session, words, round \\ 1) do
    case read(words.ask) do
      "q" ->
        say(words.bye)

      "" ->
        ask(session, words, round)

      text ->
        say(words.thinking)

        case one_round(session, words, round, text) do
          :ok -> ask(session, words, round + 1)
          {_refused, reason} -> say("#{words.failed}#{inspect(reason)}")
        end
    end
  end

  defp one_round(session, words, round, text) do
    with {:ok, from} <- Universes.split(session, round, text, Map.values(words.styles)) do
      session
      |> answers(round, map_size(words.styles), %{}, %{})
      |> choose(session, words, from)
    end
  end

  # `forks` has the style of each fork by the number of its call, and `answers` has the forks
  # that are done, by their style.
  defp answers(_session, _round, count, _forks, answers) when map_size(answers) == count,
    do: answers

  defp answers(id, round, count, forks, answers) do
    receive do
      {:shifu, ^id, {:entry, %{line: "main"} = entry}} ->
        {forks, answers} = note(entry, round, forks, answers)
        answers(id, round, count, forks, answers)

      {:shifu, ^id, _other} ->
        answers(id, round, count, forks, answers)
    after
      180_000 -> raise "The model did not answer"
    end
  end

  # Entries of anything else than the forks of this round change nothing.
  defp note(%{type: :call_requested} = entry, round, forks, answers) do
    case entry.data.source do
      {:app, {^round, style}} -> {Map.put(forks, entry.number, style), answers}
      _other -> {forks, answers}
    end
  end

  defp note(%{type: :call_finished, data: data}, _round, forks, answers) do
    {line, number} = data.call_id

    case forks do
      %{^number => style} when line == "main" ->
        {forks, Map.put(answers, style, {"#{number}", data.outcome, data.value})}

      _other ->
        {forks, answers}
    end
  end

  defp note(_entry, _round, forks, answers), do: {forks, answers}

  defp choose(answers, session, words, from) do
    for {key, style} <- words.styles,
        do: say("\n[#{key}] #{style}\n#{text(answers[style], words)}")

    pick(answers, session, words, from)
  end

  defp text({_line, :ok, answer}, _words), do: answer
  defp text({_line, _outcome, reason}, words), do: "#{words.broke}#{inspect(reason)}"

  defp pick(answers, session, words, from) do
    key = read(words.pick)

    case answers[words.styles[key]] do
      {line, :ok, _answer} -> Universes.adopt(session, line)
      # `read/1` says `q` at the end of the input.
      nil when key in ["n", "q"] -> forget(session, words, from)
      _typo_or_broken -> pick(answers, session, words, from)
    end
  end

  defp forget(session, words, from) do
    with :ok <- Shifu.rewind(session, {:none, from}, from), do: say(words.none)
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

words = UniversesChat.choose_language()
if words == :quit, do: System.halt(0)

system = """
Each message of the user ends with a style. Answer in that style, in #{words.language}, in
at most three sentences of plain text. Don't name the style.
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
:ok = UniversesChat.ask(session, words)
:ok = Shifu.close_session(session)
