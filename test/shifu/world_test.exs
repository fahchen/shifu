defmodule Shifu.WorldTest do
  use ExUnit.Case, async: true

  test "a Session without a branch is not at rest" do
    refute Shifu.World.quiet?(%{id: "no such Session"})
  end

  test "a late answer in a Session that is gone is left out" do
    world = %{id: "no such Session", agent: Shifu.agent("no such Session")}
    assert Shifu.World.answer_after(world, fn -> :ok end) == :ok
  end
end
