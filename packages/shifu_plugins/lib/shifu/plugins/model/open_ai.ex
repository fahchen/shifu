defmodule Shifu.Plugins.Model.OpenAI do
  @moduledoc """
  A provider for services with the chat completions API of OpenAI.

  Many others have it as well, such as Ollama, llama.cpp, vLLM and DeepSeek.

      provider: {Shifu.Plugins.Model.OpenAI, base_url: "http://localhost:11434/v1"}

      provider:
        {Shifu.Plugins.Model.OpenAI,
         base_url: "https://api.openai.com/v1", api_key: &MyApp.Secrets.openai_key/0}

  ## Options

    * `:base_url` - where the API is, up to and including the version. Required.
    * `:api_key` - a function that returns the key. A key itself is refused,
      because options show up in the log when a process crashes. Under
      `Shifu.Plugins.Model` it may be a reference such as `Shifu.Plugins.Secrets.secret("openai")`, see
      there.
    * `:headers` - more headers as `{name, value}`, or a function that returns them
      if they are secret. A value written into `authorization`, `x-api-key`,
      `api-key`, `x-goog-api-key`, `proxy-authorization` or `cookie` is refused.
      Under `Shifu.Plugins.Model` a value may be a reference.
    * `:req_options` - options for `Req`, which sends the requests. See
      `Shifu.Plugins.Model.HTTP` for what is different by default. Some examples:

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
    * `:extra` - what the service may want back, see `Shifu.Plugins.Model.OpenAI.Answer`. It
      is sent along with the conversation, but not after a change to another
      service, see `Shifu.Plugins.Model.Native`.

  ## Errors

    * `{:http_status, status, error}` - the service refused the request
    * `{:service, error}` - it gave up in the middle of the answer
    * `{:connection, reason}` - with the reason `:timeout` if nothing came for too long
    * `:cut_off` - the answer ended too early
    * `:not_a_stream` - there was an answer, but no events. The `:base_url` may be
      wrong.
    * `{:unfinished_answer, finish_reason}` and `{:invalid_tool_call, name,
      why}` - the model didn't finish, or asked for a tool in a way that can't be used. What
      it wrote as arguments isn't told, because errors hold no values
    * `:invalid_api_key` - the function returned nothing that can be a key

  An error that the same request would get again comes as `{:no_retry, error}`: a wrong
  request or key, no money left, and `:invalid_api_key`. If the service says how long to
  wait, it is `{:retry_after, milliseconds, error}`. `Shifu.Plugins.Model.HTTP` says which status
  means what. This goes for the other providers of Shifu, too.

  If a function for a secret breaks, the error names the exception, but not its
  message.

  The key is removed from what the service says, should it repeat it.
  """

  @behaviour Shifu.Plugins.Model.Provider

  alias Shifu.Plugins.Model.Conversation
  alias Shifu.Plugins.Model.HTTP
  alias Shifu.Plugins.Model.Native
  alias Shifu.Plugins.Model.OpenAI.Answer
  alias Shifu.Plugins.Model.Request
  alias Shifu.Plugins.Model.SSE

  # Only names go into the messages.
  @impl Shifu.Plugins.Model.Provider
  def init(opts) do
    Request.init(opts, __MODULE__)
  end

  @impl Shifu.Plugins.Model.Provider
  def request(request, emit, opts) do
    with {:ok, headers, secrets} <- Request.headers(opts, &{"authorization", "Bearer #{&1}"}) do
      url = String.trim_trailing(opts.base_url, "/") <> "/chat/completions"
      body = request |> Native.readable(opts.base_url) |> body() |> JSON.encode_to_iodata!()
      state = %{events: %SSE{}, answer: %Answer{}, seen?: false, error: nil}

      url
      |> HTTP.post(headers, body, opts.req_options, state, &read(&1, &2, emit, secrets))
      |> result(secrets)
      |> Request.from(opts.base_url)
    end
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
    # Some services refuse a schema that isn't an object.
    parameters =
      if tool.input_schema == %{},
        do: %{"type" => "object", "properties" => %{}},
        else: tool.input_schema

    function = %{
      "name" => tool.name,
      "description" => tool.description,
      "parameters" => parameters
    }

    %{
      "type" => "function",
      "function" => Map.reject(function, fn {_key, value} -> value == nil end)
    }
  end

  defp messages(%{system: nil, messages: messages}), do: Enum.flat_map(messages, &message/1)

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
    Request.read_sse(piece, state, &read_event(&1, &2, emit, secrets))
  end

  defp read_event("[DONE]", state, _emit, _secrets), do: {:halt, %{state | seen?: true}}

  defp read_event(event, state, emit, secrets) do
    case JSON.decode(event) do
      {:ok, %{"error" => error}} when error != nil ->
        {:halt, %{state | error: Request.service(error, secrets)}}

      {:ok, %{} = chunk} ->
        {outputs, answer} = Answer.add(state.answer, chunk)
        Enum.each(outputs, emit)
        {:cont, %{state | answer: answer, seen?: true}}

      _not_json ->
        {:halt, %{state | error: {:service, Request.error(event, secrets)}}}
    end
  end

  # The connection may break after everything is said.
  defp result({:error, reason, state}, secrets) do
    case Answer.finish(state.answer) do
      {:error, :cut_off} -> {:error, Request.reason(reason, secrets)}
      result -> hidden(result, secrets)
    end
  end

  defp result({:ok, %{error: nil, seen?: false}}, _secrets), do: {:error, :not_a_stream}

  defp result({:ok, %{error: nil, answer: answer}}, secrets),
    do: answer |> Answer.finish() |> hidden(secrets)

  defp result({:ok, %{error: error}}, _secrets), do: {:error, error}

  defp hidden({:error, {:invalid_tool_call, name, why}}, secrets),
    do: {:error, {:invalid_tool_call, Request.hide(name, secrets), why}}

  defp hidden(result, _secrets), do: result
end
