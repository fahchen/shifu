defmodule Shifu.Model.OpenAI.Responses do
  @moduledoc """
  A provider for OpenAI's Responses API, using stateless input replay from the
  conversation stored by Shifu.

  Requests set `store` to `false`, so a model that reasons returns its encrypted
  reasoning without being asked, and it is sent back with the conversation. OpenAI
  still accepts `include: ["reasoning.encrypted_content"]`, but some models that don't
  reason refuse it. A service that wants it gets it from `:model_params`.

  The text of a refusal counts as text.

  `:finish_reason` is `"completed"`, or why the answer is incomplete:
  `"max_output_tokens"` or `"content_filter"`. The text of an incomplete one counts, but
  if it also asks for tools it is an error, `{:unfinished_answer, reason}`.
  """

  @behaviour Shifu.Model.Provider

  alias Shifu.Model.Conversation
  alias Shifu.Model.HTTP
  alias Shifu.Model.Request
  alias Shifu.Model.SSE

  # The model was cut off. Text is still of use, but a tool call may be incomplete.
  @cut_off ["max_output_tokens", "content_filter"]

  # OpenAI streams a summary. Others, such as DeepSeek, stream the reasoning itself.
  @reasoning ["response.reasoning_summary_text.delta", "response.reasoning_text.delta"]

  @impl Shifu.Model.Provider
  def init(opts), do: Request.init(opts, __MODULE__)

  @impl Shifu.Model.Provider
  def request(request, emit, opts) do
    with {:ok, headers, secrets} <- Request.headers(opts, &{"authorization", "Bearer #{&1}"}) do
      url = String.trim_trailing(opts.base_url, "/") <> "/responses"
      body = request |> body() |> JSON.encode_to_iodata!()

      state = %{
        events: %SSE{},
        text: [],
        reasoning: [],
        output: [],
        usage: nil,
        seen?: false,
        finish_reason: nil,
        error: nil
      }

      url
      |> HTTP.post(headers, body, opts.req_options, state, &read(&1, &2, emit, secrets))
      |> result(secrets)
    end
  end

  defp body(%{params: params, system: system, turns: turns, tools: tools}) do
    params
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> maybe_put("instructions", system)
    |> maybe_put("tools", if(tools == [], do: nil, else: Enum.map(tools, &tool/1)))
    |> Map.put("stream", true)
    |> Map.put("store", false)
    |> Map.put("input", input(turns))
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp tool(tool) do
    function = %{
      "type" => "function",
      "name" => tool.name,
      "parameters" =>
        if(tool.input_schema == %{},
          do: %{"type" => "object", "properties" => %{}},
          else: tool.input_schema
        ),
      "strict" => false
    }

    maybe_put(function, "description", tool.description)
  end

  defp input(turns), do: Enum.flat_map(turns, &turn/1)

  defp turn({:user, content}), do: [%{"role" => "user", "content" => content}]
  defp turn({:note, text}), do: [%{"role" => "user", "content" => text}]

  defp turn({:assistant, answer, results}) do
    output = replay_output(answer)

    results =
      for {tool, result} <- Enum.zip(answer.tools, results),
          do: %{"type" => "function_call_output", "call_id" => tool.id, "output" => result}

    Enum.concat([output, results])
  end

  defp replay_output(%{responses_output: output} = answer) when is_list(output) do
    if replay_matches?(output, answer) do
      output
    else
      rebuild_output(output, answer)
    end
  end

  defp replay_output(answer), do: fallback_output(answer)

  defp replay_matches?(output, answer),
    do: output_text(output) == (answer.text || "") and output_tools(output) == answer.tools

  defp rebuild_output(output, answer) do
    message =
      if answer.text,
        do: [
          %{
            "type" => "message",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => answer.text}]
          }
        ],
        else: []

    calls = replacement_calls(output, answer.tools)
    message_index = Enum.find_index(output, &(&1["type"] == "message"))
    calls_index = Enum.find_index(output, &(&1["type"] == "function_call"))
    items = replace_items(output, message_index, calls_index, message, calls)
    items = if message_index == nil, do: Enum.concat([message, items]), else: items
    if calls_index == nil, do: Enum.concat([items, calls]), else: items
  end

  defp replacement_calls(output, tools) do
    for tool <- tools do
      raw =
        Enum.find(output, &(&1["type"] == "function_call" and &1["call_id"] == tool.id)) || %{}

      maybe_put(
        %{
          "type" => "function_call",
          "call_id" => tool.id,
          "name" => tool.name,
          "arguments" => Conversation.text(tool.args)
        },
        "id",
        raw["id"]
      )
    end
  end

  defp replace_items(output, message_index, calls_index, message, calls) do
    Enum.flat_map(Enum.with_index(output), fn
      {%{"type" => "message"}, ^message_index} -> message
      {%{"type" => "message"}, _index} -> []
      {%{"type" => "function_call"}, ^calls_index} -> calls
      {%{"type" => "function_call"}, _index} -> []
      {item, _index} -> [item]
    end)
  end

  defp output_tools(output) do
    for %{"type" => "function_call", "call_id" => id, "name" => name, "arguments" => arguments} <-
          output,
        {:ok, %{} = args} <- [JSON.decode(arguments)],
        do: %{id: id, name: name, args: args}
  end

  # Nothing for an answer that says nothing.
  defp fallback_output(answer) do
    message = %{
      "type" => "message",
      "role" => "assistant",
      "content" => [%{"type" => "output_text", "text" => answer.text}]
    }

    calls =
      for tool <- answer.tools do
        %{
          "type" => "function_call",
          "call_id" => tool.id,
          "name" => tool.name,
          "arguments" => Conversation.text(tool.args)
        }
      end

    if answer.text, do: [message | calls], else: calls
  end

  defp read(piece, state, emit, secrets) do
    Request.read_sse(piece, state, &read_event(&1, &2, emit, secrets))
  end

  # This dispatch maps Responses stream variants into the canonical answer.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp read_event(event, state, emit, secrets) do
    case JSON.decode(event) do
      {:ok, %{"type" => type, "delta" => delta}}
      when type in ["response.output_text.delta", "response.refusal.delta"] and is_binary(delta) ->
        emit.({:text, delta})
        {:cont, %{state | text: [delta | state.text], seen?: true}}

      {:ok, %{"type" => type, "delta" => delta}}
      when type in @reasoning and is_binary(delta) ->
        emit.({:reasoning, delta})
        {:cont, %{state | reasoning: [delta | state.reasoning], seen?: true}}

      {:ok, %{"type" => "response.output_item.added", "output_index" => index, "item" => item}} ->
        {:cont, put_output(state, index, item)}

      {:ok, %{"type" => "response.output_item.done", "output_index" => index, "item" => item}} ->
        {:cont, put_output(state, index, item)}

      {:ok, %{"type" => "response.completed", "response" => response}} ->
        {:halt, complete(state, response, "completed")}

      {:ok,
       %{
         "type" => "response.incomplete",
         "response" => %{"incomplete_details" => %{"reason" => reason}} = response
       }}
      when reason in @cut_off ->
        {:halt, complete(state, response, reason)}

      {:ok, %{"type" => "response.incomplete", "response" => response}} ->
        {:halt,
         %{
           state
           | error: Request.service(response["incomplete_details"] || response["error"], secrets)
         }}

      {:ok, %{"type" => "response.failed", "response" => response}} ->
        {:halt, %{state | error: Request.service(response["error"] || response, secrets)}}

      {:ok, %{"type" => "error"} = error} ->
        {:halt, %{state | error: Request.service(error, secrets)}}

      {:ok, %{} = _event} ->
        {:cont, %{state | seen?: true}}

      _not_json ->
        {:halt, %{state | error: {:service, Request.error(event, secrets)}}}
    end
  end

  # The last event repeats the output, but may leave it empty.
  defp complete(state, response, reason) do
    output =
      case response["output"] do
        [_item | _more] = output ->
          output |> Enum.with_index() |> Enum.map(fn {item, index} -> {index, item} end)

        _none ->
          state.output
      end

    %{state | output: output, usage: response["usage"], seen?: true, finish_reason: reason}
  end

  defp put_output(state, index, item) do
    output = Enum.sort_by(List.keystore(state.output, index, 0, {index, item}), &elem(&1, 0))
    %{state | output: output, seen?: true}
  end

  defp result({:error, reason, %{finish_reason: nil}}, secrets),
    do: {:error, Request.reason(reason, secrets)}

  defp result({:ok, %{error: error}}, _secrets) when error != nil, do: {:error, error}
  defp result({:ok, %{seen?: false}}, _secrets), do: {:error, :not_a_stream}
  defp result({:ok, state}, secrets), do: finish(state, secrets)

  defp finish(%{finish_reason: nil}, _secrets), do: {:error, :cut_off}

  defp finish(%{finish_reason: finish_reason} = state, secrets) do
    %{output: indexed, text: text, reasoning: reasoning, usage: usage} = state
    output = Enum.map(indexed, &elem(&1, 1))
    text = IO.iodata_to_binary(Enum.reverse(text))
    text = if text == "", do: output_text(output), else: text

    with :ok <- usable(finish_reason, output),
         {:ok, tools} <- tools(output, secrets) do
      answer = %{
        text: if(text == "", do: nil, else: text),
        tools: tools,
        finish_reason: finish_reason,
        usage: usage
      }

      # Items that broke off are not sent back, only their text.
      answer =
        if output == [] or finish_reason in @cut_off,
          do: answer,
          else: Map.put(answer, :responses_output, output)

      answer =
        if reasoning == [],
          do: answer,
          else: Map.put(answer, :reasoning, IO.iodata_to_binary(Enum.reverse(reasoning)))

      {:ok, answer}
    end
  end

  defp usable(reason, output) do
    if reason in @cut_off and Enum.any?(output, &(&1["type"] == "function_call")),
      do: {:error, {:unfinished_answer, reason}},
      else: :ok
  end

  defp tools(output, secrets) do
    calls = Enum.filter(output, &(is_map(&1) and &1["type"] == "function_call"))

    if valid_calls?(calls) do
      case Enum.reduce_while(calls, {:ok, []}, &add_tool(&1, &2, secrets)) do
        {:ok, tools} -> {:ok, Enum.reverse(tools)}
        error -> error
      end
    else
      {:error, {:invalid_tool_call, nil, "invalid call id, name, or arguments"}}
    end
  end

  defp valid_calls?(calls) do
    ids = Enum.map(calls, & &1["call_id"])

    Enum.all?(calls, fn item ->
      is_binary(item["call_id"]) and item["call_id"] != "" and is_binary(item["name"]) and
        item["name"] != "" and is_binary(item["arguments"])
    end) and length(ids) == length(Enum.uniq(ids))
  end

  defp add_tool(item, {:ok, tools}, secrets) do
    case JSON.decode(item["arguments"]) do
      {:ok, %{} = args} ->
        {:cont, {:ok, [%{id: item["call_id"], name: item["name"], args: args} | tools]}}

      _invalid_json ->
        {:halt,
         {:error,
          {:invalid_tool_call, Request.hide(item["name"], secrets),
           Request.hide(item["arguments"], secrets)}}}
    end
  end

  defp output_text(output) do
    for %{"type" => "message", "content" => content} <- output,
        %{"type" => type} = part when type in ["output_text", "refusal"] <- content,
        into: "",
        do: part["text"] || part["refusal"]
  end
end
