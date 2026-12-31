defmodule Shifu.Kernel.IndexTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Index
  alias Shifu.Kernel.Lines

  @call {"main", 3}

  setup do
    %{index: %Index{lines: %Lines{}, open: %{@call => 0, {"2", 5} => 0}}}
  end

  test "a try shows its output until there is another", %{index: index} do
    index = Index.retrying(index, @call, 2)
    refute Index.shown?(index, @call, 1)
    assert Index.shown?(index, @call, 2)
    refute Index.shown?(index, {"main", 4}, 1)
  end

  test "a call that is over stays so, also if it was about to be tried again", %{index: index} do
    index = index |> Index.close(@call) |> Index.retrying(@call, 2)
    refute Index.shown?(index, @call, 2)
  end

  test "a line with another process begins again, and no other one", %{index: index} do
    index = index |> Index.close(@call) |> Index.close({"2", 5}) |> Index.again("main")
    assert Index.shown?(index, @call, 1)
    refute Index.shown?(index, {"2", 5}, 1)
  end
end
