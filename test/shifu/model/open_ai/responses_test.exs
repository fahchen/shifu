defmodule Shifu.Model.OpenAI.ResponsesTest do
  use ExUnit.Case, async: true

  alias Shifu.FakeService
  alias Shifu.Model.OpenAI.Responses

  @key "sk-responses-secret"
  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream; charset=utf-8"}]}

  # After OpenAI's documentation of streaming, with some fields left out.
  @stream """
  event: response.created
  data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_1","object":"response","status":"in_progress","output":[],"usage":null}}

  event: response.in_progress
  data: {"type":"response.in_progress","sequence_number":1,"response":{"id":"resp_1","object":"response","status":"in_progress","output":[],"usage":null}}

  event: response.output_item.added
  data: {"type":"response.output_item.added","sequence_number":2,"output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[]}}

  event: response.reasoning_summary_text.delta
  data: {"type":"response.reasoning_summary_text.delta","sequence_number":3,"item_id":"rs_1","output_index":0,"summary_index":0,"delta":"Checking"}

  event: response.output_item.done
  data: {"type":"response.output_item.done","sequence_number":4,"output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[{"type":"summary_text","text":"Checking"}],"encrypted_content":"gAAAAAB"}}

  event: response.output_item.added
  data: {"type":"response.output_item.added","sequence_number":5,"output_index":1,"item":{"id":"msg_1","type":"message","status":"in_progress","role":"assistant","content":[]}}

  event: response.content_part.added
  data: {"type":"response.content_part.added","sequence_number":6,"item_id":"msg_1","output_index":1,"content_index":0,"part":{"type":"output_text","text":"","annotations":[]}}

  event: response.output_text.delta
  data: {"type":"response.output_text.delta","sequence_number":7,"item_id":"msg_1","output_index":1,"content_index":0,"delta":"Searching "}

  event: response.output_text.delta
  data: {"type":"response.output_text.delta","sequence_number":8,"item_id":"msg_1","output_index":1,"content_index":0,"delta":"thé"}

  event: response.output_text.done
  data: {"type":"response.output_text.done","sequence_number":9,"item_id":"msg_1","output_index":1,"content_index":0,"text":"Searching thé"}

  event: response.content_part.done
  data: {"type":"response.content_part.done","sequence_number":10,"item_id":"msg_1","output_index":1,"content_index":0,"part":{"type":"output_text","text":"Searching thé","annotations":[]}}

  event: response.output_item.done
  data: {"type":"response.output_item.done","sequence_number":11,"output_index":1,"item":{"id":"msg_1","type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":"Searching thé","annotations":[]}]}}

  event: response.output_item.added
  data: {"type":"response.output_item.added","sequence_number":12,"output_index":2,"item":{"id":"fc_1","type":"function_call","status":"in_progress","call_id":"call_1","name":"search","arguments":""}}

  event: response.function_call_arguments.delta
  data: {"type":"response.function_call_arguments.delta","sequence_number":13,"item_id":"fc_1","output_index":2,"delta":"{\\"q\\":"}

  event: response.function_call_arguments.delta
  data: {"type":"response.function_call_arguments.delta","sequence_number":14,"item_id":"fc_1","output_index":2,"delta":"\\"thé\\"}"}

  event: response.function_call_arguments.done
  data: {"type":"response.function_call_arguments.done","sequence_number":15,"item_id":"fc_1","output_index":2,"arguments":"{\\"q\\":\\"thé\\"}"}

  event: response.output_item.done
  data: {"type":"response.output_item.done","sequence_number":16,"output_index":2,"item":{"id":"fc_1","type":"function_call","status":"completed","call_id":"call_1","name":"search","arguments":"{\\"q\\":\\"thé\\"}"}}

  event: response.completed
  data: {"type":"response.completed","sequence_number":17,"response":{"id":"resp_1","object":"response","status":"completed","output":[{"id":"rs_1","type":"reasoning","summary":[{"type":"summary_text","text":"Checking"}],"encrypted_content":"gAAAAAB"},{"id":"msg_1","type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":"Searching thé","annotations":[]}]},{"id":"fc_1","type":"function_call","status":"completed","call_id":"call_1","name":"search","arguments":"{\\"q\\":\\"thé\\"}"}],"usage":{"input_tokens":36,"output_tokens":87,"total_tokens":123}}}

  """

  test "sends stateless input, instructions, parameters, and tools" do
    service = FakeService.start([[@events, {:send, sse([completed("hello", [])])}]])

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
               service,
               base_url: @url <> "/",
               api_key: fn -> @key end
             )

    assert_receive {:request, 1, request}
    assert %{method: :post, url: @url <> "/responses", headers: headers, body: body} = request
    assert headers["authorization"] == ["Bearer #{@key}"]

    assert JSON.decode!(body) == %{
             "model" => "gpt-test",
             "temperature" => 0.2,
             "instructions" => "Be concise.",
             "input" => [%{"role" => "user", "content" => "hi"}],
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
        "summary" => [%{"type" => "summary_text", "text" => "Checking"}],
        "encrypted_content" => "gAAAAAB"
      },
      %{
        "id" => "msg_1",
        "type" => "message",
        "status" => "completed",
        "role" => "assistant",
        "content" => [
          %{"type" => "output_text", "text" => "Searching thé", "annotations" => []}
        ]
      },
      %{
        "id" => "fc_1",
        "type" => "function_call",
        "status" => "completed",
        "call_id" => "call_1",
        "name" => "search",
        "arguments" => ~s({"q":"thé"})
      }
    ]

    assert {:ok, answer} = request(%{}, FakeService.start([[@events, {:send, @stream}]]))
    assert emitted() == [reasoning: "Checking", text: "Searching ", text: "thé"]

    assert answer == %{
             text: "Searching thé",
             reasoning: "Checking",
             tools: [%{id: "call_1", name: "search", args: %{"q" => "thé"}}],
             finish_reason: "completed",
             usage: %{"input_tokens" => 36, "output_tokens" => 87, "total_tokens" => 123},
             responses_output: output
           }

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

  # DeepSeek and others show the reasoning itself instead of a summary. The events are
  # those DeepSeek's guide lists, with the fields of OpenAI's schema.
  test "streams the text of the reasoning, and sends it back" do
    stream = """
    event: response.output_item.added
    data: {"type":"response.output_item.added","sequence_number":2,"output_index":0,"item":{"id":"rs_1","type":"reasoning","status":"in_progress","content":[]}}

    event: response.content_part.added
    data: {"type":"response.content_part.added","sequence_number":3,"item_id":"rs_1","output_index":0,"content_index":0,"part":{"type":"reasoning_text","text":""}}

    event: response.reasoning_text.delta
    data: {"type":"response.reasoning_text.delta","sequence_number":4,"item_id":"rs_1","output_index":0,"content_index":0,"delta":"They "}

    event: response.reasoning_text.delta
    data: {"type":"response.reasoning_text.delta","sequence_number":5,"item_id":"rs_1","output_index":0,"content_index":0,"delta":"greet."}

    event: response.reasoning_text.done
    data: {"type":"response.reasoning_text.done","sequence_number":6,"item_id":"rs_1","output_index":0,"content_index":0,"text":"They greet."}

    event: response.content_part.done
    data: {"type":"response.content_part.done","sequence_number":7,"item_id":"rs_1","output_index":0,"content_index":0,"part":{"type":"reasoning_text","text":"They greet."}}

    event: response.output_item.done
    data: {"type":"response.output_item.done","sequence_number":8,"output_index":0,"item":{"id":"rs_1","type":"reasoning","status":"completed","content":[{"type":"reasoning_text","text":"They greet."}]}}

    event: response.output_text.delta
    data: {"type":"response.output_text.delta","sequence_number":11,"item_id":"msg_1","output_index":1,"content_index":0,"delta":"Hi"}

    event: response.completed
    data: {"type":"response.completed","sequence_number":15,"response":{"id":"resp_1","object":"response","status":"completed","output":[{"id":"rs_1","type":"reasoning","status":"completed","content":[{"type":"reasoning_text","text":"They greet."}]},{"id":"msg_1","type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":"Hi","annotations":[]}]}],"usage":null}}

    """

    assert {:ok, answer} = request(%{}, FakeService.start([[@events, {:send, stream}]]))
    assert emitted() == [reasoning: "They ", reasoning: "greet.", text: "Hi"]
    assert %{text: "Hi", reasoning: "They greet."} = answer

    assert_receive {:request, 1, _request}
    assert [reasoning, message] = body(%{turns: [{:assistant, answer, []}]})["input"]
    assert reasoning["content"] == [%{"type" => "reasoning_text", "text" => "They greet."}]
    assert %{"type" => "message", "id" => "msg_1"} = message
  end

  test "an answer is the same wherever the network cuts it into pieces" do
    {:ok, answer} = request(%{}, FakeService.start([[@events, {:send, @stream}]]))
    emitted = emitted()

    for size <- [1, 7, 100] do
      pieces = @stream |> :binary.bin_to_list() |> Enum.chunk_every(size)
      service = FakeService.start([[@events | for(piece <- pieces, do: {:send, piece})]])
      assert request(%{}, service) == {:ok, answer}
      assert emitted() == emitted
    end
  end

  test "an answer whose connection breaks midway is an error, and nothing after it counts" do
    [start, _rest] = String.split(@stream, "event: response.output_text.done")
    service = FakeService.start([[@events, {:send, start}, {:error, :closed}]])
    assert request(%{}, service) == {:error, {:connection, :closed}}
    assert emitted() == [reasoning: "Checking", text: "Searching ", text: "thé"]
  end

  test "reports incomplete and malformed streams" do
    incomplete = %{
      "type" => "response.incomplete",
      "response" => %{"incomplete_details" => %{"reason" => "something_new"}}
    }

    assert answer_to([incomplete]) == {:error, {:service, %{"reason" => "something_new"}}}

    service = FakeService.start([[@events, {:send, "event: error\ndata: not-json\n\n"}]])
    assert request(%{}, service) == {:error, {:service, "not-json"}}

    added = %{
      "type" => "response.output_item.added",
      "output_index" => 0,
      "item" => %{"type" => "message"}
    }

    assert answer_to([added]) == {:error, :cut_off}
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

    events = [
      %{"type" => "response.created"},
      %{"type" => "response.reasoning_summary_text.delta", "delta" => "thinking"},
      %{"type" => "response.output_item.added", "output_index" => 0, "item" => item},
      %{"type" => "response.output_item.done", "output_index" => 0, "item" => item},
      %{"type" => "response.completed", "response" => %{"usage" => %{}}}
    ]

    assert {:ok, %{text: "done", reasoning: "thinking"}} = answer_to(events)
    assert_received {:emitted, {:reasoning, "thinking"}}

    for event <- [
          %{"type" => "response.failed", "response" => %{"error" => %{"code" => "bad"}}},
          %{"type" => "error", "message" => "bad"}
        ] do
      assert {:error, {:service, _detail}} = answer_to([event])
    end
  end

  test "returns as soon as response.completed arrives" do
    done = {:send, sse([completed("done", [])])}
    service = FakeService.start([[@events, done, :until_closed]])
    assert {:ok, %{text: "done"}} = request(%{}, service)
    assert_receive {:closed, 1}
  end

  test "reports a stream with no events" do
    assert request(%{}, FakeService.start([[@events]])) == {:error, :not_a_stream}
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
      done = %{"type" => "response.completed", "response" => %{"output" => [item]}}
      result = answer_to([done], api_key: fn -> @key end)
      assert match?({:error, {:invalid_tool_call, _name, _arguments}}, result)
      refute inspect(result) =~ @key
    end

    calls = [
      %{"type" => "function_call", "call_id" => "c", "name" => "search", "arguments" => "{}"},
      %{"type" => "function_call", "call_id" => "c", "name" => "again", "arguments" => "{}"}
    ]

    done = %{"type" => "response.completed", "response" => %{"output" => calls}}
    assert {:error, {:invalid_tool_call, nil, _detail}} = answer_to([done])
  end

  test "redacts keys and the values of function headers from HTTP errors" do
    body = ~s({"error":{"message":"bad #{@key}","type":"invalid_request_error","code":null}})
    refused = {:response, 401, [{"content-type", "application/json"}]}

    for secret <- [[api_key: fn -> @key end], [headers: fn -> [{"x-token", @key}] end]] do
      service = FakeService.start([[refused, {:send, body}]])

      assert request(%{}, service, secret) ==
               {:error,
                {:no_retry,
                 {:http_status, 401,
                  %{"message" => "bad [secret]", "type" => "invalid_request_error", "code" => nil}}}}
    end
  end

  test "defaults server storage off and validates options" do
    options = Responses.init(base_url: "http://localhost")
    assert options.base_url == "http://localhost"

    body = body(%{})
    assert body["store"] == false
    refute Map.has_key?(body, "include")

    asked = body(%{params: %{include: ["reasoning.encrypted_content"]}})
    assert asked["include"] == ["reasoning.encrypted_content"]

    assert_raise ArgumentError, fn ->
      Responses.init(api_key: @key, base_url: "http://localhost")
    end
  end

  defp request(request, service, opts \\ []) do
    request = Map.merge(%{params: %{}, system: nil, tools: [], turns: []}, request)
    opts = Responses.init(Keyword.merge([base_url: @url, req_options: service], opts))
    test = self()

    Responses.request(
      request,
      fn output ->
        send(test, {:emitted, output})
        :ok
      end,
      opts
    )
  end

  defp body(request) do
    service = FakeService.start([[@events, {:send, sse([completed(nil, [])])}]])
    {:ok, _answer} = request(request, service)
    assert_receive {:request, 1, %{body: body}}
    JSON.decode!(body)
  end

  defp answer_to(events, opts \\ []) do
    result = request(%{}, FakeService.start([[@events, {:send, sse(events)}]]), opts)
    assert_receive {:request, 1, _request}
    result
  end

  # OpenAI names each event twice
  defp sse(events) do
    for event <- events,
        do: ["event: ", event["type"], "\ndata: ", JSON.encode!(event), "\n\n"]
  end

  # What was streamed until now
  defp emitted do
    receive do
      {:emitted, output} -> [output | emitted()]
    after
      0 -> []
    end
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
