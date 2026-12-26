defmodule Shifu.Model.ProviderFormatsInSessionTest do
  use Shifu.SessionCase, async: true

  import Shifu.FakeService, only: [events: 1, stream: 0]

  alias Shifu.DefaultLoop
  alias Shifu.FakeService
  alias Shifu.Model.Anthropic
  alias Shifu.Model.OpenAI.Responses

  @tool_schema %{
    type: "object",
    properties: %{q: %{type: "string"}},
    required: ["q"]
  }

  test "Responses runs a tool and replays its matching result", context do
    run_tool_cycle(context, Responses, responses_call(), responses_text(), fn body ->
      input = body["input"]

      assert Enum.any?(
               input,
               &(&1["type"] == "function_call_output" and
                   &1["call_id"] == "call_lookup" and &1["output"] == "found a")
             )
    end)
  end

  test "Anthropic runs a tool and replays its matching result", context do
    run_tool_cycle(context, Anthropic, anthropic_call(), anthropic_text(), fn body ->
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

  defp run_tool_cycle(context, provider, call_events, text_events, assert_result) do
    service =
      FakeService.start([[stream(), events(call_events)], [stream(), events(text_events)]])

    owner = self()

    agent =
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
          provider_plugin(provider, service),
          {DefaultLoop, model_params: %{model: "integration-test"}}
        ]
      )

    :ok = Shifu.send_input(agent, "m1", "look up a")

    assert_receive {:tool_ran, "a"}, 1_000
    await(fn -> :run_finished in types(context) end)

    assert_receive {:request, 1, %{body: first_body}}
    assert_receive {:request, 2, %{body: second_body}}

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

  defp provider_plugin(provider, service),
    do: {Shifu.Model, provider: {provider, base_url: service.url, req_options: service.options}}

  defp responses_call do
    [
      %{
        "type" => "response.completed",
        "response" => %{
          "output" => [
            %{
              "type" => "function_call",
              "call_id" => "call_lookup",
              "name" => "lookup",
              "arguments" => ~s({"q":"a"})
            }
          ]
        }
      }
    ]
  end

  defp responses_text do
    [
      %{
        "type" => "response.completed",
        "response" => %{
          "output" => [
            %{
              "type" => "message",
              "role" => "assistant",
              "content" => [%{"type" => "output_text", "text" => "finished"}]
            }
          ]
        }
      }
    ]
  end

  defp anthropic_call do
    [
      %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 3}}},
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{
          "type" => "tool_use",
          "id" => "toolu_lookup",
          "name" => "lookup",
          "input" => %{}
        }
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "input_json_delta", "partial_json" => ~s({"q":"a"})}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{"type" => "message_delta", "delta" => %{"stop_reason" => "tool_use"}},
      %{"type" => "message_stop"}
    ]
  end

  defp anthropic_text do
    [
      %{"type" => "message_start", "message" => %{"usage" => %{"input_tokens" => 4}}},
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "text_delta", "text" => "finished"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}},
      %{"type" => "message_stop"}
    ]
  end
end
