# Time until 10 plugins have caught up with a Tape of 10,000 entries.
#
#     mix run bench/replay.exs

defmodule Bench.Count do
  use Shifu.Plugin, on_crash: :skip

  @impl Shifu.Plugin
  def init(_thread, _opts), do: %{private: %{n: 0}}

  @impl Shifu.Plugin
  def apply_entry(session, _entry), do: put_private(session, :n, session.private.n + 1)
end

# Nobody proposes anything here, which Shifu would warn about each time.
Logger.configure(level: :error)

entries = 10_000
{:ok, server} = Shifu.Tape.Memory.start_link([])
now = DateTime.utc_now()

inputs =
  for n <- 1..entries,
      do: Shifu.Entry.put_position(Shifu.Entry.input_received(n, "text"), {"main", n}, now)

storage = {Shifu.Tape.Memory, server: server}
:ok = "bench" |> Shifu.Tape.new(storage) |> Shifu.Tape.append("main", 0, inputs)

defmodule Bench.Replay do
  def caught_up(session) do
    case Shifu.status(session) do
      %{state: :ready, behind: 0} ->
        :ok

      _status ->
        Process.sleep(1)
        caught_up(session)
    end
  end
end

start = fn ->
  {:ok, session} =
    Shifu.start_session(
      id: "bench",
      tape: storage,
      plugins: for(n <- 1..10, do: {Bench.Count, as: :"count_#{n}"}),
      # No snapshot, or only the first start would see all entries.
      snapshot_every: 1_000_000
    )

  :ok = Bench.Replay.caught_up(session)
  session
end

for _time <- 1..5 do
  {microseconds, session} = :timer.tc(start)
  :ok = Shifu.close_session(session)

  # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
  IO.puts("#{div(microseconds, 1_000)} ms for #{entries} entries")
end
