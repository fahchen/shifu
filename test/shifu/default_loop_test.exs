defmodule Shifu.DefaultLoopTest do
  use ExUnit.Case, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Session

  setup do
    %{session: Fold.new([DefaultLoop])}
  end

  describe "asking the model" do
    test "happens for an input, and its answer finishes the Run", %{session: s} do
      assert next(s) == :pass

      s = fold(s, [Entry.input_received("m1", "hi")])
      assert {:propose, [request]} = next(s)
      assert request.data == %{executor: "model", args: %{}, source: DefaultLoop, meta: %{}}

      s = fold(s, [request])
      assert next(s) == {:wait, :calls}

      s = fold(s, [answer(2, "hello")])
      assert next(s) == {:propose, [Entry.run_finished(:done)]}

      s = fold(s, [Entry.run_finished(:done)])
      assert next(s) == :pass

      assert s.assigns.messages == [
               %{role: :user, position: 1, content: "hi"},
               %{role: :assistant, position: 3, content: %{text: "hello", tools: []}}
             ]
    end

    test "uses the arguments from the options" do
      plugins = [{DefaultLoop, request: %{model: "large"}}]

      s =
        plugins
        |> Fold.new()
        |> Fold.apply_entries(plugins, [Entry.input_received("m1", "hi")])

      assert {:propose, [%{data: %{args: %{model: "large"}}}]} = next(s)
    end

    test "refuses options it doesn't know" do
      assert_raise ArgumentError, fn -> Fold.new([{DefaultLoop, modell: "large"}]) end
    end

    test "goes on when an input arrived after the request", %{session: s} do
      s =
        s
        |> fold([Entry.input_received("m1", "hi")])
        |> ask()
        |> fold([Entry.input_received("m2", "and another thing"), answer(2, "hello")])
        |> ask()

      assert next(s) == {:wait, :calls}

      s = fold(s, [answer(5, "sure")])
      assert next(s) == {:propose, [Entry.run_finished(:done)]}
    end

    test "happens again after a request that failed", %{session: s} do
      s = s |> fold([Entry.input_received("m1", "hi")]) |> ask()

      assert {:propose, [_request]} =
               s |> fold([Entry.call_finished(2, :error, :overloaded)]) |> next()
    end

    test "waits for the foreground calls of other plugins", %{session: s} do
      s =
        fold(s, [
          Entry.input_received("m1", "hi"),
          Entry.call_requested("lint", %{}, source: SomePlugin)
        ])

      assert next(s) == {:wait, :calls}
    end

    test "leaves a Run that is being stopped to the kernel", %{session: s} do
      s =
        fold(s, [
          Entry.input_received("m1", "hi"),
          Entry.stop_requested(:run, "s1"),
          Entry.input_received("m2", "wait")
        ])

      assert next(s) == :pass
      assert {:propose, [_request]} = s |> fold([Entry.run_finished(:stopped)]) |> next()
    end

    test "ignores entries that are not for it", %{session: s} do
      assert fold(s, [Entry.custom("paused", nil)]).assigns == s.assigns
    end
  end

  defp fold(session, entries), do: Fold.apply_entries(session, [DefaultLoop], entries)
  defp next(session), do: session |> Session.view(DefaultLoop) |> DefaultLoop.next_step()

  # Writes the model request the loop asks for.
  defp ask(session) do
    assert {:propose, [%{data: %{executor: "model"}} = request]} = next(session)
    fold(session, [request])
  end

  defp answer(call_id, text), do: Entry.call_finished(call_id, :ok, %{text: text, tools: []})
end
