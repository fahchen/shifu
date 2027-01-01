defmodule Shifu.Plugins.Model.ConversationTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Plugins.Model.Conversation

  @plugins [DefaultLoop]

  describe "messages/1" do
    test "are the inputs and answers" do
      messages = messages([input("hi"), request(), answer("hello"), input("bye")])

      assert messages == [
               {:user, "hi"},
               {:assistant, %{text: "hello", tools: []}, []},
               {:user, "bye"}
             ]
    end

    test "have the results right after the answer, in the order of the tools" do
      # 3 is the answer, the calls are 4 and 5
      messages =
        messages([
          input("hi"),
          request(),
          answer("wait", [tool("a"), tool("b", %{"x" => 1})]),
          tool_call("a", {{"main", 3}, 1}),
          tool_call("b", {{"main", 3}, 2}),
          Entry.call_finished({"main", 5}, :ok, "second"),
          input("faster"),
          Entry.call_finished({"main", 4}, :ok, "first")
        ])

      assert [{:user, "hi"}, {:assistant, answer, ["first", "second"]}, {:user, "faster"}] =
               messages

      assert answer.tools == [
               %{name: "a", args: %{}, id: "call_main_3_1"},
               %{name: "b", args: %{"x" => 1}, id: "call_main_3_2"}
             ]
    end

    test "keep the IDs the service gave" do
      messages = messages([input("hi"), request(), answer(nil, [Map.put(tool("a"), :id, "x9")])])
      assert [_input, {:assistant, %{tools: [%{id: "x9"}]}, [_no_result]}] = messages
    end

    test "make IDs that every service takes, on any line, and of no two answers the same" do
      answer = %{text: nil, tools: [tool("a")]}

      ids =
        for position <- [{"main", 3}, {"3", 3}, {"33", 1}, {"3/3", 1}, {"3/3/1", 12}] do
          message = %{role: :assistant, position: position, request: {"main", 2}, content: answer}

          assert [{:assistant, %{tools: [%{id: id}]}, _results}] =
                   Conversation.messages([message])

          assert id =~ ~r/^[a-zA-Z0-9_-]+$/
          id
        end

      assert ids == Enum.uniq(ids)
      # A plugin's own message may have no position.
      message = %{role: :assistant, content: answer}

      assert [{:assistant, %{tools: [%{id: "call_1"}]}, [_none]}] =
               Conversation.messages([message])
    end

    test "make IDs that are short enough, however many forks a line is in" do
      line = fn depth, last ->
        Enum.map_join(1..depth, "/", fn _fork -> "123" end) <> "/#{last}"
      end

      lines = for depth <- 1..40, last <- [4, 5], do: line.(depth, last)
      tools = for name <- ["a", "b"], do: tool(name)

      ids =
        for line <- lines, number <- [7, 123_456] do
          message = %{
            role: :assistant,
            position: {line, number},
            request: {line, number - 1},
            content: %{text: nil, tools: tools}
          }

          [{:assistant, %{tools: tools}, _results}] = Conversation.messages([message])
          for %{id: id} <- tools, do: id
        end

      ids = Enum.concat(ids)
      assert Enum.reject(ids, &(&1 =~ ~r/^[a-zA-Z0-9_-]{1,40}$/)) == []
      assert ids == Enum.uniq(ids)
    end

    test "take what another line wrote for seen, whatever its number" do
      # A fork: 5 of the main line came before all of it.
      messages = [
        %{role: :user, position: {"main", 5}, content: "one"},
        %{role: :user, position: {"6", 2}, content: "two"},
        %{role: :user, position: {"6", 4}, content: "three"},
        %{
          role: :assistant,
          position: {"6", 5},
          request: {"6", 3},
          content: %{text: "1", tools: []}
        }
      ]

      assert [{:user, "one"}, {:user, "two"}, {:assistant, %{text: "1"}, []}, {:user, "three"}] =
               Conversation.messages(messages)
    end

    test "say so if a tool has no result" do
      messages =
        messages([
          input("hi"),
          request(),
          answer(nil, [tool("a")]),
          tool_call("a", {{"main", 3}, 1})
        ])

      assert [_input, {:assistant, _answer, ["There is no result yet."]}] = messages
    end

    test "put what arrived during a request after its answer" do
      messages = messages([input("one"), request(), input("two"), input("three"), answer("1")])

      assert [{:user, "one"}, {:assistant, %{text: "1"}, []}, {:user, "two"}, {:user, "three"}] =
               messages
    end

    test "have only the result if a call was in the background but the model was not asked" do
      messages =
        messages([
          input("hi"),
          request(),
          answer(nil, [tool("a")]),
          tool_call("a", {{"main", 3}, 1}),
          Entry.call_deferred({"main", 4}, %{note: "job 7"}),
          Entry.call_finished({"main", 4}, :ok, "done")
        ])

      assert [{:user, "hi"}, {:assistant, _answer, ["done"]}] = messages
    end

    test "tell a result as a note once the model knows that the call is running" do
      entries = [
        input("hi"),
        request(),
        answer(nil, [tool("a", %{"x" => 1})]),
        tool_call("a", {{"main", 3}, 1}),
        Entry.call_deferred({"main", 4}, %{note: "job 7"}),
        request()
      ]

      running = "Running: job 7\nIt goes on in the background. Its result comes later."
      result = {:note, ~s(Result of a {"x":1}:\ndone)}

      # The result comes after the model answered
      assert [{:user, "hi"}, {:assistant, _answer, [^running]}, {:assistant, _ok, []}, ^result] =
               messages(
                 entries ++
                   [answer("ok", [], {"main", 6}), Entry.call_finished({"main", 4}, :ok, "done")]
               )

      # and while it is still answering
      assert [{:user, "hi"}, {:assistant, _answer, [^running]}, {:assistant, _ok, []}, ^result] =
               messages(
                 entries ++
                   [Entry.call_finished({"main", 4}, :ok, "done"), answer("ok", [], {"main", 6})]
               )
    end

    test "tell the results of a plugin's calls as notes" do
      messages =
        messages([
          input("hi"),
          Entry.call_requested("lint", %{}, source: SomePlugin),
          Entry.call_finished({"main", 2}, :ok, %{warnings: 2})
        ])

      assert messages == [{:user, "hi"}, {:note, ~s(Result of lint:\n{"warnings":2})}]
    end

    test "cope with a conversation that a plugin has shortened" do
      messages = [
        %{role: :user, content: "so far: nothing"},
        %{
          role: :tool,
          position: {"main", 8},
          source: {{"main", 5}, 1},
          name: "a",
          content: {:ok, "done"}
        },
        %{role: :assistant, content: %{text: "ok", tools: []}},
        %{
          role: :assistant,
          position: {"main", 10},
          request: {"main", 9},
          content: %{text: "fine", tools: []}
        }
      ]

      assert Conversation.messages(messages) == [
               {:user, "so far: nothing"},
               {:note, "Result of a:\ndone"},
               {:assistant, %{text: "ok", tools: []}, []},
               {:assistant, %{text: "fine", tools: []}, []}
             ]
    end

    test "start with the summary, also if the answer after it was asked for earlier" do
      # The answer came after 3, but the model had not seen that yet
      messages =
        messages([
          input("one"),
          request(),
          input("two"),
          answer("1"),
          request(),
          answer("2", [], {"main", 5}),
          DefaultLoop.compacted({"main", 3}, "one and two")
        ])

      assert [
               {:user, "one and two"},
               {:assistant, %{text: "1"}, []},
               {:assistant, %{text: "2"}, []}
             ] = messages
    end

    test "start with the summary, also if an answer before its end had to stay" do
      # The tool of 3 still runs in the background
      messages =
        messages([
          input("one"),
          request(),
          answer(nil, [tool("a")]),
          tool_call("a", {{"main", 3}, 1}),
          Entry.call_deferred({"main", 4}, %{note: "job 7"}),
          request(),
          answer("wait", [], {"main", 6}),
          input("two"),
          request(),
          answer("2", [], {"main", 9}),
          DefaultLoop.compacted({"main", 8}, "one, then two")
        ])

      assert [{:user, "one, then two"}, {:assistant, _asks, ["Running" <> _note]} | _later] =
               messages
    end

    test "say which answers the model gave while it still saw what a summary stands for" do
      # The summary at 7 comes while the request at 5 runs. The one at 9 is sent after it.
      messages =
        messages([
          input("one"),
          request(),
          answer("1"),
          input("two"),
          request(),
          input("three"),
          DefaultLoop.compacted({"main", 1}, "one"),
          answer("2", [], {"main", 5}),
          request(),
          answer("3", [], {"main", 9})
        ])

      assert [{:user, "one"} | said] = messages

      assert for({:assistant, answer, []} <- said, do: {answer.text, answer[:before_summary]}) ==
               [{"1", true}, {"2", true}, {"3", nil}]
    end

    test "tell how a call ended, and what the loop says about that" do
      again = "Look before you do it again."

      for {outcome, value, expected} <- [
            {:error, "no such file", "Error: no such file"},
            {:error, {:code, 2}, "Error: {:code, 2}"},
            {:error, {:exit, "** (RuntimeError) oops"},
             "Error: ** (RuntimeError) oops\nIt broke, and part of it may have been done. #{again}"},
            {:error, {:invalid_output, ["#/q: is missing", "#: is wrong"], %{"receipt" => "R-7"}},
             "Error: the output is wrong:\n#/q: is missing\n#: is wrong\n" <>
               ~s|Returned value: {"receipt":"R-7"}\n| <>
               "It ran, but what it returned isn't as expected. It may have been done. #{again}"},
            {:cancelled, nil, "Cancelled.\nIt was stopped. Part of it may have been done."},
            {:unknown, "no answer",
             "The outcome is unknown: no answer\nNobody knows whether it was done. #{again}"}
          ],
          do: assert(result(outcome, value) == expected)
    end

    test "tell why a call was not done, or its result is missing" do
      assert result(:denied, :unknown_tool) == "Not done, there is no such tool."
      assert result(:denied, :not_registered) == "Not done, there is no such tool."
      assert result(:denied, "off limits") == "Not done, it was denied: off limits"

      assert result(:denied, {:invalid_args, ["#/q: is missing", "#: is wrong"]}) ==
               "Not done, the arguments are wrong:\n#/q: is missing\n#: is wrong"

      assert "Not done.\nThe last 3 calls with these arguments failed" <> _more =
               result(:denied, {:keeps_failing, 3})

      assert result(:result_denied, %{was: :ok, reason: "a secret"}) ==
               "The result was denied: a secret\nIt was done, but its result can't be shown."
    end

    test "say so if a stop kept a tool from starting" do
      entries = [
        input("hi"),
        request(),
        answer(nil, [tool("a")]),
        Entry.stop_requested(:run, "s1")
      ]

      assert [_input, {:assistant, _answer, ["Cancelled.\nIt never started."]}] =
               messages(entries)
    end

    test "keep content that has parts, and turn other data into text" do
      parts = [%{type: "text", text: "hi"}]

      for {content, expected} <- [
            {parts, parts},
            {["a", "b"], ~s(["a","b"])},
            {[], "[]"},
            {%{event: "push"}, ~s({"event":"push"})}
          ],
          do: assert(messages([input(content)]) == [{:user, expected}])
    end
  end

  test "text/1 can show anything" do
    assert Conversation.text("hi") == "hi"
    assert Conversation.text(nil) == "null"
    assert Conversation.text(%{"a" => [1, true]}) == ~s({"a":[1,true]})
    assert Conversation.text({:a, "b"}) == ~s({:a, "b"})
    assert Conversation.text(<<255>>) == "<<255>>"
    assert Conversation.text(%{"a" => <<255>>}) == ~s(%{"a" => <<255>>})
  end

  defp messages(entries) do
    session = Fold.apply_entries(Fold.new(@plugins), @plugins, entries)
    Conversation.messages(session.assigns.messages)
  end

  defp result(outcome, value) do
    entries = [
      input("hi"),
      request(),
      answer(nil, [tool("a")]),
      tool_call("a", {{"main", 3}, 1}),
      Entry.call_finished({"main", 4}, outcome, value)
    ]

    assert [_input, {:assistant, _answer, [result]}] = messages(entries)
    result
  end

  defp input(content), do: Entry.input_received(make_ref(), content)
  defp request, do: Entry.call_requested("model", %{}, source: DefaultLoop)

  defp answer(text, tools \\ [], request \\ {"main", 2}),
    do: Entry.call_finished(request, :ok, %{text: text, tools: tools})

  defp tool(name, args \\ %{}), do: %{name: name, args: args}
  defp tool_call(name, source), do: Entry.call_requested(name, %{}, source: source)
end
