defmodule Shifu.Examples.SlackBridgeTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.SlackBridge
  alias Shifu.Fold
  alias Shifu.Session

  defmodule Silent do
    @moduledoc false
    def listen(_channel), do: :ok
  end

  @scenarios %{
    "one answer" => [],
    "two inputs" => [inputs: 2],
    "a tool and three inputs" => [plan: [["search"]], inputs: 3],
    "two inputs and a stop" => [inputs: 2, stops: 1],
    "posts that fail" => [inputs: 2, post_errors: 2],
    "posts that fail three times" => [inputs: 2, post_errors: 3],
    "posts that fail or that nobody knows of, and a stop" => [
      inputs: 2,
      post_errors: 1,
      post_unknowns: 1,
      stops: 1
    ],
    "posts in the background" => [inputs: 2, moves: 2],
    "posts in the background, one that fails, and a stop" => [
      inputs: 2,
      moves: 1,
      post_errors: 1,
      stops: 1
    ],
    "a model that answers when it is stopped, and two stops" => [inputs: 2, stops: 2, late: true],
    "a tool, another input and two stops" => [plan: [["search"]], inputs: 2, stops: 2]
  }

  for {name, scenario} <- @scenarios do
    test name do
      plugins = [{SlackBridge, channel: "#dev", slack: Silent}, DefaultLoop]
      assert break_everywhere(plugins, unquote(Macro.escape(scenario))) == []
    end
  end

  describe "a post that failed" do
    setup do
      plugins = [{SlackBridge, channel: "#dev", slack: Silent}, DefaultLoop]

      session =
        Fold.apply_entries(Fold.new(plugins), plugins, [
          Entry.run_started(:model, true),
          Entry.input_received("m1", "hello"),
          Entry.call_requested("model", %{}, source: DefaultLoop),
          Entry.call_finished({"main", 3}, :ok, %{text: "hi", tools: []}),
          Entry.call_requested("slack_post", %{"text" => "hi"}, source: SlackBridge, wake: false)
        ])

      %{session: session, plugins: plugins}
    end

    defp propose(context, entries) do
      context.session
      |> Fold.apply_entries(context.plugins, entries)
      |> Session.view(SlackBridge)
      |> SlackBridge.propose()
    end

    test "is tried again", context do
      assert {:ok, [%Entry{data: %{args: %{"text" => "hi"}}}]} =
               propose(context, [
                 Entry.call_finished({"main", 5}, :error, {:not_posted, :offline})
               ])
    end

    test "is not tried again if it was stopped", context do
      failed = Entry.call_finished({"main", 5}, :error, {:not_posted, :offline})
      assert propose(context, [Entry.stop_requested({"main", 5}, "s1"), failed]) == :pass

      assert propose(context, [
               Entry.stop_requested(:run, "s1"),
               failed,
               Entry.run_finished({"main", 1}, :cancelled, :stopped)
             ]) == :pass
    end

    test "doesn't take a try from the next answer", context do
      ask = Entry.call_requested("model", %{}, source: DefaultLoop)

      post =
        Entry.call_requested("slack_post", %{"text" => "yo"}, source: SlackBridge, wake: false)

      dropped = [
        Entry.call_finished({"main", 5}, :error, {:not_posted, :offline}),
        Entry.stop_requested(:run, "s1")
      ]

      next = [
        Entry.run_finished({"main", 1}, :cancelled, :stopped),
        Entry.run_started(:model, true),
        Entry.input_received("m2", "hello?"),
        ask,
        Entry.call_finished({"main", 11}, :ok, %{text: "yo", tools: []}),
        post,
        Entry.call_finished({"main", 13}, :error, {:not_posted, :offline}),
        post,
        Entry.call_finished({"main", 15}, :error, {:not_posted, :offline})
      ]

      assert {:ok, [%Entry{data: %{args: %{"text" => "yo"}}}]} = propose(context, dropped ++ next)
    end
  end
end
