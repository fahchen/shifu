defmodule Shifu.Examples.BackupTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Examples.Backup

  @scenarios %{
    "two edits" => [plan: [["edit_file"], ["edit_file"]]],
    "two edits at once and a stop" => [plan: [["edit_file", "edit_file"]], stops: 1],
    "an edit and two more inputs" => [plan: [["edit_file"]], inputs: 3],
    "an edit, another input and two stops" => [plan: [["edit_file"]], inputs: 2, stops: 2],
    "a model that answers when it is stopped, and two stops" => [
      plan: [["edit_file"], ["edit_file"]],
      stops: 2,
      late: true
    ],
    "a backup in the background and a stop" => [
      plan: [["edit_file"], ["edit_file"]],
      moves: 1,
      stops: 1
    ]
  }

  for {name, scenario} <- @scenarios do
    test name do
      assert break_everywhere([Backup, DefaultLoop], unquote(Macro.escape(scenario))) == []
    end
  end
end
