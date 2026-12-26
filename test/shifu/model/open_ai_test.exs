defmodule Shifu.Model.OpenAITest do
  use ExUnit.Case, async: true

  import Shifu.FakeService, only: [events: 1, respond: 2, stream: 0]

  alias Shifu.FakeService
  alias Shifu.Model.OpenAI

  @key "sk-very-secret"
  @hello %{"choices" => [%{"delta" => %{"content" => "hello"}, "finish_reason" => "stop"}]}
  @answer [stream(), events([@hello, "[DONE]"])]

  describe "the request" do
    test "has the parameters, the conversation and the key" do
      url = FakeService.start([@answer])

      assert {:ok, %{text: "hello"}} =
               request(%{params: %{model: "large", temperature: 0.2}, turns: [{:user, "hi"}]},
                 base_url: %{url | url: url.url <> "/v1/"},
                 api_key: fn -> @key <> "\n" end
               )

      assert_receive {:request, 1, request}
      assert %{method: "POST", path: "/v1/chat/completions", headers: headers} = request
      assert headers["authorization"] == "Bearer #{@key}"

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

      turns = [
        {:user, [%{type: "text", text: "hi"}]},
        {:assistant, %{text: nil, tools: [tool], extra: %{"reasoning_content" => "Hm"}},
         ["found"]},
        {:note, "Result of lint: ok"},
        {:assistant, %{text: "done", tools: []}, []},
        {:assistant, %{text: nil, tools: []}, []}
      ]

      assert body(%{turns: turns})["messages"] == [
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
        url = FakeService.start([@answer])
        {:ok, _answer} = request(%{}, base_url: url, headers: headers)
        assert_receive {:request, 1, %{headers: %{"x-title" => "shifu"} = sent}}
        refute is_map_key(sent, "authorization")
      end
    end
  end

  describe "the answer" do
    test "is streamed" do
      piece = %{"choices" => [%{"delta" => %{"reasoning" => "Hm", "content" => "a"}}]}
      url = FakeService.start([[stream(), events([piece, @hello, "[DONE]"])]])
      assert {:ok, %{text: "ahello"}} = request(%{}, base_url: url)

      assert_received {:emitted, {:reasoning, "Hm"}}
      assert_received {:emitted, {:text, "a"}}
      assert_received {:emitted, {:text, "hello"}}
    end

    test "is complete without [DONE], even if the connection breaks" do
      service = FakeService.start([[stream(), events([@hello]), {:error, :closed}]])
      assert {:ok, %{text: "hello"}} = request(%{}, base_url: service)
    end
  end

  describe "an error" do
    test "says what the service says" do
      # OpenAI, llama.cpp, something in between
      for {status, body, expected} <- [
            {429, ~s({"error":{"message":"Slow down","code":null}}),
             %{"message" => "Slow down", "code" => nil}},
            {500, "<html>", "<html>"},
            {502, "", ""}
          ] do
        url = FakeService.start([[respond(status, body)]])
        assert request(%{}, base_url: url) == {:error, {:http_status, status, expected}}
      end
    end

    test "can come in the middle of an answer" do
      # Ollama and llama.cpp
      error = %{"error" => %{"message" => "out of memory", "tips" => ["buy more"]}}
      url = FakeService.start([[stream(), events([error, @hello, "[DONE]"])]])

      assert request(%{}, base_url: url) ==
               {:error, {:service, %{"message" => "out of memory", "tips" => ["buy more"]}}}

      url = FakeService.start([[stream(), events(["oops"])]])
      assert request(%{}, base_url: url) == {:error, {:service, "oops"}}
    end

    test "never holds a secret, and isn't endless" do
      body = JSON.encode!(%{error: %{message: "Wrong key: #{@key}, token-12345678"}})
      url = FakeService.start([[respond(401, body)]])

      assert request(%{},
               base_url: url,
               api_key: fn -> @key end,
               headers: fn -> [{"x-token", "token-12345678"}] end
             ) ==
               {:error, {:http_status, 401, %{"message" => "Wrong key: [secret], [secret]"}}}

      url = FakeService.start([[respond(500, String.duplicate("a", 5_000))]])
      assert {:error, {:http_status, 500, text}} = request(%{}, base_url: url)
      assert String.length(text) == 2_000
    end

    test "leaves a placeholder for a key alone" do
      url = FakeService.start([[respond(404, "try ollama pull")]])

      assert request(%{}, base_url: url, api_key: fn -> "ollama" end) ==
               {:error, {:http_status, 404, "try ollama pull"}}
    end

    test "is an answer that ends early" do
      start = %{"choices" => [%{"delta" => %{"content" => "hel"}}]}
      url = FakeService.start([[stream(), events([start])]])
      assert request(%{}, base_url: url) == {:error, :cut_off}

      url = FakeService.start([[stream(), events([start, "[DONE]"])]])
      assert request(%{}, base_url: url) == {:error, :cut_off}
    end

    test "is no stream" do
      url = FakeService.start([[respond(200, "<html>")]])
      assert request(%{}, base_url: url) == {:error, :not_a_stream}
    end

    test "is no connection" do
      service = FakeService.start([[{:error, :econnrefused}]])
      assert {:error, {:connection, :econnrefused}} = request(%{}, base_url: service)
    end

    test "is a function that returns no key" do
      for key <- [nil, {:ok, @key}, " \n", "sk-“secret”", "sk-\nsecret", <<255>>] do
        service = FakeService.start([[]])

        assert request(%{}, base_url: service, api_key: fn -> key end) ==
                 {:error, :invalid_api_key}

        refute_received {:request, _, _}
      end
    end

    test "doesn't show a secret if the function for it breaks" do
      # The message of a match that fails shows the value.
      broken = fn -> {:ok, _key} = Process.get(:vault, {:error, @key}) end
      service = FakeService.start([[]])

      for option <- [:api_key, :headers] do
        error =
          assert_raise RuntimeError, fn ->
            request(%{}, [{option, broken}, base_url: service])
          end

        assert error.message == "the function for #{inspect(option)} broke with MatchError"
      end

      refute_received {:request, _, _}
    end
  end

  test "init/1 refuses wrong options without showing their values" do
    url = [base_url: "http://localhost:1"]

    for {opts, message} <- [
          {[], "Shifu.Model.OpenAI needs a :base_url with http:// or https://"},
          {[key: @key] ++ url, "unknown options for Shifu.Model.OpenAI: [:key]"},
          {[api_key: @key] ++ url, ":api_key has to be a function that returns the key"}
        ],
        do: assert_raise(ArgumentError, message, fn -> OpenAI.init(opts) end)
  end

  defp request(request, opts, test \\ self()) do
    request = Map.merge(%{params: %{}, system: nil, tools: [], turns: []}, request)

    opts =
      case Keyword.get(opts, :base_url) do
        %{url: url, options: service_options} ->
          opts
          |> Keyword.put(:base_url, url)
          |> Keyword.update(:req_options, service_options, &Keyword.merge(service_options, &1))

        _url ->
          opts
      end

    OpenAI.request(
      request,
      fn output ->
        send(test, {:emitted, output})
        :ok
      end,
      OpenAI.init(opts)
    )
  end

  # What the service gets
  defp body(request) do
    {:ok, _answer} = request(request, base_url: FakeService.start([@answer]))
    assert_receive {:request, 1, %{body: body}}
    JSON.decode!(body)
  end
end
