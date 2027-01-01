defmodule Shifu.Plugins.Model.SummaryTest do
  use Shifu.SessionCase, async: true

  alias Shifu.FakeService
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Anthropic
  alias Shifu.Plugins.Model.Native
  alias Shifu.Plugins.Model.OpenAI.Responses

  @url "http://service.test/v1"
  @events {:response, 200, [{"content-type", "text/event-stream"}]}
  @refused {:response, 400, [{"content-type", "application/json"}]}

  # As documented under "Prefix checks on thinking blocks": the signature stands for all
  # that came before, and the service refuses a request in which that has changed.
  test "Anthropic takes the conversation after a summary, and what was thought since", context do
    session = start_with(context)
    for text <- ["one", "two", "three"], do: say(context, session, text)

    # Up to the first answer, so the second and the third stay.
    [_one, two, _three] = for %{type: :input_received} = entry <- entries(context), do: entry
    :ok = Shifu.append(session, "s1", DefaultLoop.compacted({"main", two.number - 1}, "so far"))
    for text <- ["four", "five"], do: say(context, session, text)

    assert [_four, {200, sent}] = asked()

    assert for(%{"role" => role, "content" => content} <- sent, do: {role, says(content)}) == [
             {"user", "so far"},
             {"user", "two"},
             {"assistant", ["text"]},
             {"user", "three"},
             {"assistant", ["text"]},
             {"user", "four"},
             {"assistant", ["thinking", "text"]},
             {"user", "five"}
           ]
  end

  test "nothing else of an answer from before a summary stays away" do
    thinking = %{"type" => "thinking", "thinking" => "", "signature" => "abc"}
    redacted = %{"type" => "redacted_thinking", "data" => "abc"}
    search = %{"type" => "server_tool_use", "id" => "s1", "name" => "web_search", "input" => %{}}
    text = %{"type" => "text", "text" => "hi"}
    said = Native.put(%{text: "hi", tools: []}, :anthropic, [thinking, redacted, search, text])

    assert sent(Anthropic, said) == [thinking, redacted, search, text]
    assert sent(Anthropic, Map.put(said, :before_summary, true)) == [search, text]
  end

  test "Responses gets all of it, because the service itself drops what no longer fits" do
    reasoning = %{"type" => "reasoning", "summary" => [], "encrypted_content" => "abc"}
    said = Native.put(%{text: nil, tools: []}, :responses, [reasoning])
    assert sent(Responses, Map.put(said, :before_summary, true)) == [reasoning]
  end

  defp start_with(context) do
    test = self()
    service = FakeService.start(&answer(&1, test))
    provider = {Anthropic, base_url: @url, req_options: service}

    start(context,
      plugins: [{Shifu.Plugins.Model, provider: provider, max_retries: 0}, DefaultLoop]
    )
  end

  defp say(context, session, text) do
    ended = Enum.count(types(context), &(&1 == :call_finished))
    :ok = send_and_wait(session, text, text)
    await(fn -> Enum.count(types(context), &(&1 == :call_finished)) > ended end)
    await(fn -> match?(%{run: nil}, Shifu.status(session)) end)
  end

  defp answer(%{body: body}, test) do
    messages = JSON.decode!(body)["messages"]
    status = if valid?(messages), do: 200, else: 400
    send(test, {:asked, {status, messages}})
    if status == 200, do: [@events, {:send, events(messages)}], else: [@refused, {:send, "{}"}]
  end

  defp valid?(messages) do
    Enum.all?(Enum.with_index(messages), fn
      {%{"content" => [%{"type" => "thinking", "signature" => signature} | _more]}, index} ->
        signature == signature(Enum.take(messages, index))

      _other ->
        true
    end)
  end

  defp signature(messages),
    do: messages |> :erlang.term_to_binary([:deterministic]) |> :erlang.md5() |> Base.encode16()

  defp events(messages) do
    blocks = [
      %{"type" => "thinking", "thinking" => "", "signature" => signature(messages)},
      %{"type" => "text", "text" => "ok"}
    ]

    content =
      for {block, index} <- Enum.with_index(blocks) do
        [
          %{"type" => "content_block_start", "index" => index, "content_block" => block},
          %{"type" => "content_block_stop", "index" => index}
        ]
      end

    events =
      List.flatten([
        %{"type" => "message_start", "message" => %{"usage" => %{}}},
        content,
        %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}},
        %{"type" => "message_stop"}
      ])

    Enum.map(events, &"data: #{JSON.encode!(&1)}\n\n")
  end

  # The requests after the summary.
  defp asked do
    all = for _input <- 1..5, do: assert_receive({:asked, _request})
    all |> Enum.map(&elem(&1, 1)) |> Enum.drop(3)
  end

  defp says(text) when is_binary(text), do: text
  defp says(blocks), do: Enum.map(blocks, & &1["type"])

  # What goes out for one answer.
  defp sent(provider, answer) do
    test = self()

    service =
      FakeService.start(fn %{body: body} ->
        send(test, {:body, JSON.decode!(body)})
        [@refused, {:send, "{}"}]
      end)

    config = provider.init(base_url: @url, req_options: service)
    messages = [{:assistant, answer, []}]
    request = %{params: %{}, system: nil, tools: [], messages: messages}
    assert {:error, _refused} = provider.request(request, fn _output -> :ok end, config)
    assert_receive {:body, body}
    body["input"] || body |> Map.fetch!("messages") |> hd() |> Map.fetch!("content")
  end
end
