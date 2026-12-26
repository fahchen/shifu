defmodule Shifu.Model.AnthropicTest do
  use ExUnit.Case, async: true

  alias Shifu.FakeService
  alias Shifu.Model.Anthropic

  @key "anthropic-secret-key"
  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream; charset=utf-8"}]}

  # After the examples in Anthropic's documentation of streaming: a ping, and an empty
  # piece of input before the others.
  @stream """
  event: message_start
  data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude","stop_sequence":null,"usage":{"input_tokens":472,"output_tokens":2},"content":[],"stop_reason":null}}

  event: content_block_start
  data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"They want "}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"the weather."}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EqQBCgIYAhIM"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":0}

  event: content_block_start
  data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}

  event: ping
  data: {"type": "ping"}

  event: content_block_delta
  data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Okay, let's check "}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Orléans"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":1}

  event: content_block_start
  data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"get_weather","input":{}}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":""}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\\"location\\":"}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":" \\"Orléans\\"}"}}

  event: content_block_stop
  data: {"type":"content_block_stop","index":2}

  event: message_delta
  data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":89}}

  event: message_stop
  data: {"type":"message_stop"}

  """

  test "sends version, auth, system, max_tokens and native tools" do
    service = FakeService.start([[@events, {:send, sse(complete_events())}]])

    request = %{
      system: "Follow this.",
      params: %{model: "claude", temperature: 0.2},
      tools: [
        %{name: "lookup", description: "Find", input_schema: %{"type" => "object"}},
        %{name: "anything", description: nil, input_schema: %{}}
      ],
      turns: [{:user, "hi"}]
    }

    assert {:ok, _answer} =
             ask(request, service,
               base_url: @url <> "/",
               api_key: fn -> @key end,
               headers: fn -> [{"x-extra", "private-extra"}] end
             )

    assert_receive {:request, 1, request}
    assert %{method: :post, url: @url <> "/messages", headers: headers, body: raw} = request
    assert headers["x-api-key"] == [@key]
    assert headers["anthropic-version"] == ["2023-06-01"]
    assert headers["x-extra"] == ["private-extra"]

    assert JSON.decode!(raw) == %{
             "model" => "claude",
             "temperature" => 0.2,
             "max_tokens" => 4096,
             "system" => "Follow this.",
             "stream" => true,
             "messages" => [%{"role" => "user", "content" => "hi"}],
             "tools" => [
               %{
                 "name" => "lookup",
                 "description" => "Find",
                 "input_schema" => %{"type" => "object"}
               },
               %{"name" => "anything", "input_schema" => %{"type" => "object"}}
             ]
           }
  end

  test "validates provider options and omits an explicitly nil max_tokens" do
    for opts <- [
          [base_url: @url, anthropic_version: ""],
          [base_url: @url, max_tokens: 0]
        ] do
      assert_raise ArgumentError, fn -> Anthropic.init(opts) end
    end

    body = body(%{params: %{model: "claude", max_tokens: nil}})
    refute Map.has_key?(body, "max_tokens")
  end

  test "streams text and thinking, parses tool input and replays native blocks and results" do
    service = FakeService.start([[@events, {:send, @stream}]])
    assert {:ok, answer} = ask(%{turns: [{:user, "find"}]}, service)

    assert emitted() == [
             reasoning: "They want ",
             reasoning: "the weather.",
             text: "Okay, let's check ",
             text: "Orléans"
           ]

    assert answer.text == "Okay, let's check Orléans"
    assert answer.reasoning == "They want the weather."
    assert answer.finish_reason == "tool_use"
    assert answer.usage == %{"input_tokens" => 472, "output_tokens" => 89}

    assert answer.tools == [
             %{id: "toolu_1", name: "get_weather", args: %{"location" => "Orléans"}}
           ]

    thinking = %{
      "type" => "thinking",
      "thinking" => "They want the weather.",
      "signature" => "EqQBCgIYAhIM"
    }

    assert answer.anthropic_content == [
             thinking,
             %{"type" => "text", "text" => "Okay, let's check Orléans"},
             %{
               "type" => "tool_use",
               "id" => "toolu_1",
               "name" => "get_weather",
               "input" => %{"location" => "Orléans"}
             }
           ]

    assert_receive {:request, 1, _request}

    assert body(%{turns: [{:assistant, answer, ["found"]}]})["messages"] == [
             %{"role" => "assistant", "content" => answer.anthropic_content},
             %{
               "role" => "user",
               "content" => [
                 %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "found"}
               ]
             }
           ]

    edited = %{
      answer
      | text: "rewritten",
        tools: [%{id: "toolu_1", name: "renamed", args: %{"q" => "new"}}]
    }

    assert body(%{turns: [{:assistant, edited, ["found"]}]})["messages"] == [
             %{
               "role" => "assistant",
               "content" => [
                 thinking,
                 %{"type" => "text", "text" => "rewritten"},
                 %{
                   "type" => "tool_use",
                   "id" => "toolu_1",
                   "name" => "renamed",
                   "input" => %{"q" => "new"}
                 }
               ]
             },
             %{
               "role" => "user",
               "content" => [
                 %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "found"}
               ]
             }
           ]
  end

  test "an answer is the same wherever the network cuts it into pieces" do
    {:ok, answer} = ask(%{}, FakeService.start([[@events, {:send, @stream}]]))
    emitted = emitted()

    for size <- [1, 7, 100] do
      pieces = @stream |> :binary.bin_to_list() |> Enum.chunk_every(size)
      service = FakeService.start([[@events | for(piece <- pieces, do: {:send, piece})]])
      assert ask(%{}, service) == {:ok, answer}
      assert emitted() == emitted
    end
  end

  test "an answer whose connection breaks midway is an error, and nothing after it counts" do
    [start, _rest] = String.split(@stream, "event: content_block_stop", parts: 2)
    service = FakeService.start([[@events, {:send, start}, {:error, :closed}]])
    assert ask(%{}, service) == {:error, {:connection, :closed}}
    assert emitted() == [reasoning: "They want ", reasoning: "the weather."]
  end

  test "a block may start with some of its content" do
    thinking = %{"type" => "thinking", "thinking" => "hmm", "signature" => "sig"}
    more = %{"type" => "thinking_delta", "thinking" => "!"}
    text = %{"type" => "text", "text" => "ok"}

    assert {:ok, %{reasoning: "hmm!", text: "ok"}} =
             answer_to([
               message_start(),
               %{"type" => "content_block_start", "index" => 0, "content_block" => thinking},
               %{"type" => "content_block_delta", "index" => 0, "delta" => more},
               %{"type" => "content_block_stop", "index" => 0},
               %{"type" => "content_block_start", "index" => 1, "content_block" => text},
               %{"type" => "content_block_stop", "index" => 1},
               message_delta("end_turn"),
               message_stop()
             ])

    assert emitted() == [reasoning: "hmm", reasoning: "!", text: "ok"]
  end

  test "handles note and edited assistant turns and every delta kind" do
    answer = %{
      text: "changed",
      tools: [],
      anthropic_content: [
        %{"type" => "thinking", "thinking" => "hmm"},
        %{"type" => "text", "text" => "old"},
        %{"type" => "text", "text" => "duplicate"},
        %{"type" => "tool_use", "id" => "removed", "name" => "old", "input" => %{}},
        %{"type" => "image", "source" => %{"type" => "base64", "data" => "opaque"}}
      ]
    }

    request_body =
      body(%{
        turns: [
          {:note, "background result"},
          {:assistant, answer, []},
          {:assistant, %{text: nil, tools: []}, []}
        ]
      })

    assert request_body["messages"] == [
             %{"role" => "user", "content" => "background result"},
             %{
               "role" => "assistant",
               "content" => [
                 %{"type" => "thinking", "thinking" => "hmm"},
                 %{"type" => "text", "text" => "changed"},
                 %{"type" => "image", "source" => %{"type" => "base64", "data" => "opaque"}}
               ]
             }
           ]

    assert body(%{
             turns: [
               {:assistant,
                %{
                  text: "appended",
                  tools: [],
                  anthropic_content: [%{"type" => "thinking", "thinking" => "hmm"}]
                }, []}
             ]
           })["messages"] == [
             %{
               "role" => "assistant",
               "content" => [
                 %{"type" => "thinking", "thinking" => "hmm"},
                 %{"type" => "text", "text" => "appended"}
               ]
             }
           ]

    events = [
      %{"type" => "message_start", "message" => %{"usage" => %{}}},
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "text_delta", "text" => "hello"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "signature_delta", "signature" => "sig"}
      },
      %{"type" => "content_block_delta", "index" => 0, "delta" => %{"type" => "unknown_delta"}},
      %{"type" => "content_block_stop", "index" => 0},
      %{"type" => "unrecognized"},
      message_delta("end_turn"),
      message_stop()
    ]

    assert {:ok, %{text: "hello"}} = answer_to(events)
    assert emitted() == [text: "hello"]
  end

  test "rejects tool blocks with malformed inputs and token limited answers" do
    for block <- [
          %{"type" => "tool_use", "id" => "toolu_1", "name" => "lookup", "input" => "bad"},
          %{"type" => "tool_use", "id" => "toolu_1", "name" => "", "input" => %{}}
        ] do
      assert {:error, {:invalid_tool_call, _name, _detail}} =
               answer_to([
                 message_start(),
                 %{"type" => "content_block_start", "index" => 0, "content_block" => block},
                 %{"type" => "content_block_stop", "index" => 0},
                 message_delta("tool_use"),
                 message_stop()
               ])
    end

    assert {:ok, %{tools: []}} =
             answer_to([
               message_start(),
               message_delta("model_context_window_exceeded"),
               message_stop()
             ])
  end

  test "a tool without arguments has only an empty piece of input" do
    # As in the example of a stream in Anthropic's documentation, where more pieces follow.
    piece = %{"type" => "input_json_delta", "partial_json" => ""}

    events = [
      message_start(),
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => tool_block(0, "toolu_1")
      },
      %{"type" => "content_block_delta", "index" => 0, "delta" => piece},
      %{"type" => "content_block_stop", "index" => 0},
      message_delta("tool_use"),
      message_stop()
    ]

    assert {:ok, answer} = answer_to(events)
    assert answer.tools == [%{id: "toolu_1", name: "lookup", args: %{}}]
    assert answer.anthropic_content == [tool_block(0, "toolu_1")]
  end

  test "an answer that says nothing leaves no empty message in the conversation" do
    assert {:ok, nothing} = answer_to(complete_events())
    assert %{text: nil, tools: [], anthropic_content: []} = nothing
    assert_receive {:request, 1, _request}

    turns = [{:user, "hi"}, {:assistant, nothing, []}, {:user, "go on"}]

    assert body(%{turns: turns})["messages"] == [
             %{"role" => "user", "content" => "hi"},
             %{"role" => "user", "content" => "go on"}
           ]
  end

  test "blank text is not sent back" do
    tool = %{id: "toolu_1", name: "lookup", args: %{}}
    call = tool_block(0, "toolu_1")

    blank = %{
      text: "\n",
      tools: [tool],
      anthropic_content: [%{"type" => "text", "text" => "\n"}, call]
    }

    assert [%{"role" => "assistant", "content" => [^call]}, %{"role" => "user"}] =
             body(%{turns: [{:assistant, blank, ["found"]}]})["messages"]
  end

  test "tools of an answer that was refused or is to be thrown away don't run" do
    text = %{"type" => "text", "text" => "I can't"}

    for {reason, block, expected} <- [
          {"refusal", text, :ok},
          {"refusal", tool_block(0, "toolu_1"), :error},
          {"schema_enforcement_failed", text, :error},
          {"schema_enforcement_failed", tool_block(0, "toolu_1"), :error}
        ] do
      events = [
        message_start(),
        %{"type" => "content_block_start", "index" => 0, "content_block" => block},
        %{"type" => "content_block_stop", "index" => 0},
        message_delta(reason),
        message_stop()
      ]

      result = answer_to(events)

      case expected do
        :ok -> assert {:ok, %{text: "I can't", finish_reason: ^reason}} = result
        :error -> assert result == {:error, {:unfinished_answer, reason}}
      end
    end
  end

  test "reports service and HTTP errors without returning secrets" do
    assert {:error, {:service, %{"message" => "bad [secret]"}}} =
             answer_to([%{"type" => "error", "error" => %{"message" => "bad #{@key}"}}],
               api_key: fn -> @key end
             )

    body = ~s({"type":"error","error":{"type":"authentication_error","message":"bad #{@key}"}})
    refused = {:response, 401, [{"content-type", "application/json"}]}
    service = FakeService.start([[refused, {:send, body}]])

    assert {:error, {:no_retry, {:http_status, 401, %{"message" => "bad [secret]"}}}} =
             ask(%{}, service, api_key: fn -> @key end)
  end

  test "a stream without message_stop is incomplete" do
    assert {:error, :cut_off} =
             answer_to([%{"type" => "message_start", "message" => %{"usage" => %{}}}])
  end

  test "requires message_start and complete content blocks before message_stop" do
    assert {:error, :not_a_stream} = answer_to([message_delta("end_turn"), message_stop()])

    events = [
      %{"type" => "message_start", "message" => %{"usage" => %{}}},
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => tool_block(0, "toolu_1")
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "input_json_delta", "partial_json" => "{}"}
      },
      message_delta("tool_use"),
      message_stop()
    ]

    assert {:error, :cut_off} = answer_to(events)
  end

  test "rejects a token-limited tool call even when its input JSON is complete" do
    events = [
      %{"type" => "message_start", "message" => %{"usage" => %{}}},
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => tool_block(0, "toolu_1")
      },
      %{"type" => "content_block_stop", "index" => 0},
      message_delta("max_tokens"),
      message_stop()
    ]

    assert {:error, {:unfinished_answer, "max_tokens"}} =
             answer_to(events)
  end

  test "rejects a tool call that exceeds the model context window" do
    events = [
      message_start(),
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => tool_block(0, "toolu_1")
      },
      %{"type" => "content_block_stop", "index" => 0},
      message_delta("model_context_window_exceeded"),
      message_stop()
    ]

    assert {:error, {:unfinished_answer, "model_context_window_exceeded"}} =
             answer_to(events)
  end

  test "rejects incomplete tool JSON and redacts a key copied into it" do
    events = [
      message_start(),
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{
          "type" => "tool_use",
          "id" => "toolu_1",
          "name" => "lookup",
          "input" => %{}
        }
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "input_json_delta", "partial_json" => "{\"q\":\"#{@key}"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      message_delta("tool_use"),
      message_stop()
    ]

    assert {:error, {:invalid_tool_call, "lookup", detail}} =
             answer_to(events, api_key: fn -> @key end)

    refute detail =~ @key
    assert detail =~ "[secret]"
  end

  test "rejects tool blocks without unique native ids" do
    for blocks <- [
          [tool_block(0, "toolu_1"), tool_block(1, "toolu_1")],
          [%{"type" => "tool_use", "name" => "lookup", "input" => %{}}]
        ] do
      block_events =
        Enum.flat_map(Enum.with_index(blocks), fn {block, index} ->
          [
            %{"type" => "content_block_start", "index" => index, "content_block" => block},
            %{"type" => "content_block_stop", "index" => index}
          ]
        end)

      events = [message_start() | block_events] ++ [message_delta("tool_use"), message_stop()]

      assert {:error, {:invalid_tool_call, _name, _arguments}} =
               answer_to(events)
    end
  end

  test "rejects malformed event data" do
    service = FakeService.start([[@events, {:send, "event: ping\ndata: not-json\n\n"}]])
    assert ask(%{}, service) == {:error, {:service, "not-json"}}
  end

  defp message_start, do: %{"type" => "message_start", "message" => %{"usage" => %{}}}

  defp message_delta(reason),
    do: %{"type" => "message_delta", "delta" => %{"stop_reason" => reason}}

  defp message_stop, do: %{"type" => "message_stop"}
  defp complete_events, do: [message_start(), message_delta("end_turn"), message_stop()]

  defp tool_block(_index, id),
    do: %{"type" => "tool_use", "id" => id, "name" => "lookup", "input" => %{}}

  # Anthropic names each event twice
  defp sse(events) do
    for event <- events,
        do: ["event: ", event["type"], "\ndata: ", JSON.encode!(event), "\n\n"]
  end

  defp answer_to(events, opts \\ []),
    do: ask(%{}, FakeService.start([[@events, {:send, sse(events)}]]), opts)

  defp body(request) do
    {:ok, _answer} = ask(request, FakeService.start([[@events, {:send, sse(complete_events())}]]))
    assert_receive {:request, 1, %{body: body}}
    JSON.decode!(body)
  end

  defp ask(request, service, opts \\ []) do
    request = Map.merge(%{params: %{}, system: nil, tools: [], turns: []}, request)
    opts = Anthropic.init(Keyword.merge([base_url: @url, req_options: service], opts))
    test = self()

    Anthropic.request(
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
end
