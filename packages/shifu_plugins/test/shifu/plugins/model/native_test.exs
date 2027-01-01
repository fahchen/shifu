defmodule Shifu.Plugins.Model.NativeTest do
  use ExUnit.Case, async: true

  alias Shifu.Plugins.Model.Native

  @items [%{"type" => "text", "text" => "hi"}]
  @answer %{text: "hi", tools: [%{id: "1", name: "read", args: %{}}], reasoning: "greet"}

  test "holds as long as nobody changes what the answer says" do
    answer = Native.put(@answer, :mine, @items)
    assert Native.intact?(answer)
    assert Native.items(answer, :mine) == @items
    assert Native.items(answer, :theirs) == nil

    # That isn't what it says.
    assert answer |> Map.put(:usage, %{}) |> Native.items(:mine) == @items

    for changed <- [
          %{answer | text: "ho"},
          %{answer | tools: []},
          Map.delete(answer, :reasoning),
          put_in(answer.native.items, []),
          put_in(answer.native.format, :theirs),
          %{answer | native: %{}}
        ] do
      refute Native.intact?(changed)
      assert Native.items(changed, :mine) == nil
      assert Native.items(changed, :theirs) == nil
    end
  end

  test "an answer without items has nothing to lose" do
    assert Native.intact?(@answer)
    assert Native.items(@answer, :mine) == nil
    assert Native.intact?("no answer at all")
  end
end
