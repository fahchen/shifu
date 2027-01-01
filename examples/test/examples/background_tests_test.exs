defmodule Shifu.Examples.BackgroundTestsTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.Examples.BackgroundTests
  alias Shifu.Plugins.DefaultLoop

  @edit ["edit_file"]

  @scenarios %{
    "two edits" => [plan: [@edit, @edit]],
    "two edits at once" => [plan: [["edit_file", "edit_file"]]],
    "an edit and a stop" => [plan: [@edit], stops: 1],
    "an edit and two more inputs" => [plan: [@edit], inputs: 3],
    "two edits, another input and a stop" => [plan: [@edit, @edit], inputs: 2, stops: 1],
    "tests of the model's own, then an edit" => [plan: [["run_tests", "edit_file"], @edit]],
    "tests of the model's own in the background, then edits" => [
      plan: [["run_tests"], @edit, @edit],
      moves: 1
    ],
    "an edit in the background and a stop" => [plan: [@edit, @edit], moves: 1, stops: 1],
    "three edits" => [plan: [@edit, @edit, @edit]],
    "two edits and two stops" => [plan: [@edit, @edit], stops: 2]
  }

  for {name, scenario} <- @scenarios do
    test name do
      assert break_everywhere([BackgroundTests, DefaultLoop], unquote(Macro.escape(scenario))) ==
               []
    end
  end
end
