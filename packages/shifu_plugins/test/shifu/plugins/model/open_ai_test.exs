defmodule Shifu.Plugins.Model.OpenAITest do
  use ExUnit.Case, async: true

  alias Shifu.FakeService
  alias Shifu.Plugins.Model.OpenAI
  alias Shifu.Plugins.Model.Request

  @key "sk-very-secret"
  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream"}]}
  @json [{"content-type", "application/json"}]

  @hello ~s(data: {"choices":[{"index":0,"delta":{"content":"hello"},"finish_reason":"stop"}]}\n\n)
  @done "data: [DONE]\n\n"
  @answer [@events, {:send, @hello}, {:send, @done}]

  # Like an answer of OpenAI: the role first, and the usage in a chunk without choices.
  @stream """
  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}],"usage":null}

  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[{"index":0,"delta":{"content":"Let's look: "},"finish_reason":null}],"usage":null}

  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[{"index":0,"delta":{"content":"café"},"finish_reason":null}],"usage":null}

  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"search","arguments":""}}]},"finish_reason":null}],"usage":null}

  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"q\\":"}}]},"finish_reason":null}],"usage":null}

  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"café\\"}"}}]},"finish_reason":null}],"usage":null}

  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"usage":null}

  data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1694268190,"model":"large","choices":[],"usage":{"prompt_tokens":9,"completion_tokens":12,"total_tokens":21}}

  data: [DONE]

  """

  describe "the request" do
    test "has the parameters, the conversation and the key" do
      service = FakeService.start([@answer])

      assert {:ok, %{text: "hello"}} =
               request(
                 %{params: %{model: "large", temperature: 0.2}, messages: [{:user, "hi"}]},
                 service,
                 base_url: @url <> "/",
                 api_key: fn -> @key <> "\n" end
               )

      assert_receive {:request, 1, request}
      assert %{method: :post, url: @url <> "/chat/completions", headers: headers} = request
      assert headers["authorization"] == ["Bearer #{@key}"]

      assert JSON.decode!(request.body) == %{
               "model" => "large",
               "temperature" => 0.2,
               "messages" => [%{"role" => "user", "content" => "hi"}],
               "stream" => true,
               "stream_options" => %{"include_usage" => true}
             }
    end

    test "has the instructions and the tools" do
      tools = [
        %{
          name: "read",
          description: nil,
          input_schema: %{"type" => "object"},
          output_schema: %{}
        },
        %{
          name: "search",
          description: "Searches.",
          input_schema: %{type: "object"},
          output_schema: %{}
        }
      ]

      body = body(%{system: "Be brief.", tools: tools})

      assert body["messages"] == [%{"role" => "system", "content" => "Be brief."}]

      assert body["tools"] == [
               %{
                 "type" => "function",
                 "function" => %{"name" => "read", "parameters" => %{"type" => "object"}}
               },
               %{
                 "type" => "function",
                 "function" => %{
                   "name" => "search",
                   "description" => "Searches.",
                   "parameters" => %{"type" => "object"}
                 }
               }
             ]
    end

    test "has an object for a tool with an empty schema" do
      tool = %{name: "read", description: nil, input_schema: %{}, output_schema: %{}}

      assert [%{"function" => %{"parameters" => parameters}}] = body(%{tools: [tool]})["tools"]
      assert parameters == %{"type" => "object", "properties" => %{}}
    end

    test "has the answers with their results, and what the service wants back" do
      tool = %{id: "c1", name: "search", args: %{"q" => "a"}, extra: %{"extra_content" => "s"}}

      messages = [
        {:user, [%{type: "text", text: "hi"}]},
        {:assistant, %{text: nil, tools: [tool], extra: %{"reasoning_content" => "Hm"}},
         ["found"]},
        {:note, "Result of lint: ok"},
        {:assistant, %{text: "done", tools: []}, []},
        {:assistant, %{text: nil, tools: []}, []}
      ]

      assert body(%{messages: messages})["messages"] == [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "hi"}]},
               %{
                 "role" => "assistant",
                 "content" => nil,
                 "reasoning_content" => "Hm",
                 "tool_calls" => [
                   %{
                     "id" => "c1",
                     "type" => "function",
                     "extra_content" => "s",
                     "function" => %{"name" => "search", "arguments" => ~s({"q":"a"})}
                   }
                 ]
               },
               %{"role" => "tool", "tool_call_id" => "c1", "content" => "found"},
               %{"role" => "user", "content" => "Result of lint: ok"},
               %{"role" => "assistant", "content" => "done"},
               %{"role" => "assistant", "content" => ""}
             ]
    end

    test "leaves out what is nil, and can't be told not to stream" do
      body = body(%{params: %{"stream" => false, stream_options: nil}})
      assert body == %{"stream" => true, "messages" => []}
    end

    test "can have more headers" do
      for headers <- [[{"x-title", "shifu"}], fn -> [{"x-title", "shifu"}] end] do
        {:ok, _answer} = request(%{}, FakeService.start([@answer]), headers: headers)
        assert_receive {:request, 1, %{headers: %{"x-title" => ["shifu"]} = sent}}
        refute is_map_key(sent, "authorization")
      end
    end
  end

  describe "the answer" do
    test "is streamed" do
      service = FakeService.start([[@events, {:send, @stream}]])

      assert request(%{}, service) ==
               {:ok,
                %{
                  text: "Let's look: café",
                  tools: [%{id: "call_1", name: "search", args: %{"q" => "café"}}],
                  finish_reason: "tool_calls",
                  usage: %{"prompt_tokens" => 9, "completion_tokens" => 12, "total_tokens" => 21}
                }}

      assert emitted() == [text: "Let's look: ", text: "café"]
    end

    test "is the same wherever the network cuts it into pieces" do
      {:ok, answer} = request(%{}, FakeService.start([[@events, {:send, @stream}]]))
      emitted = emitted()

      for size <- [1, 7, 100] do
        pieces = @stream |> :binary.bin_to_list() |> Enum.chunk_every(size)
        service = FakeService.start([[@events | for(piece <- pieces, do: {:send, piece})]])
        assert request(%{}, service) == {:ok, answer}
        assert emitted() == emitted
      end
    end

    test "has what the model thinks, which counts as no text" do
      thinks = ~s(data: {"choices":[{"delta":{"reasoning":"Hm","content":"a"}}]}\n\n)
      service = FakeService.start([[@events, {:send, thinks}, {:send, @hello}, {:send, @done}]])
      assert {:ok, %{text: "ahello"}} = request(%{}, service)
      assert emitted() == [reasoning: "Hm", text: "a", text: "hello"]
    end

    test "is complete without [DONE], even if the connection breaks" do
      service = FakeService.start([[@events, {:send, @hello}, {:error, :closed}]])
      assert {:ok, %{text: "hello"}} = request(%{}, service)
    end
  end

  describe "an error" do
    test "says what the service says" do
      # OpenAI, llama.cpp, something in between
      for {status, headers, body, expected} <- [
            {429, @json, ~s({"error":{"message":"Slow down","code":null}}),
             %{"message" => "Slow down", "code" => nil}},
            {500, [{"content-type", "text/html"}], "<html>", "<html>"},
            {502, [], "", ""}
          ] do
        service = FakeService.start([[{:response, status, headers}, {:send, body}]])
        assert request(%{}, service) == {:error, {:http_status, status, expected}}
      end
    end

    test "can come in the middle of an answer" do
      # Ollama and llama.cpp
      error = ~s(data: {"error":{"message":"out of memory","tips":["buy more"]}}\n\n)
      service = FakeService.start([[@events, {:send, error}, {:send, @hello}, {:send, @done}]])

      assert request(%{}, service) ==
               {:error, {:service, %{"message" => "out of memory", "tips" => ["buy more"]}}}

      service = FakeService.start([[@events, {:send, "data: oops\n\n"}]])
      assert request(%{}, service) == {:error, {:service, "oops"}}
    end

    test "never holds a secret, and isn't endless" do
      body = ~s({"error":{"message":"Wrong key: #{@key}, token-12345678"}})
      service = FakeService.start([[{:response, 401, @json}, {:send, body}]])

      assert request(%{}, service,
               api_key: fn -> @key end,
               headers: fn -> [{"x-token", "token-12345678"}] end
             ) ==
               {:error,
                {:no_retry, {:http_status, 401, %{"message" => "Wrong key: [secret], [secret]"}}}}

      service =
        FakeService.start([[{:response, 500, []}, {:send, String.duplicate("a", 5_000)}]])

      assert {:error, {:http_status, 500, text}} = request(%{}, service)
      assert String.length(text) == 2_000
    end

    test "is arguments that can't be read, without what they were" do
      function = %{"name" => "f", "arguments" => ~s({"path": "customers.txt")}
      call = %{"index" => 0, "id" => "c1", "function" => function}
      choice = %{"delta" => %{"tool_calls" => [call]}, "finish_reason" => "tool_calls"}
      event = "data: #{JSON.encode!(%{"choices" => [choice]})}\n\n"

      for ending <- [{:send, @done}, {:error, :closed}] do
        service = FakeService.start([[@events, {:send, event}, ending]])

        assert request(%{}, service) ==
                 {:error, {:invalid_tool_call, "f", "arguments are not a JSON object"}}
      end
    end

    test "is a tool call whose ID was used before" do
      call = fn index, name ->
        %{
          "index" => index,
          "id" => "c1",
          "function" => %{"name" => name, "arguments" => "{}"}
        }
      end

      choice = %{
        "delta" => %{"tool_calls" => [call.(0, "search"), call.(1, "read")]},
        "finish_reason" => "tool_calls"
      }

      event = "data: #{JSON.encode!(%{"choices" => [choice]})}\n\n"
      service = FakeService.start([[@events, {:send, event}, {:send, @done}]])

      assert request(%{}, service) ==
               {:error, {:invalid_tool_call, "read", "duplicate tool id"}}
    end

    test "leaves a placeholder for a key alone" do
      service = FakeService.start([[{:response, 404, []}, {:send, "try ollama pull"}]])

      assert request(%{}, service, api_key: fn -> "ollama" end) ==
               {:error, {:no_retry, {:http_status, 404, "try ollama pull"}}}
    end

    test "is an answer that ends early" do
      start = ~s(data: {"choices":[{"delta":{"content":"hel"}}]}\n\n)
      service = FakeService.start([[@events, {:send, start}]])
      assert request(%{}, service) == {:error, :cut_off}

      service = FakeService.start([[@events, {:send, start}, {:send, @done}]])
      assert request(%{}, service) == {:error, :cut_off}

      service = FakeService.start([[@events, {:send, start}, {:error, :closed}]])
      assert request(%{}, service) == {:error, {:connection, :closed}}
    end

    test "is no stream" do
      html = {:response, 200, [{"content-type", "text/html"}]}
      service = FakeService.start([[html, {:send, "<html>"}]])
      assert request(%{}, service) == {:error, :not_a_stream}
    end

    test "is no connection" do
      service = FakeService.start([[{:error, :econnrefused}]])
      assert {:error, {:connection, :econnrefused}} = request(%{}, service)
    end

    test "is a function that returns no key" do
      for key <- [nil, {:ok, @key}, " \n", "sk-“secret”", "sk-\nsecret", <<255>>] do
        assert request(%{}, FakeService.start([]), api_key: fn -> key end) ==
                 {:error, {:no_retry, :invalid_api_key}}
      end
    end

    test "doesn't show a secret if the function for it breaks" do
      # The message of a match that fails shows the value.
      broken = fn -> {:ok, _key} = Process.get(:vault, {:error, @key}) end

      for option <- [:api_key, :headers] do
        error =
          assert_raise RuntimeError, fn ->
            request(%{}, FakeService.start([]), [{option, broken}])
          end

        assert error.message == "the function for #{inspect(option)} broke with MatchError"
      end
    end
  end

  test "init/1 refuses wrong options without showing their values" do
    url = [base_url: "http://localhost:1"]

    for {opts, message} <- [
          {[], ~r/^required :base_url option/},
          {[base_url: "ftp://" <> @key],
           ~r/:base_url option: expected a URL with http:\/\/ or https:\/\/$/},
          {[key: @key] ++ url, "unknown or repeated options [:key]"},
          {[api_key: @key] ++ url, ~r/:api_key option/},
          {[headers: @key] ++ url, ~r/:headers option: expected a list or a function/},
          {[headers: [@key]] ++ url, ~r/:headers option: expected {name, value}/},
          {[req_options: [@key]] ++ url, ~r/:req_options option/}
        ] do
      error = assert_raise ArgumentError, message, fn -> OpenAI.init(opts) end
      refute error.message =~ @key
    end
  end

  test "a provider may have options of its own beside those that all have" do
    schema = Request.schema!(region: [type: :string, required: true])
    url = [base_url: "http://localhost:1"]
    assert %{region: "eu", headers: []} = Request.init([region: "eu"] ++ url, schema)
    assert_raise ArgumentError, ~r/^required :region option/, fn -> Request.init(url, schema) end
  end

  defp request(request, service, opts \\ []) do
    request = Map.merge(%{params: %{}, system: nil, tools: [], messages: []}, request)
    opts = OpenAI.init(Keyword.merge([base_url: @url, req_options: service], opts))
    test = self()

    OpenAI.request(
      request,
      fn output ->
        send(test, {:emitted, output})
        :ok
      end,
      opts
    )
  end

  # What was streamed until now
  defp emitted do
    receive do
      {:emitted, output} -> [output | emitted()]
    after
      0 -> []
    end
  end

  # What the service gets
  defp body(request) do
    {:ok, _answer} = request(request, FakeService.start([@answer]))
    assert_receive {:request, 1, %{body: body}}
    JSON.decode!(body)
  end
end
