defmodule Shifu.Tape.MemoryTest do
  use ExUnit.Case, async: true

  setup do
    %{storage: {Shifu.Tape.Memory, server: start_supervised!(Shifu.Tape.Memory)}}
  end

  use Shifu.TapeContract

  test "the latest snapshot replaces the one before", %{tape: tape} do
    assert Tape.save_snapshot(tape, %{position: 1}) == :ok
    assert Tape.save_snapshot(tape, %{position: 2}) == :ok
    assert Tape.load_snapshot(tape) == {:ok, %{position: 2}}
  end
end
