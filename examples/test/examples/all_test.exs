defmodule Shifu.Examples.AllTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Examples.Approval
  alias Shifu.Examples.AutoLint
  alias Shifu.Examples.BackgroundTests
  alias Shifu.Examples.Backup
  alias Shifu.Examples.Pause
  alias Shifu.Examples.SlackBridge
  alias Shifu.Plugins.DefaultLoop

  defmodule Silent do
    @moduledoc false
    def listen(_channel), do: :ok
  end

  @plugins [
    Pause,
    Approval,
    Backup,
    AutoLint,
    BackgroundTests,
    {SlackBridge, channel: "#dev", slack: Silent},
    DefaultLoop
  ]

  @everything [
    plan: [["edit_file", "search"], ["edit_file", "deploy"]],
    inputs: 2,
    stops: 1,
    moves: 1,
    findings: 1,
    model_errors: 1,
    post_errors: 1
  ]

  @scenarios %{
    "an edit, then a deploy" => [plan: [["edit_file"], ["deploy"]]],
    "an edit and a deploy at once" => [plan: [["edit_file", "deploy"]]],
    "an edit and a stop" => [plan: [["edit_file"]], stops: 1],
    "a bit of everything" => @everything,
    "a bit of everything, and a model that answers when it is stopped" => [
      {:late, true} | @everything
    ],
    "a bit of everything, and values that tools and the user set" => [
      {:assigns, 3},
      {:unknowns, 1} | @everything
    ],
    "a bit of everything, and tools that the application starts" => [{:calls, 3} | @everything],
    "tools that the application starts, before and after a stop" => [calls: 4, stops: 2],
    "a bit of everything, and tools that break" => [
      {:crashes, 2},
      {:unknowns, 1} | @everything
    ]
  }

  for {name, scenario} <- @scenarios do
    test name do
      assert break_everywhere(@plugins, unquote(Macro.escape(scenario))) == []
    end
  end

  test "a bit of everything, and every plugin has an alias" do
    aliased =
      Enum.map(@plugins, fn
        {plugin, opts} -> {plugin, [as: :mine] ++ opts}
        plugin -> {plugin, as: :mine}
      end)

    assert break_everywhere(aliased, @everything) == []
  end

  test "a bit of everything, and a plugin that breaks in every way" do
    assert break_everywhere(@plugins, [faults: 4] ++ @everything) == []
  end

  test "a bit of everything, with snapshots" do
    assert break_everywhere(@plugins, [snapshot_every: 4] ++ @everything) == []
  end

  @tag :tmp_dir
  test "a bit of everything, with files and snapshots", %{tmp_dir: dir} do
    scenario = [tape: {Shifu.Tape.Jsonl, dir: dir}, snapshot_every: 4] ++ @everything
    assert break_everywhere(@plugins, scenario) == []
  end
end
