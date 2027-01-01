defmodule Shifu.Tape.MemoryTest do
  use ExUnit.Case, async: true

  setup do
    server = start_supervised!(Shifu.Tape.Memory)
    %{server: server, storage: {Shifu.Tape.Memory, server: server}}
  end

  use Shifu.TapeContract

  test "the latest snapshot replaces the one before", %{tape: tape} do
    assert Tape.save_snapshot(tape, "main", %{number: 1}) == :ok
    assert Tape.save_snapshot(tape, "main", %{number: 2}) == :ok
    assert Tape.load_snapshot(tape, "main") == {:ok, %{number: 2}}
  end

  test "only the last ten snapshots of a line are kept", %{tape: tape} do
    for number <- 1..12, do: :ok = Tape.save_snapshot(tape, "main", %{number: number})
    assert Tape.load_snapshot(tape, "main", 3) == {:ok, %{number: 3}}
    assert Tape.load_snapshot(tape, "main", 2) == {:ok, nil}
  end

  test "a server that hangs is a timeout, and what was asked may still be done", context do
    %{server: server} = context
    tape = Tape.new("s_1", {Shifu.Tape.Memory, server: server, timeout: 50})
    :ok = :sys.suspend(server)

    assert Tape.append(tape, "main", 0, [entry(1, "a")]) == {:error, :timeout}
    assert Tape.read(tape) == {:error, :timeout}
    assert Tape.save_snapshot(tape, "main", %{number: 1}) == {:error, :timeout}
    assert Tape.load_snapshot(tape, "main") == {:error, :timeout}

    :ok = :sys.resume(server)
    assert Tape.read(context.tape) == {:ok, %{"main" => [entry(1, "a")]}}
    # No answer that comes late.
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "a server that is gone is no timeout", %{tape: tape} do
    :ok = stop_supervised!(Shifu.Tape.Memory)
    assert {:noproc, _call} = catch_exit(Tape.read(tape))
  end
end
