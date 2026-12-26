defmodule Shifu.Model.AnthropicTest do
  use ExUnit.Case, async: true

  import Shifu.FakeService, only: [events: 1, respond: 2, stream: 0]

  alias Shifu.FakeService
  alias Shifu.Model.Anthropic

  @key "anthropic-secret-key"

  test "sends version, auth, system, max_tokens and native tools" do
    url = FakeService.start([stream_events(complete_events())])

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
             ask(request,
               base_url: url.url <> "/v1/",
               api_key: fn -> @key end,
               headers: fn -> [{"x-extra", "private-extra"}] end,
               req_options: url.options
             )

    assert_receive {:request, 1, %{path: "/v1/messages", headers: headers, body: raw}}
    assert headers["x-api-key"] == @key
    assert headers["anthropic-version"] == "2023-06-01"
    assert headers["x-extra"] == "private-extra"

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
          [base_url: "http://example.test", anthropic_version: ""],
          [base_url: "http://example.test", max_tokens: 0]
        ] do
      assert_raise ArgumentError, fn -> Anthropic.init(opts) end
    end

    url = FakeService.start([stream_events(complete_events())])

    assert {:ok, _answer} =
             ask(%{params: %{model: "claude", max_tokens: nil}},
               base_url: url.url,
               req_options: url.options
             )

    assert_receive {:request, 1, %{body: body}}
    refute Map.has_key?(JSON.decode!(body), "max_tokens")
  end

  test "streams text and thinking, parses tool input and replays native blocks and results" do
    events = [
      %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 3}}},
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "thinking", "thinking" => "hmm", "signature" => "sig"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "thinking_delta", "thinking" => "!"}
      },
      %{
        "type" => "content_block_start",
        "index" => 1,
        "content_block" => %{"type" => "text", "text" => "ok"}
      },
      %{
        "type" => "content_block_start",
        "index" => 2,
        "content_block" => %{
          "type" => "tool_use",
          "id" => "toolu_1",
          "name" => "lookup",
          "input" => %{}
        }
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "input_json_delta", "partial_json" => "{\"q\":"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "input_json_delta", "partial_json" => " \"x\"}"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{"type" => "content_block_stop", "index" => 1},
      %{"type" => "content_block_stop", "index" => 2},
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "tool_use"},
        "usage" => %{"output_tokens" => 5}
      },
      message_stop()
    ]

    url = FakeService.start([stream_events(events)])

    assert {:ok, answer} =
             ask(%{turns: [{:user, "find"}]}, base_url: url.url, req_options: url.options)

    assert answer.text == "ok"
    assert answer.reasoning == "hmm!"
    assert answer.finish_reason == "tool_use"
    assert answer.usage == %{"input_tokens" => 3, "output_tokens" => 5}
    assert answer.tools == [%{id: "toolu_1", name: "lookup", args: %{"q" => "x"}}]

    assert answer.anthropic_content == [
             %{"type" => "thinking", "thinking" => "hmm!", "signature" => "sig"},
             %{"type" => "text", "text" => "ok"},
             %{
               "type" => "tool_use",
               "id" => "toolu_1",
               "name" => "lookup",
               "input" => %{"q" => "x"}
             }
           ]

    assert_receive {:request, 1, _request}

    replay_url = FakeService.start([stream_events(complete_events())])

    assert {:ok, _answer} =
             ask(%{turns: [{:assistant, answer, ["found"]}]},
               base_url: replay_url.url,
               req_options: replay_url.options
             )

    assert_receive {:request, 1, %{body: raw}}

    assert JSON.decode!(raw)["messages"] == [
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

    edited_url = FakeService.start([stream_events(complete_events())])

    assert {:ok, _answer} =
             ask(%{turns: [{:assistant, edited, ["found"]}]},
               base_url: edited_url.url,
               req_options: edited_url.options
             )

    assert_receive {:request, 1, %{body: edited_raw}}

    assert JSON.decode!(edited_raw)["messages"] == [
             %{
               "role" => "assistant",
               "content" => [
                 %{"type" => "thinking", "thinking" => "hmm!", "signature" => "sig"},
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

    url = FakeService.start([stream_events(events)])
    assert {:ok, %{text: "hello"}} = ask(%{}, base_url: url.url, req_options: url.options)
  end

  test "rejects tool blocks with malformed inputs and token limited answers" do
    for block <- [
          %{"type" => "tool_use", "id" => "toolu_1", "name" => "lookup", "input" => "bad"},
          %{"type" => "tool_use", "id" => "toolu_1", "name" => "", "input" => %{}}
        ] do
      url =
        FakeService.start([
          stream_events([
            message_start(),
            %{"type" => "content_block_start", "index" => 0, "content_block" => block},
            %{"type" => "content_block_stop", "index" => 0},
            message_delta("tool_use"),
            message_stop()
          ])
        ])

      assert {:error, {:invalid_tool_call, _name, _detail}} =
               ask(%{}, base_url: url.url, req_options: url.options)
    end

    url =
      FakeService.start([
        stream_events([
          message_start(),
          message_delta("model_context_window_exceeded"),
          message_stop()
        ])
      ])

    assert {:ok, %{tools: []}} = ask(%{}, base_url: url.url, req_options: url.options)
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

    url = FakeService.start([stream_events(events)])
    assert {:ok, answer} = ask(%{}, base_url: url.url, req_options: url.options)
    assert answer.tools == [%{id: "toolu_1", name: "lookup", args: %{}}]
    assert answer.anthropic_content == [tool_block(0, "toolu_1")]
  end

  test "an answer that says nothing leaves no empty message in the conversation" do
    url = FakeService.start([stream_events(complete_events())])
    assert {:ok, nothing} = ask(%{}, base_url: url.url, req_options: url.options)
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

      url = FakeService.start([stream_events(events)])
      result = ask(%{}, base_url: url.url, req_options: url.options)

      case expected do
        :ok -> assert {:ok, %{text: "I can't", finish_reason: ^reason}} = result
        :error -> assert result == {:error, {:unfinished_answer, reason}}
      end
    end
  end

  test "reports service and HTTP errors without returning secrets" do
    url =
      FakeService.start([
        stream_events([%{"type" => "error", "error" => %{"message" => "bad #{@key}"}}])
      ])

    assert {:error, {:service, %{"message" => "bad [secret]"}}} =
             ask(%{}, base_url: url.url, api_key: fn -> @key end, req_options: url.options)

    url = FakeService.start([[respond(401, ~s({"error":{"message":"bad #{@key}"}}))]])

    assert {:error, {:no_retry, {:http_status, 401, %{"message" => "bad [secret]"}}}} =
             ask(%{}, base_url: url.url, api_key: fn -> @key end, req_options: url.options)
  end

  test "a stream without message_stop is incomplete" do
    url =
      FakeService.start([
        stream_events([%{"type" => "message_start", "message" => %{"usage" => %{}}}])
      ])

    assert {:error, :cut_off} = ask(%{}, base_url: url.url, req_options: url.options)
  end

  test "requires message_start and complete content blocks before message_stop" do
    url = FakeService.start([stream_events([message_delta("end_turn"), message_stop()])])
    assert {:error, :not_a_stream} = ask(%{}, base_url: url.url, req_options: url.options)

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

    url = FakeService.start([stream_events(events)])
    assert {:error, :cut_off} = ask(%{}, base_url: url.url, req_options: url.options)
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

    url = FakeService.start([stream_events(events)])

    assert {:error, {:unfinished_answer, "max_tokens"}} =
             ask(%{}, base_url: url.url, req_options: url.options)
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

    url = FakeService.start([stream_events(events)])

    assert {:error, {:unfinished_answer, "model_context_window_exceeded"}} =
             ask(%{}, base_url: url.url, req_options: url.options)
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

    url = FakeService.start([stream_events(events)])

    assert {:error, {:invalid_tool_call, "lookup", detail}} =
             ask(%{}, base_url: url.url, api_key: fn -> @key end, req_options: url.options)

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

      url = FakeService.start([stream_events(events)])

      assert {:error, {:invalid_tool_call, _name, _arguments}} =
               ask(%{}, base_url: url.url, req_options: url.options)
    end
  end

  test "rejects malformed event data" do
    url = FakeService.start([stream_events(["not-json"])])

    assert {:error, {:service, "not-json"}} =
             ask(%{}, base_url: url.url, req_options: url.options)
  end

  defp message_start, do: %{"type" => "message_start", "message" => %{"usage" => %{}}}

  defp message_delta(reason),
    do: %{"type" => "message_delta", "delta" => %{"stop_reason" => reason}}

  defp message_stop, do: %{"type" => "message_stop"}
  defp complete_events, do: [message_start(), message_delta("end_turn"), message_stop()]

  defp tool_block(_index, id),
    do: %{"type" => "tool_use", "id" => id, "name" => "lookup", "input" => %{}}

  defp stream_events(events), do: [stream(), events(events)]

  defp body(request_map) do
    url = FakeService.start([stream_events(complete_events())])
    {:ok, _answer} = ask(request_map, base_url: url.url, req_options: url.options)
    assert_receive {:request, 1, %{body: body}}
    JSON.decode!(body)
  end

  defp ask(request, opts) do
    request = Map.merge(%{params: %{}, system: nil, tools: [], turns: []}, request)
    config = Anthropic.init(opts)
    Anthropic.request(request, fn _output -> :ok end, config)
  end
end
