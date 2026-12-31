defmodule Shifu.ReadmeTest do
  # Runs the code of the README as it stands there, with a model that is made up.
  use ExUnit.Case, async: true

  alias Shifu.FakeService

  @readme File.read!("README.md")
  @url ~s(base_url: "http://localhost:11434/v1")
  @dir ~s("tapes")
  @stream {:response, 200, [{"content-type", "text/event-stream"}]}

  @moduletag :tmp_dir

  setup context do
    on_exit(fn -> Shifu.close_session("s_1") end)

    [_before, start] = String.split(@readme, "## Getting started\n")
    [start, _after] = String.split(start, "\n## Design\n")

    blocks =
      for [_all, code] <- Regex.scan(~r/```elixir\n(.*?)```/s, start), do: code

    service =
      FakeService.start([
        [
          @stream,
          {:send,
           ~S(data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"roll_dice","arguments":"{\"count\":2}"}}]},"finish_reason":"tool_calls"}]}) <>
             "\n\ndata: [DONE]\n\n"}
        ],
        [
          @stream,
          {:send,
           ~S(data: {"choices":[{"index":0,"delta":{"content":"They show 3 and 5."},"finish_reason":"stop"}]}) <>
             "\n\ndata: [DONE]\n\n"}
        ]
      ])

    # Options go on the Tape, where an anonymous function can't be.
    %{blocks: blocks, binding: [dir: context.tmp_dir, service: Shifu.Held.name(service)]}
  end

  test "getting started gets an answer that used the tool", %{blocks: blocks, binding: binding} do
    [plugin, start, ask, key] = blocks

    # Only where the Tape and the service are is different.
    assert start =~ @url
    assert start =~ @dir

    start =
      start
      |> String.replace(@url, @url <> ", req_options: service")
      |> String.replace(@dir, "dir")

    {answer, _binding} = Code.eval_string(plugin <> start <> ask, binding)
    assert answer == "They show 3 and 5."

    assert_received {:request, 1, %{url: "http://localhost:11434/v1/chat/completions"} = first}
    assert %{"model" => "qwen2.5:1.5b", "tools" => [tool]} = JSON.decode!(first.body)
    assert tool["function"]["name"] == "roll_dice"

    assert_received {:request, 2, second}
    assert %{"messages" => [_input, _answer, result]} = JSON.decode!(second.body)
    assert [_first, _second] = JSON.decode!(result["content"])

    assert File.exists?(Path.join(binding[:dir], "s_1/main.jsonl"))

    # The options for a service with a key are fine, too.
    {[{Shifu.Secrets, _secrets}, {Shifu.Model, opts}], _binding} = Code.eval_string(key)

    assert {Shifu.Model.OpenAI, [base_url: "https://api.openai.com/v1"] ++ _rest} =
             opts[:provider]

    assert %{required_tools: ["read_secret"]} = Shifu.Model.init(Shifu.thread("readme"), opts)
  end
end
