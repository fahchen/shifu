defmodule Shifu.Model.Anthropic do
  @moduledoc """
  A provider for the Anthropic Messages API.

      provider: {Shifu.Model.Anthropic, base_url: "https://api.anthropic.com/v1",
                 api_key: &MyApp.Secrets.anthropic_key/0}

  The `:api_key` and function-valued `:headers` options are thunks so secrets do
  not appear in session configuration. `:max_tokens` defaults to 4096.

  ## Answers that end early

  `:finish_reason` is the `stop_reason` of the service. With `"max_tokens"`,
  `"model_context_window_exceeded"` and `"refusal"` the text counts, but an answer that
  also asks for tools is an error, `{:unfinished_answer, reason}`. After
  `"schema_enforcement_failed"` there is nothing to use, so it is always one.
  """

  @behaviour Shifu.Model.Provider

  alias Shifu.Model.Conversation
  alias Shifu.Model.HTTP
  alias Shifu.Model.Request
  alias Shifu.Model.SSE

  @defaults [headers: [], anthropic_version: "2023-06-01", max_tokens: 4096]

  # The model was cut off or refused. Text is still of use, but its tools must not run.
  @cut_off ["max_tokens", "model_context_window_exceeded", "refusal"]

  # The service says to throw the answer away.
  @given_up ["schema_enforcement_failed"]

  @impl Shifu.Model.Provider
  def init(opts) do
    opts = Request.init(opts, __MODULE__, @defaults)

    cond do
      not (is_binary(opts.anthropic_version) and opts.anthropic_version != "") ->
        raise ArgumentError, ":anthropic_version has to be a nonempty string"

      not (is_integer(opts.max_tokens) and opts.max_tokens > 0) ->
        raise ArgumentError, ":max_tokens has to be a positive integer"

      true ->
        opts
    end
  end

  @impl Shifu.Model.Provider
  def request(request, emit, opts) do
    with {:ok, headers, secrets} <- Request.headers(opts, &{"x-api-key", &1}) do
      url = String.trim_trailing(opts.base_url, "/") <> "/messages"
      headers = [{"anthropic-version", opts.anthropic_version} | headers]
      body = request |> body(opts.max_tokens) |> JSON.encode_to_iodata!()

      state = %{
        events: %SSE{},
        blocks: %{},
        order: [],
        open: MapSet.new(),
        usage: nil,
        stop_reason: nil,
        seen?: false,
        stopped?: false,
        error: nil
      }

      url
      |> HTTP.post(headers, body, opts.req_options, state, &read(&1, &2, emit, secrets))
      |> result(secrets)
    end
  end

  defp body(request, max_tokens) do
    params = Map.new(request.params, fn {key, value} -> {to_string(key), value} end)
    tools = Enum.map(request.tools, &tool/1)

    %{"max_tokens" => max_tokens}
    |> Map.merge(params)
    |> Map.put("messages", messages(request))
    |> maybe_put("system", request.system)
    |> maybe_put("tools", if(tools == [], do: nil, else: tools))
    |> Map.put("stream", true)
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp tool(tool) do
    input_schema = if tool.input_schema == %{}, do: %{"type" => "object"}, else: tool.input_schema

    Map.reject(
      %{"name" => tool.name, "description" => tool.description, "input_schema" => input_schema},
      fn {_key, value} -> is_nil(value) end
    )
  end

  defp messages(%{turns: turns}), do: Enum.flat_map(turns, &message/1)
  defp message({:user, content}), do: [%{"role" => "user", "content" => content}]
  defp message({:note, text}), do: [%{"role" => "user", "content" => text}]

  defp message({:assistant, answer, results}) do
    content = answer |> assistant_content(answer[:anthropic_content]) |> Enum.reject(&blank?/1)

    tool_results =
      for {tool, result} <- Enum.zip(answer.tools, results),
          do: %{"type" => "tool_result", "tool_use_id" => tool.id, "content" => result}

    # The model may say nothing, most often after a tool. The service refuses a
    # conversation with an empty message in it, so there is none for such an answer.
    for {role, [_block | _more] = content} <- [{"assistant", content}, {"user", tool_results}],
        do: %{"role" => role, "content" => content}
  end

  # The service sends such blocks, but doesn't take them back.
  defp blank?(%{"type" => "text", "text" => text}), do: String.trim(text) == ""
  defp blank?(_block), do: false

  defp assistant_content(answer, native) when is_list(native) do
    native_tools =
      for %{"type" => "tool_use", "id" => id, "name" => name, "input" => args} <- native,
          do: %{id: id, name: name, args: args}

    if block_text(native, "text") == answer.text and native_tools == answer.tools do
      native
    else
      rewrite_content(native, answer.text, answer.tools)
    end
  end

  defp assistant_content(answer, _native), do: canonical_content(answer.text, answer.tools)

  defp rewrite_content(native, text, tools) do
    {content, text?, tools} =
      Enum.reduce(native, {[], false, tools}, fn
        %{"type" => "text"}, {content, false, tools} ->
          {if(text, do: [%{"type" => "text", "text" => text} | content], else: content), true,
           tools}

        %{"type" => "text"}, {content, true, tools} ->
          {content, true, tools}

        %{"type" => "tool_use"}, {content, text?, [tool | tools]} ->
          {[tool_block(tool) | content], text?, tools}

        %{"type" => "tool_use"}, {content, text?, []} ->
          {content, text?, []}

        block, {content, text?, tools} ->
          {[block | content], text?, tools}
      end)

    content = Enum.reverse(content)

    content =
      if not is_nil(text) and not text?,
        do: Enum.concat([content, [%{"type" => "text", "text" => text}]]),
        else: content

    Enum.concat([content, Enum.map(tools, &tool_block/1)])
  end

  defp canonical_content(text, tools),
    do:
      Enum.concat([
        if(text, do: [%{"type" => "text", "text" => text}], else: []),
        Enum.map(tools, &tool_block/1)
      ])

  defp tool_block(tool),
    do: %{"type" => "tool_use", "id" => tool.id, "name" => tool.name, "input" => tool.args}

  defp read(piece, state, emit, secrets) do
    Request.read_sse(piece, state, &read_event(&1, &2, emit, secrets))
  end

  # This dispatch maps the provider's distinct stream events to shared answer state.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp read_event(event, state, emit, secrets) do
    case JSON.decode(event) do
      {:ok, %{"type" => "message_start", "message" => message}} ->
        {:cont, %{state | usage: message["usage"], seen?: true}}

      {:ok, %{"type" => "content_block_start", "index" => i, "content_block" => block}} ->
        state = put_block(state, i, block)

        outputs =
          case block do
            %{"type" => "text", "text" => text} when text != "" -> [{:text, text}]
            %{"type" => "thinking", "thinking" => text} when text != "" -> [{:reasoning, text}]
            _other -> []
          end

        Enum.each(outputs, emit)
        {:cont, %{state | open: MapSet.put(state.open, i)}}

      {:ok, %{"type" => "content_block_delta", "index" => i, "delta" => delta}} ->
        {state, output} = add_delta(state, i, delta)
        if output, do: emit.(output)
        {:cont, state}

      {:ok, %{"type" => "content_block_stop", "index" => i}} ->
        {:cont, %{state | open: MapSet.delete(state.open, i)}}

      {:ok, %{"type" => "message_delta", "delta" => delta} = event} ->
        usage =
          if(event["usage"], do: Map.merge(state.usage || %{}, event["usage"]), else: state.usage)

        {:cont, %{state | stop_reason: delta["stop_reason"] || state.stop_reason, usage: usage}}

      {:ok, %{"type" => "message_stop"}} ->
        {:halt, %{state | stopped?: true}}

      {:ok, %{"type" => "error", "error" => error}} ->
        {:halt, %{state | error: {:service, Request.hide(error, secrets)}}}

      {:ok, _event} ->
        {:cont, state}

      _invalid_event ->
        {:halt, %{state | error: {:service, Request.error(event, secrets)}}}
    end
  end

  defp add_delta(state, i, %{"type" => "text_delta", "text" => text}) do
    state = update_block(state, i, &Map.update(&1, "text", text, fn old -> old <> text end))
    {state, {:text, text}}
  end

  defp add_delta(state, i, %{"type" => "thinking_delta", "thinking" => text}) do
    state = update_block(state, i, &Map.update(&1, "thinking", text, fn old -> old <> text end))
    {state, {:reasoning, text}}
  end

  defp add_delta(state, i, %{"type" => "signature_delta", "signature" => signature}),
    do: {update_block(state, i, &Map.put(&1, "signature", signature)), nil}

  # The first piece is always empty. A tool without arguments gets no other, and keeps
  # the empty input its block started with.
  defp add_delta(state, _i, %{"type" => "input_json_delta", "partial_json" => ""}),
    do: {state, nil}

  defp add_delta(state, i, %{"type" => "input_json_delta", "partial_json" => json}) do
    block = Map.get(state.blocks, i, %{"type" => "tool_use", "input" => %{}})
    updated = Map.update(block, "partial_json", json, &(&1 <> json))
    {put_block(state, i, updated), nil}
  end

  defp add_delta(state, _i, _delta), do: {state, nil}

  defp put_block(state, i, block) do
    order = if Map.has_key?(state.blocks, i), do: state.order, else: [i | state.order]
    %{state | blocks: Map.put(state.blocks, i, block), order: order}
  end

  defp update_block(state, i, fun), do: put_block(state, i, fun.(Map.get(state.blocks, i, %{})))
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp result({:error, reason, state}, secrets) do
    if state.stopped?, do: finish(state, secrets), else: {:error, Request.reason(reason, secrets)}
  end

  defp result({:ok, %{error: error}}, _secrets) when error != nil,
    do: {:error, error}

  defp result({:ok, %{seen?: false}}, _secrets), do: {:error, :not_a_stream}
  defp result({:ok, state}, secrets), do: finish(state, secrets)

  defp finish(%{stopped?: false}, _secrets), do: {:error, :cut_off}

  defp finish(state, secrets) do
    if state.open != MapSet.new() or state.stop_reason == nil,
      do: {:error, :cut_off},
      else: finish_blocks(state, secrets)
  end

  defp finish_blocks(state, secrets) do
    raw_blocks = Enum.map(Enum.reverse(state.order), &Map.fetch!(state.blocks, &1))

    with {:ok, blocks} <- complete_blocks(raw_blocks, [], secrets),
         {:ok, tools} <- tools(blocks, [], %{}, secrets),
         :ok <- usable(state.stop_reason, tools) do
      {:ok,
       %{
         text: present(block_text(blocks, "text")),
         reasoning: present(block_text(blocks, "thinking")),
         tools: tools,
         finish_reason: state.stop_reason,
         usage: state.usage,
         anthropic_content: blocks
       }}
    end
  end

  defp tools([], tools, _ids, _secrets), do: {:ok, Enum.reverse(tools)}

  defp tools([%{"type" => "tool_use"} = block | rest], tools, ids, secrets) do
    id = block["id"]
    name = block["name"]
    args = block["input"]

    cond do
      not is_binary(id) or id == "" or not is_binary(name) or name == "" ->
        {:error, {:invalid_tool_call, Request.hide(name, secrets), "missing tool id or name"}}

      Map.has_key?(ids, id) ->
        {:error, {:invalid_tool_call, Request.hide(name, secrets), "duplicate tool id"}}

      not is_map(args) ->
        {:error,
         {:invalid_tool_call, Request.hide(name, secrets),
          Request.hide(Conversation.text(args), secrets)}}

      true ->
        tools(
          rest,
          [%{id: id, name: name, args: args} | tools],
          Map.put(ids, id, true),
          secrets
        )
    end
  end

  defp tools([_block | rest], tools, ids, secrets), do: tools(rest, tools, ids, secrets)

  defp complete_blocks([], blocks, _secrets), do: {:ok, Enum.reverse(blocks)}

  defp complete_blocks(
         [%{"type" => "tool_use", "partial_json" => json} = block | rest],
         blocks,
         secrets
       ) do
    case JSON.decode(json) do
      {:ok, input} when is_map(input) ->
        complete_blocks(
          rest,
          [
            block |> Map.put("input", input) |> Map.delete("partial_json") | blocks
          ],
          secrets
        )

      _invalid_json ->
        {:error,
         {:invalid_tool_call, Request.hide(block["name"], secrets), Request.hide(json, secrets)}}
    end
  end

  defp complete_blocks([block | rest], blocks, secrets),
    do: complete_blocks(rest, [block | blocks], secrets)

  defp block_text(blocks, key),
    do:
      blocks
      |> Enum.flat_map(&if(is_binary(&1[key]), do: [&1[key]], else: []))
      |> IO.iodata_to_binary()

  defp present(""), do: nil
  defp present(text), do: text

  defp usable(reason, tools)
       when reason in @given_up or (reason in @cut_off and tools != []),
       do: {:error, {:unfinished_answer, reason}}

  defp usable(_reason, _tools), do: :ok
end
