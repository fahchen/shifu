defmodule Shifu.Tape.MemoryTest do
  use ExUnit.Case, async: true

  setup do
    %{storage: {Shifu.Tape.Memory, server: start_supervised!(Shifu.Tape.Memory)}}
  end

  use Shifu.TapeContract
end
