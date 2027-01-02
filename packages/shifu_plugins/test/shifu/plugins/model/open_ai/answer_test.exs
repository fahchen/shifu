defmodule Shifu.Plugins.Model.OpenAI.AnswerTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.Model.OpenAI.Answer

  # The chunks are in the form the services document or send, see each test.

  test "puts the text together" do
    # OpenAI, with usage in a chunk of its own
    chunks = [
      delta(%{"role" => "assistant", "content" => "", "refusal" => nil}),
      delta(%{"content" => "Hel"}),
      delta(%{"content" => "lo"}),
      delta(%{}, "stop"),
      %{"choices" => [], "usage" => %{"total_tokens" => 9}}
    ]

    assert {[{:text, "Hel"}, {:text, "lo"}], {:ok, answer}} = finish(chunks)

    assert answer == %{
             text: "Hello",
             tools: [],
             finish_reason: "stop",
             usage: %{"total_tokens" => 9}
           }
  end

  test "puts tool calls together that come in pieces" do
    # OpenAI: the ID and name first, then the arguments by index
    chunks = [
      delta(%{"role" => "assistant", "content" => nil}),
      tool(0, %{"id" => "c1", "type" => "function"}, %{"name" => "search", "arguments" => ""}),
      tool(0, %{}, %{"arguments" => ~s({"q":)}),
      tool(1, %{"id" => "c2", "type" => "function"}, %{"name" => "read", "arguments" => "{}"}),
      tool(0, %{}, %{"arguments" => ~s( "a"})}),
      delta(%{}, "tool_calls")
    ]

    assert {[], {:ok, answer}} = finish(chunks)
    assert answer.text == nil

    assert answer.tools == [
             %{id: "c1", name: "search", args: %{"q" => "a"}},
             %{id: "c2", name: "read", args: %{}}
           ]
  end

  test "keeps tool calls apart that have the same index or none" do
    whole = fn index, id ->
      chunk = %{
        "id" => id,
        "type" => "function",
        "function" => %{"name" => "f", "arguments" => "{}"}
      }

      delta(%{"tool_calls" => [if(index, do: Map.put(chunk, "index", index), else: chunk)]})
    end

    for index <- [0, nil] do
      assert {[], {:ok, %{tools: [%{id: "c1"}, %{id: "c2"}]}}} =
               finish([whole.(index, "c1"), whole.(index, "c2"), delta(%{}, "stop")])
    end
  end

  test "takes the name once, even if every piece has it" do
    chunks = [
      tool(0, %{"id" => ""}, %{"name" => "f", "arguments" => "{"}),
      tool(0, %{"id" => "c1"}, %{"name" => "f", "arguments" => "}"}),
      delta(%{}, "tool_calls")
    ]

    assert {[], {:ok, %{tools: [%{id: "c1", name: "f", args: args}]}}} = finish(chunks)
    assert args == %{}
  end

  test "leaves out an ID that is missing, and refuses one that was used before" do
    missing = [
      tool(0, %{}, %{"name" => "a"}),
      tool(1, %{"id" => "c1"}, %{"name" => "b", "arguments" => " "}),
      delta(%{}, "tool_calls")
    ]

    assert {[], {:ok, %{tools: tools}}} = finish(missing)

    assert tools == [
             %{name: "a", args: %{}},
             %{id: "c1", name: "b", args: %{}}
           ]

    reused = [
      tool(0, %{"id" => "c1"}, %{"name" => "b", "arguments" => "{}"}),
      tool(1, %{"id" => "c1"}, %{"name" => "c", "arguments" => "{}"}),
      delta(%{}, "tool_calls")
    ]

    assert {[], {:error, {:invalid_tool_call, "c", "duplicate tool id"}}} = finish(reused)
  end

  test "keeps what services want back" do
    # Gemini signs tool calls, DeepSeek wants the reasoning
    signed = %{"id" => "c1", "extra_content" => %{"google" => %{"thought_signature" => "s"}}}

    chunks = [
      delta(%{"reasoning_content" => "Let me "}),
      delta(%{"reasoning_content" => "see."}),
      tool(0, signed, %{"name" => "f"}),
      delta(%{}, "tool_calls")
    ]

    assert {[{:reasoning, "Let me "}, {:reasoning, "see."}], {:ok, answer}} = finish(chunks)
    assert answer.extra == %{"reasoning_content" => "Let me see."}
    assert [%{extra: %{"extra_content" => %{"google" => _signature}}}] = answer.tools
  end

  test "tells reasoning once if it comes under both names" do
    both = %{"reasoning" => "Hm", "reasoning_content" => "Hm", "content" => "a"}

    assert {[{:reasoning, "Hm"}, {:text, "a"}], {:ok, %{extra: extra}}} =
             finish([delta(both, "stop")])

    assert extra == %{"reasoning" => "Hm", "reasoning_content" => "Hm"}
  end

  test "takes the first of several choices" do
    other = %{"index" => 1, "delta" => %{"content" => "b"}, "finish_reason" => "stop"}
    %{"choices" => [first]} = delta(%{"content" => "a"}, "stop")

    assert {[{:text, "a"}], {:ok, %{text: "a"}}} =
             finish([%{"choices" => [other]}, %{"choices" => [other, first]}])
  end

  test "takes a refusal as text" do
    assert {[{:text, "I can't"}], {:ok, %{text: "I can't"}}} =
             finish([delta(%{"refusal" => "I can't"}, "stop")])
  end

  test "takes the text from content in parts" do
    # Mistral
    thinking = %{"type" => "thinking", "thinking" => [%{"type" => "text", "text" => "Hm"}]}

    chunks = [
      delta(%{"content" => [thinking]}),
      delta(%{"content" => [thinking, %{"type" => "text", "text" => "a"}]}),
      delta(%{"content" => "b"}, "stop")
    ]

    assert {[{:text, "a"}, {:text, "b"}], {:ok, %{text: "ab"}}} = finish(chunks)
  end

  describe "an answer that is of no use" do
    test "broke off" do
      assert {_text, {:error, :cut_off}} = finish([delta(%{"content" => "Hel"})])
      assert finish([]) == {[], {:error, :cut_off}}
    end

    test "is one the service gave up on" do
      # vLLM, DeepSeek
      for reason <- ["abort", "error", "insufficient_system_resource", "aborted"] do
        assert {_text, {:error, {:unfinished_answer, ^reason}}} =
                 finish([delta(%{"content" => "Hel"}, reason)])

        # Without its arguments, it looks like a call of a tool without parameters.
        assert {[], {:error, {:unfinished_answer, ^reason}}} =
                 finish([tool(0, %{"id" => "c1"}, %{"name" => "f"}), delta(%{}, reason)])
      end
    end

    test "has tool calls and was cut short, but text alone is fine" do
      for reason <- ["length", "content_filter"] do
        assert {[], {:error, {:unfinished_answer, ^reason}}} =
                 finish([tool(0, %{"id" => "c1"}, %{"name" => "f"}), delta(%{}, reason)])

        assert {_text, {:ok, %{text: "Hel", finish_reason: ^reason}}} =
                 finish([delta(%{"content" => "Hel"}, reason)])
      end
    end

    test "has a tool call that can't be read" do
      not_json = "arguments are not a JSON object"

      for {name, arguments, why} <- [
            {"f", "{\"a\":", not_json},
            {"f", "[1]", not_json},
            {nil, "{}", "missing tool name"}
          ] do
        assert {[], {:error, {:invalid_tool_call, ^name, ^why}}} =
                 finish([
                   tool(0, %{"id" => "c1"}, %{"name" => name, "arguments" => arguments}),
                   delta(%{}, "tool_calls")
                 ])
      end
    end
  end

  defp finish(chunks) do
    {outputs, answer} =
      Enum.reduce(chunks, {[], %Answer{}}, fn chunk, {outputs, answer} ->
        {more, answer} = Answer.add(answer, chunk)
        {outputs ++ more, answer}
      end)

    {outputs, Answer.finish(answer)}
  end

  defp delta(delta, finish_reason \\ nil),
    do: %{"choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish_reason}]}

  defp tool(index, fields, function) do
    chunk = Map.merge(fields, %{"index" => index, "function" => function})
    delta(%{"tool_calls" => [chunk]})
  end
end
