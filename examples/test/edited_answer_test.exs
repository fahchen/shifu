defmodule Shifu.Plugins.Model.EditedAnswerTest do
  use Shifu.SessionCase, async: true

  import Shifu.ModelCase

  alias Shifu.Examples.Redactor
  alias Shifu.FakeService
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Anthropic
  alias Shifu.Plugins.Model.OpenAI.Responses
  alias Shifu.Toolbox

  defmodule Early do
    @moduledoc "Takes a word out of the text of an answer, like an application would."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def prepare_entry(_session, %{data: %{value: %{text: text}}} = entry) when is_binary(text),
      do: put_in(entry.data.value.text, String.replace(text, "sk-1", "***"))
  end

  defmodule Late do
    @moduledoc "The same, but only after everybody else."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def revise_entry(session, entry), do: Early.prepare_entry(session, entry)
  end

  defmodule Rename do
    @moduledoc "Corrects the name of a tool."
    use Shifu.Plugin

    @impl Shifu.Plugin
    def prepare_entry(_session, %{data: %{value: %{tools: [_first | _more]}}} = entry),
      do: update_in(entry.data.value.tools, fn tools -> Enum.map(tools, &rename/1) end)

    defp rename(tool), do: %{tool | name: "lookup"}
  end

  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream"}]}

  # What the service thinks can only be sent back as it was, and may say anything.
  @responses [
    %{"id" => "rs_1", "type" => "reasoning", "summary" => [], "encrypted_content" => "gAAsk-1"},
    %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "content" => [%{"type" => "output_text", "text" => "The key is sk-1.", "annotations" => []}]
    },
    %{
      "id" => "fc_1",
      "type" => "function_call",
      "call_id" => "call_1",
      "name" => "lookup",
      "arguments" => ~s({"q":"a"})
    }
  ]

  @anthropic [
    %{"type" => "thinking", "thinking" => "", "signature" => "EqQsk-1"},
    %{"type" => "text", "text" => "The key is sk-1."},
    %{"type" => "tool_use", "id" => "call_1", "name" => "lookup", "input" => %{"q" => "a"}}
  ]

  def secrets, do: ["sk-1"]

  for provider <- [Responses, Anthropic] do
    describe "with #{inspect(provider)}" do
      @describetag provider: provider

      test "an answer nobody edits goes back as it came", context do
        assert {[_input | answer], tape} = run(context, [model(context)])
        assert answer == sent_back(context, native(context))
        assert tape =~ "sk-1"
      end

      test "what a plugin takes out of it is gone, wherever the plugin stands", context do
        for {plugins, number} <-
              Enum.with_index([
                [Early, model(context)],
                [model(context), Early],
                [model(context), Late],
                [{Redactor, secrets: {__MODULE__, :secrets, []}}, model(context)]
              ]) do
          context = other(context, number)
          assert {[_input | answer], tape} = run(context, plugins)
          assert answer == sent_back(context, edited(context))
          refute tape =~ "sk-1"
        end
      end

      test "it also loses its reasoning if only the name of a tool changes", context do
        assert {[_input | answer], _tape} = run(context, [Rename, model(context)], "Lookup")
        assert answer == sent_back(context, edited("The key is sk-1.", context))
      end
    end
  end

  test "an answer that is changed too late is denied, not written", context do
    context = Map.put(context, :provider, Anthropic)
    events = [@events, {:send, events(Anthropic, @anthropic)}]
    session = start_with(context, [Late, Anthropic], [events])

    :ok = send_and_wait(session, "m1", "go")
    await(fn -> model_failed?(context) end)

    assert %{
             outcome: :result_denied,
             value: %{was: :ok, reason: {:changed_after, Shifu.Plugins.Model}}
           } =
             Enum.at(entries(context), 3).data

    refute written(context) =~ "sk-1"
  end

  test "a result of another tool may have anything under the same name", context do
    model = fn
      _args, %{session: %{assigns: %{messages: [_input]}}} ->
        {:ok, %{tools: [%{name: "lookup", args: %{}}]}}

      _args, _context ->
        {:ok, %{text: "Done."}}
    end

    mine = %{native: %{made_with: "steel"}}
    toolbox = %{"model" => [run: model], "lookup" => [run: fn _args, _context -> {:ok, mine} end]}

    plugins = [
      {Shifu.Plugins.Model, retry_delay: 0, provider: {Anthropic, base_url: @url}},
      DefaultLoop
    ]

    session = start(context, plugins: plugins, toolbox: toolbox, tools: %{"model" => Toolbox})

    :ok = send_and_wait(session, "m1", "go")
    await(fn -> List.last(types(context)) == :run_finished end)
    assert Enum.any?(entries(context), &match?(%{data: %{value: ^mine}}, &1))
  end

  defp other(context, number) do
    %{context | id: "#{context.id} #{number}"}
  end

  defp model(%{provider: provider}), do: provider

  # An answer that asks for a tool, and the end. Returns the conversation of the second
  # request and all that was written.
  defp run(context, plugins, name \\ "lookup") do
    items = context |> native() |> Enum.map(&rename(&1, name))
    last = events(context.provider, [text(context.provider, "Done.")])

    answers = [[@events, {:send, events(context.provider, items)}], [@events, {:send, last}]]

    session = start_with(context, plugins, answers)
    :ok = send_and_wait(session, "m1", "go")
    await(fn -> List.last(types(context)) == :run_finished end)
    assert_receive {:request, 2, %{body: body}}
    assert_receive {:request, 1, _request}

    body = JSON.decode!(body)
    {body["input"] || body["messages"], written(context)}
  end

  # The provider stands for the plugin that brings the model.
  defp start_with(context, plugins, answers, opts \\ []) do
    provider = {context.provider, base_url: @url, req_options: FakeService.start(answers)}

    plugins =
      Enum.map(
        plugins,
        &if(&1 == context.provider,
          do: {Shifu.Plugins.Model, retry_delay: 0, provider: provider},
          else: &1
        )
      )

    start(context,
      plugins: Enum.concat(plugins, [{DefaultLoop, opts}]),
      toolbox: %{"lookup" => [run: fn _args, _context -> {:ok, "found"} end]},
      snapshot_every: 1
    )
  end

  defp written(context) do
    {:ok, snapshot} = Shifu.Tape.load_snapshot(context.tape, "main")
    :erlang.term_to_binary({entries(context), snapshot})
  end

  defp rename(%{"name" => _name} = item, name), do: %{item | "name" => name}
  defp rename(item, _name), do: item

  defp native(%{provider: Responses}), do: @responses
  defp native(%{provider: Anthropic}), do: @anthropic

  defp edited(text \\ "The key is ***.", %{provider: provider}) do
    call =
      case provider do
        Responses -> Map.delete(List.last(@responses), "id")
        Anthropic -> List.last(@anthropic)
      end

    [text(provider, text), call]
  end

  defp text(Anthropic, text), do: %{"type" => "text", "text" => text}

  defp text(Responses, text) do
    %{
      "type" => "message",
      "role" => "assistant",
      "content" => [%{"type" => "output_text", "text" => text}]
    }
  end

  defp sent_back(%{provider: Responses}, items) do
    result = %{"type" => "function_call_output", "call_id" => "call_1", "output" => "found"}
    Enum.concat(items, [result])
  end

  defp sent_back(%{provider: Anthropic}, items) do
    result = %{"type" => "tool_result", "tool_use_id" => "call_1", "content" => "found"}
    [%{"role" => "assistant", "content" => items}, %{"role" => "user", "content" => [result]}]
  end

  defp events(Responses, items),
    do: sse([%{"type" => "response.completed", "response" => %{"output" => items}}])

  defp events(Anthropic, items) do
    blocks =
      for {item, index} <- Enum.with_index(items),
          event <- [
            %{"type" => "content_block_start", "index" => index, "content_block" => item},
            %{"type" => "content_block_stop", "index" => index}
          ],
          do: event

    sse(
      Enum.concat([
        [%{"type" => "message_start", "message" => %{"usage" => %{}}}],
        blocks,
        [
          %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}},
          %{"type" => "message_stop"}
        ]
      ])
    )
  end

  defp sse(events), do: Enum.map(events, &"event: #{&1["type"]}\ndata: #{JSON.encode!(&1)}\n\n")
end
