defmodule ShifuTest do
  use ExUnit.Case, async: true

  test "the project compiles and loads" do
    assert Code.ensure_loaded?(Shifu)
  end
end
