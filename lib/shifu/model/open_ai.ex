defmodule Shifu.Model.OpenAI do
  @moduledoc """
  A provider for services with the chat completions API of OpenAI.

  Many others have it as well, such as Ollama, llama.cpp, vLLM and DeepSeek.

      provider: {Shifu.Model.OpenAI, base_url: "http://localhost:11434/v1"}

      provider:
        {Shifu.Model.OpenAI,
         base_url: "https://api.openai.com/v1", api_key: &MyApp.Secrets.openai_key/0}

  ## Options

    * `:base_url` - where the API is, up to and including the version. Required.
    * `:api_key` - a function that returns the key. A key itself is refused,
      because options show up in the log when a process crashes.
    * `:headers` - more headers as `{name, value}`, or a function that returns them
      if they are secret
    * `:req_options` - options for `Req`, which sends the requests. See
      `Shifu.Model.HTTP` for what is different by default. Some examples:

          # Answers have to go on within a minute, not ten
          [receive_timeout: 60_000]
          # More than 50 requests at a time
          [finch: [size: 200]]
          # A proxy, and a certificate of your own
          [finch: [conn_opts: [
            proxy: {:http, "proxy.local", 8080, []},
            transport_opts: [cacertfile: "ca.pem"]
          ]]]

  ## Parameters

  The arguments of the request are sent as they are, such as `model`,
  `temperature`, `tool_choice` or what only one service knows. An argument that is
  `nil` is left out, which also works for `stream_options`: it asks for the number
  of tokens, and very few services refuse it. `messages` and `stream` can't be
  changed.

  ## Answers

  An answer has these keys besides `:text` and `:tools`:

    * `:finish_reason` - as the service says it. `"length"` means that the text was
      cut short.
    * `:usage` - the number of tokens, if the service tells
    * `:extra` - what the service may want back, see `Shifu.Model.OpenAI.Answer`. It
      is sent along with the conversation, also after a change to another
      service, which may refuse it.

  ## Errors

    * `{:http_status, status, error}` - the service refused the request
    * `{:service, error}` - it gave up in the middle of the answer
    * `{:connection, reason}` - with the reason `:timeout` if nothing came for too long
    * `:cut_off` - the answer ended too early
    * `:not_a_stream` - there was an answer, but no events. The `:base_url` may be
      wrong.
    * `{:unfinished_answer, finish_reason}` and `{:invalid_tool_call, name,
      arguments}` - the model didn't finish, or wrote something that isn't JSON
    * `:invalid_api_key` - the function returned nothing that can be a key

  If a function for a secret breaks, the error names the exception, but not its
  message.

  The key is removed from what the service says, should it repeat it.
  """

  @behaviour Shifu.Model.Provider

  alias Shifu.Model.Conversation
  alias Shifu.Model.HTTP
  alias Shifu.Model.OpenAI.Answer
  alias Shifu.Model.SSE

  @defaults [
    base_url: nil,
    api_key: nil,
    headers: [],
    req_options: []
  ]

  # Longer error messages are cut. They are written to the Tape.
  @max_error 2_000

  # A shorter key is a placeholder such as "ollama", which may well be part of a
  # message.
  @min_secret 8

  # Only names go into the messages.
  @impl Shifu.Model.Provider
  def init(opts) do
    unknown = Keyword.keys(opts) -- Keyword.keys(@defaults)
    opts = @defaults |> Keyword.merge(opts) |> Map.new()

    cond do
      unknown != [] ->
        raise ArgumentError, "unknown options for Shifu.Model.OpenAI: #{inspect(unknown)}"

      not (is_binary(opts.base_url) and opts.base_url =~ ~r{\Ahttps?://}) ->
        raise ArgumentError, "Shifu.Model.OpenAI needs a :base_url with http:// or https://"

      opts.api_key != nil and not is_function(opts.api_key, 0) ->
        raise ArgumentError, ":api_key has to be a function that returns the key"

      true ->
        _request = HTTP.new(opts.req_options)
        opts
    end
  end

  @impl Shifu.Model.Provider
  def request(request, emit, opts) do
    with {:ok, headers, secrets} <- headers(opts) do
      url = String.trim_trailing(opts.base_url, "/") <> "/chat/completions"
      body = request |> body() |> JSON.encode_to_iodata!()
      state = %{events: %SSE{}, answer: %Answer{}, seen?: false, error: nil}

      url
      |> HTTP.post(headers, body, opts.req_options, state, &read(&1, &2, emit, secrets))
      |> result(secrets)
    end
  end

  # Returns the values that must not show up in errors as well.
  defp headers(%{api_key: api_key, headers: headers}) do
    {more, secrets} =
      if is_function(headers, 0) do
        more = secret(":headers", headers)
        {more, for({_name, value} <- more, do: value)}
      else
        {headers, []}
      end

    if api_key == nil do
      {:ok, more, secrets}
    else
      with {:ok, key} <- key(secret(":api_key", api_key)),
           do: {:ok, [{"authorization", "Bearer #{key}"} | more], [key | secrets]}
    end
  end

  defp key(key) when is_binary(key) do
    # One that was read from a file may end with a new line.
    key = String.trim(key)
    if key != "" and HTTP.header_value?(key), do: {:ok, key}, else: {:error, :invalid_api_key}
  end

  defp key(_no_text), do: {:error, :invalid_api_key}

  # What broke is written to the Tape, and the message may show the value, as that of
  # a match does.
  defp secret(option, function) do
    function.()
  rescue
    error ->
      message = "the function for #{option} broke with #{inspect(error.__struct__)}"
      reraise RuntimeError, [message: message], __STACKTRACE__
  end

  # Request

  defp body(%{params: params} = request) do
    tools = Enum.map(request.tools, &tool/1)

    %{"stream_options" => %{"include_usage" => true}}
    |> Map.merge(Map.new(params, fn {name, value} -> {to_string(name), value} end))
    |> Map.merge(if(tools == [], do: %{}, else: %{"tools" => tools}))
    |> Map.merge(%{"messages" => messages(request), "stream" => true})
    |> Map.reject(fn {_name, value} -> value == nil end)
  end

  defp tool(tool) do
    function = %{
      "name" => tool.name,
      "description" => tool.description,
      "parameters" => tool.input_schema
    }

    %{
      "type" => "function",
      "function" => Map.reject(function, fn {_key, value} -> value == nil end)
    }
  end

  defp messages(%{system: nil, turns: turns}), do: Enum.flat_map(turns, &message/1)

  defp messages(%{system: system} = request),
    do: [%{"role" => "system", "content" => system} | messages(%{request | system: nil})]

  defp message({:user, content}), do: [%{"role" => "user", "content" => content}]
  defp message({:note, text}), do: [%{"role" => "user", "content" => text}]

  defp message({:assistant, answer, results}) do
    message = Map.merge(answer[:extra] || %{}, %{"role" => "assistant", "content" => answer.text})

    results =
      for {tool, result} <- Enum.zip(answer.tools, results),
          do: %{"role" => "tool", "tool_call_id" => tool.id, "content" => result}

    [calls(message, answer.tools) | results]
  end

  # Only a message with tool calls may have no content.
  defp calls(message, []), do: Map.update!(message, "content", &(&1 || ""))

  defp calls(message, tools) do
    calls =
      for tool <- tools do
        function = %{"name" => tool.name, "arguments" => Conversation.text(tool.args)}

        Map.merge(tool[:extra] || %{}, %{
          "id" => tool.id,
          "type" => "function",
          "function" => function
        })
      end

    Map.put(message, "tool_calls", calls)
  end

  # Answer

  defp read(piece, state, emit, secrets) do
    {events, rest} = SSE.parse(state.events, piece)

    Enum.reduce_while(events, {:cont, %{state | events: rest}}, fn event, {:cont, state} ->
      case read_event(event, state, emit, secrets) do
        {:cont, state} -> {:cont, {:cont, state}}
        halt -> {:halt, halt}
      end
    end)
  end

  defp read_event("[DONE]", state, _emit, _secrets), do: {:halt, %{state | seen?: true}}

  defp read_event(event, state, emit, secrets) do
    case JSON.decode(event) do
      {:ok, %{"error" => error}} when error != nil ->
        {:halt, %{state | error: {:service, hide(error, secrets)}}}

      {:ok, %{} = chunk} ->
        {outputs, answer} = Answer.add(state.answer, chunk)
        Enum.each(outputs, emit)
        {:cont, %{state | answer: answer, seen?: true}}

      _not_json ->
        {:halt, %{state | error: {:service, error(event, secrets)}}}
    end
  end

  # The connection may break after everything is said.
  defp result({:error, reason, state}, secrets) do
    case Answer.finish(state.answer) do
      {:error, :cut_off} -> {:error, reason(reason, secrets)}
      result -> result
    end
  end

  defp result({:ok, %{error: nil, seen?: false}}, _secrets), do: {:error, :not_a_stream}
  defp result({:ok, %{error: nil, answer: answer}}, _secrets), do: Answer.finish(answer)
  defp result({:ok, %{error: error}}, _secrets), do: {:error, error}

  defp reason({:http_status, status, body}, secrets),
    do: {:http_status, status, error(body, secrets)}

  defp reason(reason, _secrets), do: reason

  # What the service says about an error, usually `{"error": {"message": ...}}`.
  defp error(body, secrets) do
    case JSON.decode(body) do
      {:ok, %{"error" => error}} -> hide(error, secrets)
      _other -> hide(Conversation.text(body), secrets)
    end
  end

  defp hide(%{} = error, secrets),
    do: Map.new(error, fn {key, value} -> {key, hide(value, secrets)} end)

  defp hide(list, secrets) when is_list(list), do: Enum.map(list, &hide(&1, secrets))

  defp hide(text, secrets) when is_binary(text) do
    secrets
    |> Enum.filter(&(byte_size(&1) >= @min_secret))
    |> Enum.reduce(text, &String.replace(&2, &1, "[secret]"))
    |> String.slice(0, @max_error)
  end

  defp hide(other, _secrets), do: other
end
