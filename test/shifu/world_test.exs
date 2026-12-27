defmodule Shifu.WorldTest do
  use ExUnit.Case, async: true

  test "a Session without a branch is not at rest" do
    refute Shifu.World.quiet?(%{id: "no such Session"})
  end
end
