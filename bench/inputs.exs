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

{:ok, session} =
  Shifu.start_session(
    id: "bench",
    tape: {Shifu.Tape.Memory, server: tape},
    plugins: [Bench.Loop]
  )

# Sends an input and waits until it is written. Before `send_input` returned
# first, its answer was what it returned.
send_and_wait = fn id ->
  case Shifu.send_input(session, id, "hi") do
    :ok -> :ok
    {:ok, ref} -> Shifu.await_reply(ref)
  end
end

# The first input waits until the Session is ready.
:ok = send_and_wait.("first")

{microseconds, :ok} =
  :timer.tc(fn ->
    for id <- 1..inputs, do: :ok = send_and_wait.(id)
    :ok
  end)

# credo:disable-for-next-line Credo.Check.Refactor.IoPuts
IO.puts("#{microseconds / inputs} µs per input")
