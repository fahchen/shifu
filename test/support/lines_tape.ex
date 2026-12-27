defmodule Shifu.LinesTape do
  @moduledoc """
  Tapes with several lines, written the way the kernel writes them.

  Which entries are on the path of a line, and what numbers they have, is kept here
  in the plainest way there is: a list of positions for every position. Nothing of
  `Shifu.Kernel.Lines` is used.
  """

  alias Shifu.Entry

  @at ~U[2026-12-23 12:30:00Z]

  defstruct entries: [], paths: %{0 => []}, numbers: %{}, tips: %{}, highest: %{}

  @doc "A Tape without entries."
  def new, do: %__MODULE__{}

  @doc "The entries in the order of the Tape, without numbers."
  def entries(tape), do: Enum.reverse(tape.entries)

  @doc "The positions of the path that ends at `position`, oldest first."
  def path(tape, position), do: Enum.reverse(Map.fetch!(tape.paths, position))

  @doc "The last position of a line."
  def tip(tape, branch), do: Map.get(tape.tips, branch, 0)

  @doc "Writes an entry on a line."
  def add(tape, branch, %Entry{type: :branched, data: %{from: from}} = entry) do
    other = if from > 0, do: tape.highest[line(tape, from)], else: 0
    number = max(Map.get(tape.highest, branch, 0), other) + 1
    put(tape, branch, entry, from, number)
  end

  def add(tape, branch, entry),
    do: put(tape, branch, entry, tip(tape, branch), Map.get(tape.highest, branch, 0) + 1)

  defp line(tape, position), do: Enum.at(entries(tape), position - 1).branch

  defp put(tape, branch, entry, parent, number) do
    position = length(tape.entries) + 1
    entry = %{Entry.put_position(entry, position, @at) | branch: branch}

    %{
      tape
      | entries: [entry | tape.entries],
        paths: Map.put(tape.paths, position, [position | Map.fetch!(tape.paths, parent)]),
        numbers: Map.put(tape.numbers, position, number),
        tips: Map.put(tape.tips, branch, position),
        highest: Map.put(tape.highest, branch, number)
    }
  end

  @doc "The numbers of the calls without an outcome on a path, and whether a Run is open."
  def open(tape, tip) do
    all = List.to_tuple(entries(tape))

    Enum.reduce(path(tape, tip), {[], false}, fn position, {calls, run?} ->
      case elem(all, position - 1) do
        %{type: :call_requested} -> {[tape.numbers[position] | calls], true}
        %{type: :call_finished, data: data} -> {List.delete(calls, data.call_id), run?}
        %{type: :input_received} -> {calls, true}
        %{type: :run_finished} -> {calls, false}
        _other -> {calls, run?}
      end
    end)
  end

  @doc "Goes on from `from` on a line, and lays down what is open there."
  def branch(tape, branch, from) do
    tape = add(tape, branch, Entry.branched(from, nil))
    {calls, run?} = open(tape, tip(tape, branch))

    stop = if run? or calls != [], do: [Entry.stop_requested(:run, nil)], else: []
    ended = for call <- Enum.sort(calls), do: Entry.call_finished(call, :cancelled, :branched)
    finished = if run?, do: [Entry.run_finished(:stopped)], else: []

    Enum.reduce(stop ++ ended ++ finished, tape, &add(&2, branch, &1))
  end

  @doc "Some Tape with forks and rewinds."
  def random(steps) do
    Enum.reduce(1..steps, new(), fn step, tape -> random_step(tape, step) end)
  end

  defp random_step(tape, step) do
    lines = [nil | Map.keys(tape.tips) -- [nil]]
    branch = Enum.random(lines)

    case :rand.uniform(12) do
      1 -> fork(tape, "#{step}")
      2 -> rewind(tape, branch)
      _something_else -> write(tape, branch, step)
    end
  end

  defp fork(%{entries: []} = tape, name), do: write(tape, nil, name)
  defp fork(tape, name), do: branch(tape, name, :rand.uniform(length(tape.entries) + 1) - 1)

  # Back to somewhere on its path, or to a blank start.
  defp rewind(tape, branch) do
    case tip(tape, branch) do
      0 -> write(tape, branch, 0)
      tip -> branch(tape, branch, Enum.random([0 | path(tape, tip)]))
    end
  end

  defp write(tape, branch, step) do
    {calls, run?} = open(tape, tip(tape, branch))

    choices =
      [Entry.input_received("m#{step}", "hi"), Entry.custom("note", step)] ++
        [Entry.call_requested("work", %{}), Entry.assigned(%{step: step})] ++
        for(call <- calls, do: Entry.call_finished(call, :ok, step)) ++
        if(run? and calls == [], do: [Entry.run_finished(:done)], else: [])

    add(tape, branch, Enum.random(choices))
  end
end
