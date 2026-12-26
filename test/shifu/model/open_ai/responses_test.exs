defmodule Shifu.Model.OpenAI.ResponsesTest do
  use ExUnit.Case, async: true

  import Shifu.FakeService, only: [events: 1, stream: 0, stream: 1]

  alias Shifu.FakeService
  alias Shifu.Model.OpenAI.Responses

  @key "sk-responses-secret"

  test "sends stateless input, instructions, parameters, and tools" do
    url = FakeService.start([[stream(), events([completed("hello", [])])]])

    assert {:ok, %{text: "hello"}} =
             request(
               %{
                 params: %{model: "gpt-test", temperature: 0.2},
                 system: "Be concise.",
                 tools: [
                   %{name: "search", description: "Search", input_schema: %{"type" => "object"}}
                 ],
                 turns: [{:user, "hi"}]
               },
               base_url: url.url <> "/v1/",
               api_key: fn -> @key end,
               req_options: url.options
             )

    assert_receive {:request, 1,
                    %{method: "POST", path: "/v1/responses", headers: headers, body: body}}

    assert headers["authorization"] == "Bearer #{@key}"

    assert JSON.decode!(body) == %{
             "model" => "gpt-test",
             "temperature" => 0.2,
             "instructions" => "Be concise.",
             "input" => [%{"role" => "user", "content" => "hi"}],
             "include" => ["reasoning.encrypted_content"],
             "tools" => [
               %{
                 "type" => "function",
                 "name" => "search",
                 "description" => "Search",
                 "parameters" => %{"type" => "object"},
                 "strict" => false
               }
             ],
             "stream" => true,
             "store" => false
           }
  end

  test "replays canonical turns and uses the minimal schema for empty tools" do
    body =
      body(%{
        tools: [%{name: "search", description: nil, input_schema: %{}}],
        turns: [
          {:note, "result from another tool"},
          {:assistant, %{text: nil, tools: [%{id: "call_1", name: "search", args: %{}}]}, ["ok"]},
          {:assistant, %{text: nil, tools: []}, []}
        ]
      })

    assert body["tools"] == [
             %{
               "type" => "function",
               "name" => "search",
               "parameters" => %{"type" => "object", "properties" => %{}},
               "strict" => false
             }
           ]

    assert body["input"] == [
             %{"role" => "user", "content" => "result from another tool"},
             %{
               "type" => "function_call",
               "call_id" => "call_1",
               "name" => "search",
               "arguments" => "{}"
             },
             %{"type" => "function_call_output", "call_id" => "call_1", "output" => "ok"}
           ]
  end

  test "replaces repeated native messages and calls once when canonical data changed" do
    native_message = %{"type" => "message", "role" => "assistant", "content" => []}

    native_call = %{
      "type" => "function_call",
      "call_id" => "old",
      "name" => "old",
      "arguments" => "{}"
    }

    answer = %{
      text: "updated",
      tools: [%{id: "new", name: "new_tool", args: %{}}],
      responses_output: [native_message, native_message, native_call, native_call]
    }

    input = body(%{turns: [{:assistant, answer, []}]})["input"]
    assert Enum.count(input, &(&1["type"] == "message")) == 1
    assert Enum.count(input, &(&1["type"] == "function_call")) == 1
    assert hd(input)["content"] == [%{"type" => "output_text", "text" => "updated"}]
  end

  test "streams text and tool arguments and preserves raw output for replay" do
    output = [
      %{
        "id" => "rs_1",
        "type" => "reasoning",
        "summary" => [%{"type" => "summary_text", "text" => "Checking"}]
      },
      %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => "Searching"}]
      },
      %{
        "id" => "fc_1",
        "type" => "function_call",
        "call_id" => "call_1",
        "name" => "search",
        "arguments" => ~s({"q":"tea"})
      }
    ]

    stream = [
      %{"type" => "response.output_text.delta", "delta" => "Searching"},
      %{"type" => "response.output_item.done", "output_index" => 2, "item" => Enum.at(output, 2)},
      %{
        "type" => "response.completed",
        "response" => %{"output" => output, "usage" => %{"input_tokens" => 2}}
      }
    ]

    url = FakeService.start([[stream(), events(stream)]])
    assert {:ok, answer} = request(%{}, base_url: url.url, req_options: url.options)
    assert answer.text == "Searching"
    assert answer.tools == [%{id: "call_1", name: "search", args: %{"q" => "tea"}}]
    assert answer.usage == %{"input_tokens" => 2}
    assert answer.responses_output == output
    refute Map.has_key?(answer, :extra)
    assert_received {:emitted, {:text, "Searching"}}
    assert_receive {:request, 1, _request}

    body = body(%{turns: [{:assistant, answer, ["found"]}]})

    assert body["input"] ==
             Enum.concat([
               output,
               [%{"type" => "function_call_output", "call_id" => "call_1", "output" => "found"}]
             ])

    edited_tool = %{hd(answer.tools) | name: "edit_file", args: %{"path" => "a.txt"}}
    edited = %{answer | text: "Updated text", tools: [edited_tool]}
    edited_input = body(%{turns: [{:assistant, edited, ["edited result"]}]})["input"]

    assert edited_input == [
             hd(output),
             %{
               "type" => "message",
               "role" => "assistant",
               "content" => [%{"type" => "output_text", "text" => "Updated text"}]
             },
             %{
               "id" => "fc_1",
               "type" => "function_call",
               "call_id" => "call_1",
               "name" => "edit_file",
               "arguments" => ~s({"path":"a.txt"})
             },
             %{
               "type" => "function_call_output",
               "call_id" => "call_1",
               "output" => "edited result"
             }
           ]
  end

  test "reports incomplete and malformed streams" do
    incomplete = %{
      "type" => "response.incomplete",
      "response" => %{"incomplete_details" => %{"reason" => "something_new"}}
    }

    url = FakeService.start([[stream(), events([incomplete])]])

    assert request(%{}, base_url: url.url, req_options: url.options) ==
             {:error, {:service, %{"reason" => "something_new"}}}

    url = FakeService.start([[stream(), events(["not-json"])]])

    assert request(%{}, base_url: url.url, req_options: url.options) ==
             {:error, {:service, "not-json"}}

    url =
      FakeService.start([
        [
          stream(),
          events([
            %{
              "type" => "response.output_item.added",
              "output_index" => 0,
              "item" => %{"type" => "message"}
            }
          ])
        ]
      ])

    assert request(%{}, base_url: url.url, req_options: url.options) == {:error, :cut_off}
  end

  test "keeps the text of an answer that was cut off, but not its tools" do
    text = %{"type" => "response.output_text.delta", "delta" => "half a story"}
    message = message(%{"type" => "output_text", "text" => "half a story"})

    call = %{
      "type" => "function_call",
      "call_id" => "call_1",
      "name" => "search",
      "arguments" => ~s({"q":)
    }

    for reason <- ["max_output_tokens", "content_filter"] do
      assert {:ok, answer} = answer_to([text, incomplete(reason, [message])])
      assert %{text: "half a story", tools: [], finish_reason: ^reason} = answer
      refute Map.has_key?(answer, :responses_output)

      assert body(%{turns: [{:assistant, answer, []}]})["input"] == [message]

      assert answer_to([text, incomplete(reason, [message, call])]) ==
               {:error, {:unfinished_answer, reason}}

      # The last event may leave out what came before.
      added = %{"type" => "response.output_item.added", "output_index" => 0, "item" => call}

      assert answer_to([added, incomplete(reason, [])]) ==
               {:error, {:unfinished_answer, reason}}
    end

    assert {:ok, %{text: nil} = nothing} = answer_to([incomplete("max_output_tokens", [])])
    assert body(%{turns: [{:assistant, nothing, []}]})["input"] == []
  end

  test "the text of a refusal is the text of the answer" do
    refusal = message(%{"type" => "refusal", "refusal" => "I can't help"})
    delta = %{"type" => "response.refusal.delta", "delta" => "I can't help"}
    done = %{"type" => "response.completed", "response" => %{"output" => [refusal]}}

    for events <- [[delta, done], [done]] do
      assert {:ok, %{text: "I can't help", tools: []} = answer} = answer_to(events)
      assert body(%{turns: [{:assistant, answer, []}]})["input"] == [refusal]
    end

    assert_received {:emitted, {:text, "I can't help"}}
  end

  test "reads reasoning and output item events and reports provider errors" do
    item = %{
      "type" => "message",
      "role" => "assistant",
      "content" => [%{"type" => "output_text", "text" => "done"}]
    }

    url =
      FakeService.start([
        [
          stream(),
          events([
            %{"type" => "response.created"},
            %{"type" => "response.reasoning_summary_text.delta", "delta" => "thinking"},
            %{"type" => "response.output_item.added", "output_index" => 0, "item" => item},
            %{"type" => "response.output_item.done", "output_index" => 0, "item" => item},
            %{"type" => "response.completed", "response" => %{"usage" => %{}}}
          ])
        ]
      ])

    assert {:ok, %{text: "done", reasoning: "thinking"}} =
             request(%{}, base_url: url.url, req_options: url.options)

    assert_received {:emitted, {:reasoning, "thinking"}}

    for event <- [
          %{"type" => "response.failed", "response" => %{"error" => %{"code" => "bad"}}},
          %{"type" => "error", "message" => "bad"}
        ] do
      url = FakeService.start([[stream(), events([event])]])

      assert {:error, {:service, _detail}} =
               request(%{}, base_url: url.url, req_options: url.options)
    end
  end

  test "returns as soon as response.completed arrives" do
    url =
      FakeService.start([
        [stream(), events([completed("done", [])]), {:repeat, ": still connected\n\n"}]
      ])

    assert {:ok, %{text: "done"}} = request(%{}, base_url: url.url, req_options: url.options)
  end

  test "reports a stream with no events" do
    url = FakeService.start([[stream()]])
    assert {:error, :not_a_stream} = request(%{}, base_url: url.url, req_options: url.options)
  end

  test "rejects malformed function calls and redacts their arguments" do
    for item <- [
          %{"type" => "function_call", "name" => "search", "arguments" => "{}"},
          %{
            "type" => "function_call",
            "call_id" => "c",
            "name" => "search",
            "arguments" => "not-json"
          },
          %{
            "type" => "function_call",
            "call_id" => "c",
            "name" => "search",
            "arguments" => "not-json #{@key}"
          }
        ] do
      url =
        FakeService.start([
          [
            stream(),
            events([%{"type" => "response.completed", "response" => %{"output" => [item]}}])
          ]
        ])

      result = request(%{}, base_url: url.url, api_key: fn -> @key end, req_options: url.options)
      assert match?({:error, {:invalid_tool_call, _name, _arguments}}, result)
      refute inspect(result) =~ @key
    end

    calls = [
      %{"type" => "function_call", "call_id" => "c", "name" => "search", "arguments" => "{}"},
      %{"type" => "function_call", "call_id" => "c", "name" => "again", "arguments" => "{}"}
    ]

    url =
      FakeService.start([
        [
          stream(),
          events([%{"type" => "response.completed", "response" => %{"output" => calls}}])
        ]
      ])

    assert {:error, {:invalid_tool_call, nil, _detail}} =
             request(%{}, base_url: url.url, req_options: url.options)
  end

  test "redacts keys from HTTP errors" do
    url =
      FakeService.start([
        [
          stream(401),
          events([%{"error" => %{"message" => "bad #{@key}"}}])
        ]
      ])

    assert {:error, {:no_retry, {:http_status, 401, error}}} =
             request(%{}, base_url: url.url, api_key: fn -> @key end, req_options: url.options)

    refute inspect(error) =~ @key
  end

  test "redacts values from function headers" do
    url =
      FakeService.start([[stream(401), events([%{"error" => %{"message" => "bad #{@key}"}}])]])

    assert {:error, {:no_retry, {:http_status, 401, error}}} =
             request(%{},
               base_url: url.url,
               headers: fn -> [{"x-token", @key}] end,
               req_options: url.options
             )

    refute inspect(error) =~ @key
  end

  test "defaults server storage off and validates options" do
    options = Responses.init(base_url: "http://localhost")
    assert options.base_url == "http://localhost"

    body = body(%{})
    assert body["store"] == false
    assert body["include"] == ["reasoning.encrypted_content"]

    override = body(%{params: %{include: []}})
    assert override["include"] == []

    assert_raise ArgumentError, fn ->
      Responses.init(api_key: @key, base_url: "http://localhost")
    end
  end

  defp request(request, opts) do
    request = Map.merge(%{params: %{}, system: nil, tools: [], turns: []}, request)

    Responses.request(
      request,
      fn output ->
        send(self(), {:emitted, output})
        :ok
      end,
      Responses.init(opts)
    )
  end

  defp body(request_map) do
    url = FakeService.start([[stream(), events([completed(nil, [])])]])
    {:ok, _answer} = request(request_map, base_url: url.url, req_options: url.options)
    assert_receive {:request, 1, %{body: body}}
    JSON.decode!(body)
  end

  defp answer_to(events) do
    url = FakeService.start([[stream(), events(events)]])
    result = request(%{}, base_url: url.url, req_options: url.options)
    assert_receive {:request, 1, _request}
    result
  end

  defp message(part), do: %{"type" => "message", "role" => "assistant", "content" => [part]}

  defp incomplete(reason, output) do
    response = %{"incomplete_details" => %{"reason" => reason}, "output" => output}
    %{"type" => "response.incomplete", "response" => response}
  end

  defp completed(text, output) do
    event = %{"type" => "response.completed", "response" => %{"output" => output, "usage" => nil}}
    maybe_text(event, text)
  end

  defp maybe_text(event, nil), do: event

  defp maybe_text(event, text),
    do:
      Map.put(event, "response", %{
        "output" => [
          %{
            "type" => "message",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => text}]
          }
        ],
        "usage" => nil
      })
end
