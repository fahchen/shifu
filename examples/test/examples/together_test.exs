defmodule Shifu.Examples.TogetherTest do
  use Shifu.SessionCase, async: true

  alias Shifu.Chat
  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Backup
  alias Shifu.Examples.Files
  alias Shifu.Examples.SlackBridge

  @moduletag :tmp_dir

  # Every plugin with the tool it brings. Only the model is made up.
  test "a file is changed, with everything that goes with it", %{tmp_dir: dir} = context do
    File.write!(Path.join(dir, "a.ex"), "one")
    channel = start_supervised!(Chat)

    model = fn _args, %{session: state} ->
      edit = %{name: "edit_file", args: %{"path" => "a.ex", "old" => "one", "new" => "two"}}
      tools = if length(state.assigns.messages) == 1, do: [edit], else: []
      {:ok, %{text: "done", tools: tools}}
    end

    # They end after the model was asked again. If they were faster than the lint, it
    # would be told their result then, and not be woken for it.
    tests = fn ->
      await(fn -> Enum.count(entries(context), &(&1.data[:tool] == "model")) == 2 end)
      {:ok, :passed}
    end

    plugins = [
      {Files, root: dir},
      Backup,
      AutoLint,
      {BackgroundTests, test: tests},
      {SlackBridge, channel: channel, slack: Chat},
      DefaultLoop
    ]

    session = start(context, plugins: plugins, toolbox: %{"model" => [run: model]})
    :ok = Chat.say(channel, "m1", "please")
    done = fn -> Shifu.status(session).run == nil and Shifu.status(session).calls == %{} end
    await(fn -> length(Chat.posts(channel)) == 2 and done.() end)

    assert File.read!(Path.join(dir, "a.ex")) == "two"
    # The result of the tests wakes the model once more.
    assert Chat.posts(channel) == ["done", "done"]
    tools = for %{type: :call_requested, data: data} <- entries(context), do: data.tool
    assert Enum.sort(Enum.uniq(tools)) == ~w(backup edit_file lint model run_tests slack_post)
    outcomes = for %{type: :call_finished, data: data} <- entries(context), do: data.outcome
    assert Enum.uniq(outcomes) == [:ok]
  end
end
