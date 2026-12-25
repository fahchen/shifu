defmodule Shifu.Examples.PrintTape do
  @moduledoc "Prints subscribed Tape entries until the Run ends."

  @spec run(String.t()) :: :ok
  def run(id) do
    receive do
      {:shifu, ^id, {:entry, entry}} ->
        # Show the persisted entries to the person running the example.
        # credo:disable-for-next-line Credo.Check.Warning.IoInspect
        IO.inspect(entry.data, label: "#{entry.position} #{entry.type}")

        if entry.type == :run_finished, do: :ok, else: run(id)
    after
      5_000 -> raise "Session did not finish"
    end
  end
end
