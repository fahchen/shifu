defmodule Shifu.Plugins.Model.Conversation do
  @moduledoc """
  Puts the conversation of `Shifu.Plugins.DefaultLoop` in the order that models expect.

  The loop keeps messages in the order they were written. Models are stricter:

    * Every tool call has exactly one result, right after the answer that asked
      for it. An input that arrived in between goes after the results.
    * What arrived while the model was asked goes after the answer, because the
      model had not seen it. Only a summary stays first.
    * If a call moved to the background and the model was told so, its result
      can't be a second result of the same call. It becomes a note.
    * The same goes for calls the model didn't ask for, such as those of plugins,
      and for results whose answer another plugin has removed.

  A result says what happened. Where that needs an explanation, the `note` of the
  message follows, so its words are up to the loop.

  What the model has seen stays as it was in later requests, so services can
  reuse what they computed for it. Only a summary changes that. The answers from
  before it that are still there say so with `before_summary: true`: what the model
  thought for them was about messages that are gone.
  """

  alias Shifu.Plugins.DefaultLoop

  @typedoc """
    * `{:user, content}` - text, or a list of maps for content with other parts
      such as images. Their format is up to the provider.
    * `{:note, text}` - something that happened, told by the application
    * `{:assistant, answer, results}` - an answer, with the result of each of its
      tools in the same order. Every tool has an `:id`.
  """
  @type message ::
          {:user, String.t() | [map(), ...]}
          | {:note, String.t()}
          | {:assistant, DefaultLoop.answer(), [String.t()]}

  @no_result "There is no result yet."

  @doc "The conversation as a list of messages."
  @spec messages([DefaultLoop.message()]) :: [message()]
  def messages(messages) do
    messages
    |> Enum.reduce([], &put_after_answer(mark(&1), &2))
    |> Enum.reverse()
    |> Enum.reduce(%{messages: [], answer: nil, tools: %{}}, &add/2)
    |> close()
    |> Enum.reverse()
  end

  defp mark(%{role: :assistant, before_summary: true} = message),
    do: put_in(message.content[:before_summary], true)

  defp mark(message), do: message

  # Newest first. Plugins may have added messages without a position.
  defp put_after_answer(%{role: :assistant, request: request} = answer, messages) do
    {unseen, seen} = Enum.split_while(messages, &unseen?(&1, request))
    Enum.concat(unseen, [answer | seen])
  end

  defp put_after_answer(message, messages), do: [message | messages]

  # A summary tells what came before, although its position may be later than that of
  # an answer that had to stay.
  defp unseen?(%{summary: true}, _request), do: false

  # A request and its answer are on the same line, with nothing of another one between.
  defp unseen?(message, {line, request}),
    do: match?(%{position: {^line, number}} when number > request, message)

  defp add(%{role: :user, content: content}, state),
    do: put_message(state, {:user, content(content)})

  defp add(%{role: :assistant, content: answer} = message, state) do
    # A plugin's own message has no position, but it may be the only one.
    position = message[:position]
    tools = with_ids(answer.tools, position)

    known =
      for {tool, index} <- Enum.with_index(tools, 1), into: %{}, do: {{position, index}, tool}

    %{
      state
      | messages: close(state),
        answer: %{answer: %{answer | tools: tools}, position: position, results: %{}, later: []},
        tools: Map.merge(state.tools, known)
    }
  end

  defp add(%{role: :tool, source: source} = message, state) do
    if asked_for?(state, source),
      do: put_in(state.answer.results[source], result(message)),
      else: put_message(state, {:note, note(message, state.tools[source])})
  end

  defp asked_for?(%{answer: %{position: position}, tools: tools}, {position, _index} = source),
    do: is_map_key(tools, source)

  defp asked_for?(_state, _source), do: false

  defp put_message(%{answer: nil} = state, message),
    do: %{state | messages: [message | state.messages]}

  defp put_message(state, message), do: update_in(state.answer.later, &[message | &1])

  defp close(%{messages: messages, answer: nil}), do: messages

  defp close(%{messages: messages, answer: %{answer: answer, position: position} = open}) do
    results =
      for {_tool, index} <- Enum.with_index(answer.tools, 1),
          do: Map.get(open.results, {position, index}, @no_result)

    Enum.concat(open.later, [{:assistant, answer, results} | messages])
  end

  # Services may leave out the ID, and the results refer to it.
  # They take letters, digits, `_` and `-`, and some no more than 40 of them. There is a
  # `/` in the name of some lines, which is longer the more forks they are in.
  defp with_ids(tools, position) do
    place = with {line, number} <- position, do: "#{short(line)}_#{number}_"

    for {tool, index} <- Enum.with_index(tools, 1),
        do: Map.put_new(tool, :id, "call_#{place}#{index}")
  end

  defp short(line) when byte_size(line) <= 16, do: String.replace(line, "/", "-")

  defp short(line) do
    hash = line |> :erlang.md5() |> Base.encode16(case: :lower)
    "x" <> binary_part(hash, 0, 15)
  end

  defp content(text) when is_binary(text), do: text(text)

  defp content([_part | _more] = parts),
    do: if(Enum.all?(parts, &is_map/1), do: parts, else: text(parts))

  defp content(other), do: text(other)

  defp note(message, tool) do
    call = if tool, do: "#{message.name} #{text(tool.args)}", else: message.name
    "Result of #{call}:\n#{result(message)}"
  end

  # What happened, and on a line of its own what the loop says that this means.
  defp result(%{content: content} = message) do
    case message[:note] do
      nil -> outcome(content)
      note -> "#{outcome(content)}\n#{note}"
    end
  end

  defp outcome({:running, note}), do: detail("Running", note)
  defp outcome({:ok, value}), do: text(value)
  # From the kernel. The text says what broke.
  defp outcome({:error, {:exit, text}}), do: detail("Error", text)

  defp outcome({:error, {:invalid_output, [_error | _more] = errors, returned}}),
    do: "Error: the output is wrong:\n#{lines(errors)}\nReturned value: #{text(returned)}"

  defp outcome({:error, reason}), do: detail("Error", reason)

  # From the loop, and from the kernel.
  defp outcome({:denied, reason}) when reason in [:unknown_tool, :not_registered],
    do: "Not done, there is no such tool."

  defp outcome({:denied, {:invalid_args, [_error | _more] = errors}}),
    do: "Not done, the arguments are wrong:\n#{lines(errors)}"

  # The note says it all.
  defp outcome({:denied, {:keeps_failing, _times}}), do: "Not done."
  defp outcome({:denied, reason}), do: detail("Not done, it was denied", reason)
  defp outcome({:result_denied, %{reason: reason}}), do: detail("The result was denied", reason)
  defp outcome({:cancelled, value}), do: detail("Cancelled", value)
  defp outcome({:unknown, reason}), do: detail("The outcome is unknown", reason)

  defp lines(errors), do: Enum.map_join(errors, "\n", &text/1)

  defp detail(what, nil), do: "#{what}."
  defp detail(what, detail), do: "#{what}: #{text(detail)}"

  @doc """
  A term as text for a model: text as it is, other data as JSON, and what JSON
  has no form for the way Elixir shows it.
  """
  @spec text(term()) :: String.t()
  def text(term) do
    if is_binary(term) and String.valid?(term), do: term, else: JSON.encode!(term)
  rescue
    _not_json in [Protocol.UndefinedError, ErlangError] ->
      inspect(term, limit: :infinity, printable_limit: :infinity)
  end
end
