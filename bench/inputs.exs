# Time per input of a Session that ends a Run for each of them.
#
#     mix run bench/inputs.exs

defmodule Bench.Loop do
  use Shifu.Plugin

  @impl Shifu.Plugin
  def init(_thread, _opts), do: %{private: %{new: false}}

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :input_received}), do: put_private(session, :new, true)
  def apply_entry(session, %{type: :run_started}), do: put_private(session, :new, false)

  @impl Shifu.Plugin
  def propose(%{run: nil, private: %{new: true}}), do: :run
  def propose(_session), do: :pass
end

inputs = 1_000
{:ok, tape} = Shifu.Tape.Memory.start_link([])

{:ok, session} =
  Shifu.start_session(
    id: "bench",
    tape: {Shifu.Tape.Memory, server: tape},
    plugins: [Bench.Loop]
  )

# Sends an input and waits until it is written.
send_and_wait = fn id ->
  {:ok, ref} = Shifu.push(session, {:user, "hi"}, id: id)
  Shifu.await_reply(ref)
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
