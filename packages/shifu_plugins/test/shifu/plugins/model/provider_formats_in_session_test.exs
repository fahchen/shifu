defmodule Shifu.Plugins.Model.ProviderFormatsInSessionTest do
  use Shifu.SessionCase, async: true

  alias Shifu.FakeService
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Anthropic
  alias Shifu.Plugins.Model.OpenAI.Responses

  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream; charset=utf-8"}]}

  @tool_schema %{
    type: "object",
    properties: %{q: %{type: "string"}},
    required: ["q"]
  }

  test "Responses runs a tool and replays its matching result", context do
    url = @url <> "/responses"

    run_tool_cycle(context, Responses, url, [responses_call(), responses_text()], fn body ->
      input = body["input"]

      assert Enum.any?(
               input,
               &(&1["type"] == "function_call_output" and
                   &1["call_id"] == "call_lookup" and &1["output"] == "found a")
             )
    end)
  end

  test "Anthropic runs a tool and replays its matching result", context do
    url = @url <> "/messages"

    run_tool_cycle(context, Anthropic, url, [anthropic_call(), anthropic_text()], fn body ->
      assert Enum.any?(body["messages"], fn
               %{"role" => "user", "content" => content} when is_list(content) ->
                 Enum.any?(content, fn
                   %{
                     "type" => "tool_result",
                     "tool_use_id" => "toolu_lookup",
                     "content" => "found a"
                   } ->
                     true

                   _other ->
                     false
                 end)

               _other ->
                 false
             end)
    end)
  end

  defp run_tool_cycle(context, provider, url, [call, text], assert_result) do
    service = FakeService.start([[@events, {:send, call}], [@events, {:send, text}]])
    owner = self()

    session =
      start(context,
        toolbox: %{
          "lookup" => [
            description: "Looks something up.",
            input_schema: @tool_schema,
            run: fn %{"q" => query}, _context ->
              send(owner, {:tool_ran, query})
              {:ok, "found #{query}"}
            end
          ]
        },
        plugins: [
          {Shifu.Plugins.Model,
           retry_delay: 0, provider: {provider, base_url: @url, req_options: service}},
          {DefaultLoop, model_params: %{model: "integration-test"}}
        ]
      )

    :ok = send_and_wait(session, "m1", "look up a")

    assert_receive {:tool_ran, "a"}, 500
    await_idle(context)

    assert_receive {:request, 1, %{url: ^url, body: first_body}}
    assert_receive {:request, 2, %{url: ^url, body: second_body}}

    first_tools = first_body |> JSON.decode!() |> Map.fetch!("tools")
    assert Enum.any?(first_tools, &(&1["name"] == "lookup"))

    assert_result.(JSON.decode!(second_body))

    assert %{outcome: :ok, value: %{text: "finished", tools: []}} =
             context
             |> entries()
             |> Enum.filter(&(&1.type == :call_finished))
             |> List.last()
             |> Map.fetch!(:data)
  end

  defp responses_call do
    """
    event: response.completed
    data: {"type":"response.completed","response":{"output":[{"type":"function_call","call_id":"call_lookup","name":"lookup","arguments":"{\\"q\\":\\"a\\"}"}]}}

    """
  end

  defp responses_text do
    """
    event: response.completed
    data: {"type":"response.completed","response":{"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"finished"}]}]}}

    """
  end

  defp anthropic_call do
    """
    event: message_start
    data: {"type":"message_start","message":{"usage":{"input_tokens":3}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_lookup","name":"lookup","input":{}}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"q\\":\\"a\\"}"}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}

    event: message_stop
    data: {"type":"message_stop"}

    """
  end

  defp anthropic_text do
    """
    event: message_start
    data: {"type":"message_start","message":{"usage":{"input_tokens":4}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"finished"}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}

    event: message_stop
    data: {"type":"message_stop"}

    """
  end
end
