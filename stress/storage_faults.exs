# Sessions whose storage fails at random: it answers with an error, hangs, is slow,
# loses the answer, or writes late, after the Session has given up waiting.
#
#     mix run stress/storage_faults.exs [--duration 1800] [--sessions 50] [--ops 40]
#       [--rate 0.03] [--storage-timeout 200] [--pause 40] [--seed N] [--stall 60]
#       [--limit S] [--stuck] [--log]
#
# `--duration` is in seconds, `--rate` the share of the calls of the storage that go
# wrong. With `--stuck` no append ever ends and nothing times it out, to see the
# watchdog at work. A Session passes what one of `faults.exs` does, and each stop ends the
# functions of the tools it covers within 1 second, also while the storage is broken.
# A stop that covers a fork covers the calls of its branch.

Code.require_file("support.exs", __DIR__)
Code.require_file("workload.exs", __DIR__)

defmodule Stress.Store do
  @moduledoc """
  A `Shifu.Tape.Memory` that goes wrong.

  Its options are those of the memory, and the seed, how often it goes wrong, and
  two counters: whether it does at all, and how many calls there were.
  """

  @behaviour Shifu.Tape

  alias Shifu.Tape.Memory
  alias Stress.Workload

  # More than one entry, so that a read in parts has several.
  @part 25

  @impl Shifu.Tape
  def append(id, expected, entries, opts) do
    if opts[:stuck], do: Process.sleep(:infinity)
    write = fn -> Memory.append(id, expected, entries, opts) end

    case fault(id, opts, [:late]) do
      :late -> late(opts, write)
      fault -> go(fault, opts, write)
    end
  end

  @impl Shifu.Tape
  def read(id, from, opts),
    do: go(fault(id, opts, []), opts, fn -> Memory.read(id, from, opts) end)

  @impl Shifu.Tape
  def read_part(id, from, opts) do
    go(fault(id, opts, []), opts, fn ->
      {:ok, entries} = Memory.read(id, from, opts)
      {part, rest} = Enum.split(entries, @part)
      {:ok, part, if(rest == [], do: :done, else: :more)}
    end)
  end

  @impl Shifu.Tape
  def save_snapshot(id, snapshot, opts),
    do: go(fault(id, opts, []), opts, fn -> Memory.save_snapshot(id, snapshot, opts) end)

  @impl Shifu.Tape
  def load_snapshot(id, opts),
    do: go(fault(id, opts, []), opts, fn -> Memory.load_snapshot(id, opts) end)

  @impl Shifu.Tape
  def load_snapshot(id, at_most, opts),
    do: go(fault(id, opts, []), opts, fn -> Memory.load_snapshot(id, at_most, opts) end)

  # The same numbers for the same seed, though the writer starts again and again.
  defp fault(id, opts, more) do
    call = :atomics.add_get(opts[:counters], 2, 1)
    number = :erlang.phash2({opts[:seed], id, call}, 1_000_000)

    if :atomics.get(opts[:counters], 1) == 1 and number < opts[:rate] * 1_000_000 do
      kinds = [:error, :exit, :lost_answer, :hang, :slow] ++ more
      kind = Enum.at(kinds, rem(number, length(kinds)))
      Workload.add({:storage, kind}, 1)
      kind
    end
  end

  defp go(nil, _opts, fun), do: fun.()
  defp go(:error, _opts, _fun), do: {:error, :broken}
  defp go(:exit, _opts, _fun), do: exit(:timeout)
  defp go(:hang, _opts, _fun), do: Process.sleep(:infinity)

  defp go(:lost_answer, _opts, fun) do
    _written = fun.()
    {:error, :lost_answer}
  end

  defp go(:slow, opts, fun) do
    Process.sleep(div(opts[:timeout], 2))
    fun.()
  end

  # The write goes on by itself, and the Session hears nothing of it.
  defp late(opts, write) do
    wait = opts[:timeout] + :rand.uniform(opts[:timeout])

    spawn(fn ->
      Process.sleep(wait)
      write.()
    end)

    Process.sleep(:infinity)
  end
end

