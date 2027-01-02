defmodule Shifu.Plugins.Model.OpenAI.Answer do
  @moduledoc """
  Puts together an answer from the chunks of the chat completions format.

  Services that call themselves compatible differ in details, so this is what
  counts:

    * An answer is complete once there is a `finish_reason`. What it says is only
      looked at to refuse an answer that broke off.
    * There are tool calls if there are any in the chunks, whatever the
      `finish_reason` says.
    * A tool call goes on in later chunks with the same `index`. A chunk with
      another `id` starts a new one, even under an index that was used before.
    * The text of a refusal counts as text.
    * Fields that some services want back in later requests are kept as `:extra`:
      `reasoning` and `reasoning_content` of the message, and whatever is unknown
      in a tool call.

  Not kept is what Mistral's models think, which comes as parts of the content.
  """

  use TypedStructor

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Provider

  typed_structor type_kind: :opaque do
    field :text, iodata(), default: []
    field :reasoning, %{optional(String.t()) => iodata()}, default: %{}
    field :tools, [map()], default: []
    field :finish_reason, String.t()
    field :usage, map()
  end

  @text ["content", "refusal"]
  @reasoning ["reasoning", "reasoning_content"]

  # The model was cut off. Text is still of use, but a tool call may be
  # incomplete without looking like it.
  @cut_off ["length", "content_filter"]

  # The service gave up. The first two are from vLLM, the others from DeepSeek.
  @given_up ["abort", "error", "insufficient_system_resource", "aborted"]

  @doc "Adds a chunk. Returns what is new for whoever follows the answer."
  @spec add(t(), map()) :: {[Provider.output()], t()}
  def add(%__MODULE__{} = answer, chunk) do
    answer = %{answer | usage: chunk["usage"] || answer.usage}

    # The last chunk may have no choices, just the usage. If a request asks for
    # several, the first one counts.
    case Enum.find(chunk["choices"] || [], &(&1["index"] in [0, nil])) do
      nil -> {[], answer}
      choice -> add_choice(answer, choice)
    end
  end

  defp add_choice(answer, choice) do
    delta = choice["delta"] || %{}
    text = for key <- @text, piece = text(delta[key]), do: piece
    reasoning = for key <- @reasoning, piece = text(delta[key]), do: {key, piece}

    answer = %{
      answer
      | text: [answer.text | text],
        reasoning: Enum.reduce(reasoning, answer.reasoning, &add_reasoning/2),
        tools: Enum.reduce(delta["tool_calls"] || [], answer.tools, &add_tool/2),
        finish_reason: choice["finish_reason"] || answer.finish_reason
    }

    # Some services send the same reasoning under both names.
    thoughts = for {_key, piece} <- Enum.take(reasoning, 1), do: {:reasoning, piece}
    {thoughts ++ Enum.map(text, &{:text, &1}), answer}
  end

  defp add_reasoning({key, piece}, all), do: Map.update(all, key, piece, &[&1 | piece])

  # Mistral sends a list of parts while the model thinks. Only the text is used.
  defp text([_part | _more] = parts) do
    parts |> Enum.map_join(&if(&1["type"] == "text", do: &1["text"], else: "")) |> present()
  end

  defp text(text), do: present(text)

  # Newest first.
  defp add_tool(chunk, tools) do
    case Enum.split_while(tools, &(not continues?(&1, chunk))) do
      {_all, []} -> [new_tool(chunk) | tools]
      {newer, [tool | older]} -> Enum.concat(newer, [continue(tool, new_tool(chunk)) | older])
    end
  end

  defp continues?(tool, %{} = chunk) do
    id = present(chunk["id"])
    chunk["index"] in [nil, tool.index] and (id == nil or tool.id in [nil, id])
  end

  defp new_tool(chunk) do
    function = chunk["function"] || %{}

    %{
      index: chunk["index"],
      id: present(chunk["id"]),
      name: present(function["name"]),
      arguments: [function["arguments"] || ""],
      extra: Map.drop(chunk, ["index", "id", "type", "function"])
    }
  end

  # Some services repeat the name in every chunk.
  defp continue(tool, more) do
    %{
      tool
      | id: tool.id || more.id,
        name: tool.name || more.name,
        arguments: [tool.arguments | more.arguments],
        extra: Map.merge(tool.extra, more.extra)
    }
  end

  defp present(""), do: nil
  defp present(value), do: value

  @doc "The answer, or why it is of no use."
  @spec finish(t()) :: {:ok, DefaultLoop.answer()} | {:error, term()}
  def finish(%__MODULE__{finish_reason: nil}), do: {:error, :cut_off}

  def finish(%__MODULE__{finish_reason: reason, tools: tools})
      when reason in @given_up or (reason in @cut_off and tools != []),
      do: {:error, {:unfinished_answer, reason}}

  def finish(%__MODULE__{} = answer) do
    with {:ok, tools} <- tools(Enum.reverse(answer.tools), []) do
      extra = Map.new(answer.reasoning, fn {key, text} -> {key, IO.iodata_to_binary(text)} end)

      answer = %{
        text: present(IO.iodata_to_binary(answer.text)),
        tools: tools,
        finish_reason: answer.finish_reason,
        usage: answer.usage
      }

      {:ok, put_extra(answer, extra)}
    end
  end

  defp tools([], done), do: {:ok, Enum.reverse(done)}

  defp tools([tool | more], done) do
    case arguments(IO.iodata_to_binary(tool.arguments)) do
      {:ok, %{} = args} when is_binary(tool.name) ->
        with :ok <- unique_id(tool, done) do
          finished = put_extra(%{name: tool.name, args: args}, tool.extra)
          tools(more, [put_id(finished, tool.id) | done])
        end

      {:ok, %{}} ->
        {:error, {:invalid_tool_call, nil, "missing tool name"}}

      _unusable ->
        {:error, {:invalid_tool_call, tool.name, "arguments are not a JSON object"}}
    end
  end

  # A tool without parameters may come without arguments.
  defp arguments(json), do: if(String.trim(json) == "", do: {:ok, %{}}, else: JSON.decode(json))

  # Results refer to the ID, so it has to be the only one. Without one,
  # Shifu.Plugins.Model.Conversation makes one up.
  defp unique_id(%{id: nil}, _done), do: :ok

  defp unique_id(%{id: id, name: name}, done) do
    if Enum.any?(done, &(&1[:id] == id)),
      do: {:error, {:invalid_tool_call, name, "duplicate tool id"}},
      else: :ok
  end

  defp put_id(tool, nil), do: tool
  defp put_id(tool, id), do: Map.put(tool, :id, id)

  defp put_extra(map, extra) when extra == %{}, do: map
  defp put_extra(map, extra), do: Map.put(map, :extra, extra)
end
