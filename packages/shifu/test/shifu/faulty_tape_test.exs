defmodule Shifu.FaultyTapeTest do
  use ExUnit.Case, async: true

  alias Shifu.FaultyTape
  alias Shifu.Tape

  test "a fault for one line stays while another line is written, and is used once" do
    faults = start_supervised!(FaultyTape)
    opts = [server: start_supervised!(Tape.Memory), faults: faults]
    FaultyTape.break_if(faults, :append, &match?([_id, "b" | _others], &1), :error)

    assert FaultyTape.append("s", "a", 0, [%{n: 1}], opts) == :ok
    assert FaultyTape.append("s", "b", 0, [%{n: 1}], opts) == {:error, :broken}
    assert FaultyTape.append("s", "b", 0, [%{n: 1}], opts) == :ok
  end
end
