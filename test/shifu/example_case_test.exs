defmodule Shifu.ExampleCaseTest do
  use Shifu.ExampleCase, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Examples.AutoLint

  test "tells what is wrong, and when" do
    # The loop goes last, or it ends the Run before others get their turn.
    problems = break_everywhere([DefaultLoop, AutoLint], plan: [["edit_file"]])
    assert {:nothing, "a change is never linted (9)", tape} = List.keyfind(problems, :nothing, 0)
    assert tape =~ "9 run_finished %{meta: %{}, reason: :done}"
  end
end
