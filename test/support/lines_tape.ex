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

  @doc "The calls without an outcome on a path, and the open Run."
  def open(tape, tip) do
    all = Map.new(tape.entries, &{Entry.position(&1), &1})

    Enum.reduce(path(tape, tip), {[], nil}, fn position, {calls, run} ->
      case all[position] do
        %{type: :call_requested} -> {[position | calls], run}
        %{type: :call_finished, data: data} -> {List.delete(calls, data.call_id), run}
        %{type: :run_started} -> {calls, position}
        %{type: :run_finished} -> {calls, nil}
        _other -> {calls, run}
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
    {calls, run} = open(tape, tip(tape, line))

    ended = for call <- Enum.sort(calls), do: Entry.call_finished(call, :cancelled, left)
    finished = if run, do: [Entry.run_finished(run, :cancelled, left)], else: []

    Enum.reduce(ended ++ finished, tape, &add(&2, line, &1))
  end

  @doc "Some Tape with forks and rewinds."
  def random(steps) do
    Enum.reduce(1..steps, new(), fn step, tape -> random_step(tape, step) end)
  end

  @doc "The forks that are closed, and those below them."
  def closed(tape) do
    closed = for %{type: :fork_closed, line: line} <- tape.entries, do: line

    never =
      for %{type: :call_finished, data: %{call_id: {line, number}, meta: %{opened: false}}} <-
            tape.entries,
          do: if(line == "main", do: "#{number}", else: "#{line}/#{number}")

    closed = closed ++ never
    for line <- Map.keys(tape.last), Enum.any?(closed, &within?(line, &1)), do: line
  end

  defp within?(line, fork), do: line == fork or String.starts_with?(line, fork <> "/")

  @doc "What a fork was told for a call since it last reported, by the calls."
  def asked(tape, fork) do
    tape
    |> entries()
    |> Enum.filter(&(&1.line == fork))
    |> Enum.reduce([], fn
      %{type: :fork_started}, asked ->
        Enum.concat(asked, [opening(fork)])

      %{type: :input_received, data: %{input_id: {:shifu_fork, call}}}, asked ->
        Enum.concat(asked, [call])

      %{type: :fork_reported, data: %{fork: ^fork}}, _asked ->
        []

      %{type: :fork_closed}, _asked ->
        []

      _other, asked ->
        asked
    end)
  end

  @doc "The call that opened a fork."
  def opening(fork) do
    names = String.split(fork, "/")
    above = names |> Enum.drop(-1) |> Enum.join("/")
    {if(above == "", do: "main", else: above), names |> List.last() |> String.to_integer()}
  end

  defp random_line(tape),
    do: Enum.random(["main" | (Map.keys(tape.last) -- ["main"]) -- closed(tape)])

  defp random_step(tape, step) do
    line = random_line(tape)

    case :rand.uniform(12) do
      1 -> fork(tape, step)
      2 -> rewind(tape, line)
      _something_else -> write(tape, line, step)
    end
  end

  # As the kernel does it: from somewhere on the path of a line that asks for it there.
  defp fork(tape, step) do
    line = random_line(tape)
    tape = in_a_run(tape, line)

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

  # Every call is in one.
  defp in_a_run(tape, line) do
    case open(tape, tip(tape, line)) do
      {_calls, nil} -> add(tape, line, Entry.run_started(:call, true))
      _in_one -> tape
    end
  end

  # Back to somewhere on its path, or to a blank start.
  defp rewind(tape, line) do
    case tip(tape, line) do
      @start -> write(tape, line, 0)
      tip -> go_on(tape, line, Enum.random([@start | path(tape, tip)]))
    end
  end

  defp write(tape, line, step) do
    {calls, run} = open(tape, tip(tape, line))

    choices =
      [Entry.input_received("m#{step}", "hi"), Entry.custom_recorded("note", step)] ++
        [Entry.assigns_changed(%{step: step})] ++
        for(call <- calls, do: Entry.call_finished(call, :ok, step)) ++
        never_opened(tape, line, calls) ++
        if(run == nil, do: [Entry.run_started(:model, true)], else: []) ++
        if(run != nil, do: [Entry.call_requested("work", %{})], else: []) ++
        if(run != nil and calls == [], do: [Entry.run_finished(run, :completed)], else: []) ++
        if(line != "main", do: of_a_fork(tape, line, step, run == nil and calls == []), else: []) ++
        copies(tape, line)

    add(tape, line, Enum.random(choices))
  end

  # What opens the fork may have been written too late.
  defp never_opened(tape, line, calls) do
    for %{type: :call_requested, line: ^line, data: %{fork: true}} = entry <- tape.entries,
        Entry.position(entry) in calls,
        do: Entry.call_finished(Entry.position(entry), :cancelled, nil, %{opened: false})
  end

  defp of_a_fork(tape, line, step, at_rest?) do
    {above, _number} = opening(line)
    asked = asked(tape, line)
    told = Entry.input_received({:shifu_fork, {above, 1_000 + step}}, "go on", source: "parent")

    ended = [
      Entry.fork_reported(line, :ok, step, calls: asked),
      Entry.fork_closed(:closed, asked),
      Entry.fork_closed({:failed, step}, asked)
    ]

    [told | if(at_rest?, do: ended, else: [])]
  end

  # The oldest report of each fork that the line has no copy of.
  defp copies(tape, line) do
    copied = for %{type: :fork_reported, line: ^line, data: %{at: at}} <- tape.entries, do: at

    reports =
      for %{type: :fork_reported, line: fork, data: %{fork: fork, calls: []}} = entry <-
            entries(tape),
          elem(opening(fork), 0) == line and Entry.position(entry) not in copied,
          do: entry

    for entry <- Enum.uniq_by(reports, & &1.line),
        do: Entry.fork_reported(entry.line, :ok, nil, at: Entry.position(entry))
  end
end
