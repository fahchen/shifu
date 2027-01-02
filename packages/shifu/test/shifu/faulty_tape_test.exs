defmodule Shifu.FaultyTapeTest do
  use ExUnit.Case, async: true

  alias Shifu.FaultyTape
  alias Shifu.Tape

  setup do
    faults = start_supervised!(FaultyTape)
    server = start_supervised!(Tape.Memory)
    opts = [server: server, faults: faults]
    %{faults: faults, opts: opts}
  end

  test "a fault for one line stays when another line is written at the same time", context do
    %{faults: faults, opts: opts} = context
    test = self()

    for n <- 1..200 do
      id = "s#{n}"

      FaultyTape.break_if(faults, :append, &match?([_id, "b" | _others], &1), fn _id,
                                                                                 _line,
                                                                                 _expected,
                                                                                 _entries,
                                                                                 _opts ->
        send(test, {:holding, self()})
        receive(do: (:go_on -> :ok))
      end)

      writers = %{
        "a" => Task.async(fn -> FaultyTape.append(id, "a", 0, [%{n: n}], opts) end),
        "b" => Task.async(fn -> FaultyTape.append(id, "b", 0, [%{n: n}], opts) end)
      }

      assert_receive {:holding, writer}
      # The other line is written while this one waits.
      assert Task.await(writers["a"]) == :ok
      assert Task.yield(writers["b"], 0) == nil
      send(writer, :go_on)
      assert Task.await(writers["b"]) == :ok
    end
  end
end
