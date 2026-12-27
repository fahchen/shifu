# Time per input of a Session that ends a Run for each of them.
#
#     mix run bench/inputs.exs
#
# It uses the public API only, so it also runs against an earlier commit.

defmodule Bench.Loop do
  use Shifu.Plugin

  @impl Shifu.Plugin
  def propose(%{run: nil}), do: :pass
  def propose(_session), do: {:ok, [Shifu.Entry.run_finished(:done)]}
end

inputs = 1_000
{:ok, tape} = Shifu.Tape.Memory.start_link([])

{:ok, agent} =
  Shifu.start_session(
    id: "bench",
    tape: {Shifu.Tape.Memory, server: tape},
    plugins: [Bench.Loop]
  )

# The first input waits until the Session is ready.
:ok = Shifu.send_input(agent, "first", "hi")

{microseconds, :ok} =
  :timer.tc(fn ->
    for id <- 1..inputs, do: :ok = Shifu.send_input(agent, id, "hi")
    :ok
  end)

# credo:disable-for-next-line Credo.Check.Refactor.IoPuts
IO.puts("#{microseconds / inputs} µs per input")
