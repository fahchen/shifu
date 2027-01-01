defmodule Shifu.Examples.PrintTape do
  @moduledoc "Prints subscribed Tape entries until nothing is left to do."

  @spec run(String.t()) :: :ok
  def run(id) do
    receive do
      {:shifu, ^id, {:entry, entry}} ->
        # Show the persisted entries to the person running the example.
        # credo:disable-for-next-line Credo.Check.Warning.IoInspect
        IO.inspect(entry.data, label: "#{entry.number} #{entry.type}")
        run(id)

      {:shifu, ^id, {:notice, {:idle, "main"}}} ->
        :ok
    after
      5_000 -> raise "Session did not finish"
    end
  end
end
