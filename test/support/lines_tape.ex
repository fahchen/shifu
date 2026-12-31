defmodule Shifu.LinesTape do
  @moduledoc """
  Tapes with several lines, written the way the kernel writes them.

  Which entries are on the path of a line is kept here in the plainest way there is: a
  list of positions for every position. Nothing of `Shifu.Kernel.Lines` is used.
  """

  alias Shifu.Entry

  @at ~U[2026-12-23 12:30:00.000000Z]
  @start {"main", 0}

  defstruct entries: [], paths: %{@start => []}, last: %{}

  @doc "A Tape without entries."
  def new, do: %__MODULE__{}

  @doc "The entries in the order they were written, which each line's own are in too."
  def entries(tape), do: Enum.reverse(tape.entries)

  @doc "The same as an adapter returns them."
  def lines(tape), do: tape |> entries() |> Enum.group_by(& &1.line)

  @doc "The positions of the path that ends at `position`, oldest first."
  def path(tape, position), do: Enum.reverse(Map.fetch!(tape.paths, position))

  @doc "The last position of a line."
  def tip(tape, line) do
    case tape.last do
      %{^line => number} -> {line, number}
      _nothing_yet -> @start
    end
  end

  @doc "Writes an entry on a line, a microsecond after the one before."
  def add(tape, line, %Entry{type: type, data: %{from: from}} = entry)
      when type in [:fork_started, :thread_rewound],
      do: put(tape, line, entry, from)

  def add(tape, line, entry), do: put(tape, line, entry, tip(tape, line))

  defp put(tape, line, entry, parent) do
    position = {line, Map.get(tape.last, line, 0) + 1}
    at = DateTime.add(@at, length(tape.entries), :microsecond)

    %{
      tape
      | entries: [Entry.put_position(entry, position, at) | tape.entries],
        paths: Map.put(tape.paths, position, [position | Map.fetch!(tape.paths, parent)]),
        last: Map.put(tape.last, line, elem(position, 1))
    }
  end

  @doc "The calls without an outcome on a path, and whether a Run is open."
  def open(tape, tip) do
    all = Map.new(tape.entries, &{Entry.position(&1), &1})

    Enum.reduce(path(tape, tip), {[], false}, fn position, {calls, run?} ->
      case all[position] do
        %{type: :call_requested} -> {[position | calls], true}
        %{type: :call_finished, data: data} -> {List.delete(calls, data.call_id), run?}
        %{type: :input_received} -> {calls, true}
        %{type: :run_finished} -> {calls, false}
        _other -> {calls, run?}
      end
    end)
  end

  @doc "Goes on from `from` on a line, and lays down what is open there."
  def go_on(tape, line, from) do
    {entry, left} =
      if is_map_key(tape.last, line) or line == "main",
        do: {Entry.thread_rewound(from, nil), :rewound},
        else: {Entry.fork_started(from), :forked}

    tape = add(tape, line, entry)
    {calls, run?} = open(tape, tip(tape, line))

    stop = if run? or calls != [], do: [Entry.stop_all()], else: []
    ended = for call <- Enum.sort(calls), do: Entry.call_finished(call, :cancelled, left)
    finished = if run?, do: [Entry.run_finished(:stopped)], else: []

    Enum.reduce(stop ++ ended ++ finished, tape, &add(&2, line, &1))
  end

  @doc "Some Tape with forks and rewinds."
  def random(steps) do
    Enum.reduce(1..steps, new(), fn step, tape -> random_step(tape, step) end)
  end

  defp random_step(tape, step) do
    line = Enum.random(["main" | Map.keys(tape.last) -- ["main"]])

    case :rand.uniform(12) do
      1 -> fork(tape, step)
      2 -> rewind(tape, line)
      _something_else -> write(tape, line, step)
    end
  end

  # As the kernel does it: from somewhere on the path of a line that asks for it there.
  defp fork(tape, step) do
    line = Enum.random(["main" | Map.keys(tape.last) -- ["main"]])

    tape =
      add(
        tape,
        line,
        Entry.fork_requested(%{text: "#{step}", from: nil}, source: {:app, "#{step}"})
      )

    {of, number} = tip = tip(tape, line)
    name = if of == "main", do: "#{number}", else: "#{of}/#{number}"
    go_on(tape, name, Enum.random([@start | path(tape, tip)]))
  end

  # Back to somewhere on its path, or to a blank start.
  defp rewind(tape, line) do
    case tip(tape, line) do
      @start -> write(tape, line, 0)
      tip -> go_on(tape, line, Enum.random([@start | path(tape, tip)]))
    end
  end

  defp write(tape, line, step) do
    {calls, run?} = open(tape, tip(tape, line))

    choices =
      [Entry.input_received("m#{step}", "hi"), Entry.custom_recorded("note", step)] ++
        [Entry.call_requested("work", %{}), Entry.assigns_changed(%{step: step})] ++
        for(call <- calls, do: Entry.call_finished(call, :ok, step)) ++
        if(run? and calls == [], do: [Entry.run_finished(:done)], else: [])

    add(tape, line, Enum.random(choices))
  end
end
