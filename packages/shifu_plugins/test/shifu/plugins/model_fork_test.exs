defmodule Shifu.Plugins.ModelForkTest do
  @moduledoc "A fork that asks another service than the line it is from."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.FakeService
  alias Shifu.Held
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model
  alias Shifu.Toolbox

  test "another service gets the text and tools, not what the first one thought", context do
    test = self()
    events = {:response, 200, [{"content-type", "text/event-stream"}]}

    said = fn delta, reason ->
      chunk = %{choices: [%{index: 0, delta: delta, finish_reason: reason}]}
      [events, {:send, "data: #{JSON.encode!(chunk)}\n\ndata: [DONE]\n\n"}]
    end

    call = %{
      index: 0,
      id: "call_1",
      function: %{name: "lookup", arguments: "{}"},
      extra_content: "signed by the first"
    }

    service =
      FakeService.start(fn %{url: url, body: body} ->
        send(test, {:asked, url, JSON.decode!(body)})

        if body =~ ~s("tool"),
          do: said.(%{content: "found it", reasoning_content: "thought"}, "stop"),
          else: said.(%{reasoning_content: "thought", tool_calls: [call]}, "tool_calls")
      end)

    model = fn url ->
      [
        {Model, retry_delay: 0, provider: {Model.OpenAI, base_url: url, req_options: service}},
        {DefaultLoop, model_params: %{model: "m"}},
        {Toolbox, tools: %{"lookup" => [run: fn _args, _context -> {:ok, "a"} end]}}
      ]
    end

    [model_plugin, loop, {Toolbox, tools: tools}] = model.("http://one.test")
    session = start(context, plugins: [model_plugin, loop], toolbox: Map.new(tools))
    :ok = send_and_wait(session, "m1", "look it up")
    assert_receive {:asked, "http://one.test" <> _path, _first}
    assert_receive {:asked, "http://one.test" <> _path, again}
    assert inspect(again) =~ "thought"
    assert inspect(again) =~ "signed by the first"
    await(fn -> Shifu.status(session).run == nil end)
    rest(context)

    :ok = fork_and_wait(session, "go on", id: "a", plugins: Held.name(model.("http://two.test")))

    assert_receive {:asked, "http://two.test" <> _path, %{"messages" => messages}}
    refute inspect(messages) =~ "thought"
    refute inspect(messages) =~ "signed by the first"
    assert Enum.any?(messages, &match?(%{"tool_calls" => [%{"id" => "call_1"}]}, &1))
    assert Enum.any?(messages, &match?(%{"content" => "found it"}, &1))
    assert await(fn -> outcome(context, "a") end) == {:ok, "found it"}
  end
end