defmodule Stress.StorageFaults do
  @moduledoc """
  Sessions on a storage that goes wrong.
  """

  alias Stress.Check
  alias Stress.Runs
  alias Stress.Workload

  # A stop has this long to end what it covers.
  @limit 1_000

  @spec main([String.t()]) :: :ok
  def main(argv) do
    options =
      Stress.options(argv,
        duration: 1_800,
        sessions: 50,
        ops: 40,
        rate: 0.03,
        storage_timeout: 200,
        pause: 40,
        hang: 60_000,
        stuck: false
      )

    options = if options.stuck, do: %{options | storage_timeout: :infinity}, else: options

    Workload.run(options, &session(options, &1), &play/1)
    Stress.say("passed: #{inspect(Workload.counts(), limit: :infinity, pretty: true)}")
  end

  defp session(options, id) do
    {:ok, memory} = Shifu.Tape.Memory.start_link([])
    counters = :atomics.new(2, [])
    :atomics.put(counters, 1, 1)

    opts = [
      server: memory,
      seed: options.seed,
      rate: options.rate,
      timeout: options.storage_timeout,
      counters: counters,
      stuck: options.stuck
    ]

    %{id: id, tape: {Stress.Store, opts}, memory: memory, counters: counters, options: options}
  end

  defp play(session) do
    Process.put(:watchers, [])
    acked = Workload.play(session, session.options.ops, &watch/3)
    Stress.Watchdog.waiting("the stops to end their tools")
    Enum.each(Process.get(:watchers), &Task.await(&1, 2 * @limit))

    # The storage is well again, and the last late write is over.
    :atomics.put(session.counters, 1, 0)
    Process.sleep(3 * session.options.storage_timeout)
    Workload.finish(session, acked)
  end

  # Called right before the stop is sent.
  defp watch(session, branch, target) do
    case covered(session, branch, target) do
      [] ->
        :ok

      covered ->
        sent = System.monotonic_time(:millisecond)
        watcher = Task.async(fn -> ended(session, {branch, target}, covered, sent) end)
        Process.put(:watchers, [watcher | Process.get(:watchers)])
        :ok
    end
  end

  # The functions that run now and that the stop is about. For the Run those are the
  # calls in the foreground, going by the Tape, with all of a branch that one of them
  # has opened.
  defp covered(session, branch, target) do
    running =
      for {call, _tool, pid, false} <- Runs.of(session.id), Process.alive?(pid), do: {call, pid}

    entries = session |> Workload.tape() |> Check.tree() |> Check.entries()

    calls =
      case target do
        :run -> foreground(session, branch, entries, running)
        call_id -> [{branch, call_id}]
      end

    forks =
      for %{type: :call_requested, data: %{fork: true}} = entry <- entries,
          {entry.branch, entry.number} in calls,
          do: Workload.child(entry.branch, entry.number)

    Enum.filter(running, fn {{line, _id} = call, _pid} ->
      call in calls or Enum.any?(forks, &below?(line, &1))
    end)
  end

  defp foreground(session, branch, entries, running) do
    background =
      for %{type: :call_deferred, branch: ^branch, data: %{call_id: id}} <- entries,
          into: MapSet.new(),
          do: {branch, id}

    forks =
      for %{type: :call_requested, branch: ^branch, data: %{fork: true}} = entry <- entries,
          do: {branch, entry.number}

    running = for {{^branch, _id} = call, _pid} <- running, do: call

    Enum.reject(running ++ forks, &(&1 in background or Runs.moved?(session.id, &1)))
  end

  defp below?(nil, _branch), do: false
  defp below?(line, branch), do: line == branch or String.starts_with?(line, branch <> "/")

  defp ended(session, target, covered, sent) do
    going = Enum.filter(covered, &going?(session, &1))
    took = System.monotonic_time(:millisecond) - sent

    cond do
      going == [] ->
        Workload.add(:tools_ended_by_a_stop, length(covered))
        Workload.add({:ended_within_ms, div(took, 100) * 100}, 1)

      took > @limit ->
        ids = Enum.map(going, &elem(&1, 0))
        problem = "the stop of #{inspect(target)} left #{inspect(ids)} running for #{took} ms"
        Workload.broken(session, problem)

      true ->
        Process.sleep(5)
        ended(session, target, covered, sent)
    end
  end

  defp going?(session, {id, pid}) do
    Process.alive?(pid) and
      Enum.any?(Runs.of(session.id), &match?({^id, _tool, ^pid, false}, &1))
  end
end

Stress.StorageFaults.main(System.argv())
