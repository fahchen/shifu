defmodule Shifu.LineAsMainTest do
  @moduledoc """
  Whatever forks and rewinds a line has behind it, its Session is like that of a main
  line on which only the entries of its path were ever written.

  Random Tapes are written with what the default loop and two other plugins propose. Each
  line is then computed twice: as the kernel does it, and from its path alone, with new
  positions. In the second one no plugin can mistake one line for another.
  """

  use ExUnit.Case, async: true

  alias Shifu.DefaultLoop
  alias Shifu.Entry
  alias Shifu.Examples.Compaction
  alias Shifu.Fold
  alias Shifu.Forking
  alias Shifu.LinesTape
  alias Shifu.Model.Conversation
  alias Shifu.Plugin
  alias Shifu.Session

  @start {"main", 0}
  @tapes 150
  @steps 60

  # In the order in which they are asked for the next step.
  @proposing [Compaction, DefaultLoop]
  @plugins [
    {Compaction, summarize: &__MODULE__.summarize/1, keep: 2, max_tokens: 30},
    Forking,
    DefaultLoop
  ]

  # How often something is tried in a step. What can't be done there leaves the Tape as it is.
  @weights [
    propose: 6,
    finish: 5,
    input: 3,
    retract: 2,
    defer: 1,
    stop: 1,
    compact: 1,
    rewind: 1,
    take_over: 1,
    fork: 1
  ]
  @choices Enum.flat_map(@weights, fn {step, times} -> List.duplicate(step, times) end)

  def summarize(_messages), do: {:ok, "short"}

  test "a line is like one that was never forked or rewound" do
    seed = ExUnit.configuration()[:seed]

    for number <- 1..@tapes do
      :rand.seed(:exsss, {seed, number, 0})
      tape = Enum.reduce(1..@steps, LinesTape.new(), &step(&2, &1))

      for line <- Map.keys(tape.last),
          do: check(tape, line, "seed #{seed}, Tape #{number}, line #{inspect(line)}")
    end
  end

  defp check(tape, line, message) do
    session = session(tape, line)
    {plain, new} = from_path_alone(tape, line)

    for field <- [:private, :assigns, :run, :calls] do
      assert session |> Map.fetch!(field) |> translate(new) == Map.fetch!(plain, field),
             "#{message}, #{field}"
    end

    check_conversation(conversation(session), conversation(plain), message)
  end

  # The IDs are made of the positions.
  defp check_conversation(conversation, plain, message) do
    assert without_ids(conversation) == without_ids(plain), "#{message}, the conversation"

    ids = for {:assistant, answer, _results} <- conversation, tool <- answer.tools, do: tool.id
    assert ids == Enum.uniq(ids), "#{message}, the IDs"

    for {:assistant, answer, results} <- conversation,
        do: assert(length(answer.tools) == length(results), "#{message}, the results")
  end

  defp conversation(session), do: Conversation.messages(messages(session))
  defp messages(session), do: Map.get(session.assigns, :messages, [])

  defp without_ids(conversation) do
    Enum.map(conversation, fn
      {:assistant, answer, results} ->
        {:assistant, update_in(answer.tools, &Enum.map(&1, fn tool -> Map.delete(tool, :id) end)),
         results}

      other ->
        other
    end)
  end

  # The Sessions

  defp blank(line) do
    tool = %{description: nil, input_schema: %{}, output_schema: %{}}
    tools = Map.new(["a", "b", "mark", "rewind"], &{&1, tool})
    %{Fold.new(@plugins) | line: line, tools: tools}
  end

  # As the kernel does it, which passes over what the line has left.
  defp session(tape, line) do
    path = MapSet.new(path(tape, line))

    Enum.reduce(LinesTape.entries(tape), blank(line), fn entry, session ->
      cond do
        Entry.position(entry) in path -> Fold.apply_written(session, @plugins, entry)
        entry.line == line -> Session.skip(session, entry)
        true -> session
      end
    end)
  end

  # Also returns the new position of each entry.
  defp from_path_alone(tape, line) do
    path = path_entries(tape, line)
    new = path |> Enum.with_index(1) |> Map.new(fn {entry, n} -> {Entry.position(entry), n} end)

    session =
      Enum.reduce(path, blank("main"), fn entry, session ->
        moved = %{entry | data: translate(entry.data, new)}
        at = {"main", new[Entry.position(entry)]}
        Fold.apply_written(session, @plugins, Entry.put_position(moved, at, entry.written_at))
      end)

    {session, new}
  end

  defp path(tape, line), do: LinesTape.path(tape, LinesTape.tip(tape, line))

  defp path_entries(tape, line) do
    entries = Map.new(LinesTape.entries(tape), &{Entry.position(&1), &1})
    Enum.map(path(tape, line), &Map.fetch!(entries, &1))
  end

  # A term with the new positions in place of the old ones, wherever they are in it.
  defp translate(@start, _new), do: @start

  # A rewind goes on from what may not be on the path, which nobody should look at.
  defp translate({line, number}, new) when is_binary(line) and is_integer(number),
    do: {"main", Map.get(new, {line, number}, 0)}

  defp translate(tuple, new) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> translate(new) |> List.to_tuple()

  defp translate(list, new) when is_list(list), do: Enum.map(list, &translate(&1, new))
  defp translate(%DateTime{} = at, _new), do: at

  defp translate(%module{} = struct, new),
    do: struct(module, struct |> Map.from_struct() |> translate(new))

  defp translate(map, new) when is_map(map),
    do: Map.new(map, fn {key, value} -> {translate(key, new), translate(value, new)} end)

  defp translate(other, _new), do: other

  # The Tapes

  defp step(tape, number) do
    line = random_line(tape)
    step(Enum.random(@choices), tape, line, session(tape, line), number)
  end

  # The first one that doesn't pass decides, as in the kernel.
  defp step(:propose, tape, line, session, _number) do
    answer = Enum.find_value(@proposing, :pass, &proposed(&1, session))
    write(tape, line, next(answer, session))
  end

  defp step(:finish, tape, line, session, number) do
    case open(session) do
      [] -> tape
      calls -> write(tape, line, finished(session, Enum.random(calls), number))
    end
  end

  defp step(:input, tape, line, _session, number),
    do: write_in_run(tape, line, :model, Entry.input_received("m#{number}", "input #{number}"))

  # Any one that is on the path, also if the model has seen it, or it was taken back before.
  defp step(:retract, tape, line, _session, _number) do
    case for(%{type: :input_received, data: data} <- path_entries(tape, line), do: data.input_id) do
      [] -> tape
      ids -> write(tape, line, [DefaultLoop.retract_input(Enum.random(ids))])
    end
  end

  defp step(:defer, tape, line, session, _number) do
    case for({id, %{mode: :foreground, tool: tool}} <- open(session), tool != "model", do: id) do
      [] -> tape
      ids -> write(tape, line, [Entry.call_deferred(Enum.random(ids))])
    end
  end

  defp step(:stop, tape, _line, %{run: nil}, _number), do: tape

  defp step(:stop, tape, line, session, number) do
    ended =
      for {id, %{mode: :foreground}} <- open(session),
          do: Entry.call_finished(id, :cancelled, nil)

    stop = [Entry.stop_requested(:run, "s#{number}") | ended]

    write(
      tape,
      line,
      Enum.concat(stop, [Entry.run_finished(session.run.id, :cancelled, :stopped)])
    )
  end

  defp step(:compact, tape, line, _session, number) do
    upto = Enum.random([@start | path(tape, line)])
    write(tape, line, [DefaultLoop.compacted(upto, "summary #{number}")])
  end

  defp step(:rewind, tape, line, session, _number) do
    if idle?(session) and is_map_key(tape.last, line),
      do: LinesTape.go_on(tape, line, Enum.random([@start | path(tape, line)])),
      else: tape
  end

  # Goes on from the end of another line.
  defp step(:take_over, tape, line, session, _number) do
    others = Map.keys(tape.last) -- [line]

    if idle?(session) and others != [],
      do: LinesTape.go_on(tape, line, LinesTape.tip(tape, Enum.random(others))),
      else: tape
  end

  defp step(:fork, tape, line, _session, number) do
    requested = Entry.fork_requested(%{text: "go", from: nil}, source: {:app, "f#{number}"})
    tape = write_in_run(tape, line, :call, requested)
    fork = tape |> LinesTape.tip(line) |> Shifu.Kernel.Lines.child()

    tape
    |> LinesTape.go_on(fork, Enum.random([@start | path(tape, line)]))
    |> write_in_run(fork, :model, Entry.input_received({:shifu_fork, fork}, "task #{number}"))
  end

  defp random_line(tape), do: Enum.random(["main" | Map.keys(tape.last) -- ["main"]])
  defp write(tape, line, entries), do: Enum.reduce(entries, tape, &LinesTape.add(&2, line, &1))
  defp open(session), do: for({_id, %{outcome: nil}} = call <- session.calls, do: call)
  defp idle?(session), do: session.run == nil and open(session) == []

  # With a Run, if there is none yet.
  defp write_in_run(tape, line, kind, entry) do
    {_calls, run} = LinesTape.open(tape, LinesTape.tip(tape, line))
    write(tape, line, if(run, do: [entry], else: [Entry.run_started(kind, true), entry]))
  end

  # What a plugin says, `nil` if it passes.
  defp proposed(plugin, session) do
    case plugin.propose(Session.view(session, plugin)) do
      :pass -> nil
      {:ok, entries} -> {:ok, Enum.map(entries, &from(&1, plugin))}
      other -> other
    end
  end

  # What the kernel makes of it.
  defp next(:pass, %{run: nil}), do: []

  defp next(:pass, %{run: run} = session),
    do: if(Plugin.busy?(session), do: [], else: [Entry.run_finished(run.id, :completed)])

  defp next(:run, _session), do: [Entry.run_started(:model, false)]
  defp next({:fail, reason}, session), do: [Entry.run_finished(session.run.id, :failed, reason)]
  defp next({:ok, entries}, %{run: nil}), do: [Entry.run_started(:call, true) | entries]
  defp next({:ok, entries}, _session), do: entries
  defp next(_wait, _session), do: []

  # As the kernel notes who has proposed a call.
  defp from(%{type: :call_requested, data: %{source: nil}} = entry, plugin),
    do: put_in(entry.data.source, plugin)

  defp from(entry, _plugin), do: entry

  # An outcome, with what is written along with it.
  defp finished(session, {id, call}, number) do
    {outcome, value} = outcome(call, number)
    entry = Entry.call_finished(id, outcome, value)

    case Compaction.prepare_entry(Session.view(session, Compaction), entry) do
      {entry, added} -> [entry | added]
      entry -> [entry]
    end
  end

  defp outcome(%{tool: "model"}, number) do
    case :rand.uniform(5) do
      1 -> {:error, :overloaded}
      _well -> {:ok, %{text: "answer #{number}", tools: random_tools()}}
    end
  end

  defp outcome(%{tool: "compact"}, number), do: {:ok, "summary #{number}"}
  defp outcome(%{fork: true}, number), do: {:ok, "conclusion #{number}"}
  defp outcome(_call, number), do: {Enum.random([:ok, :error, :unknown]), "result #{number}"}

  defp random_tools do
    all = for(name <- ["a", "b"], do: %{name: name, args: %{}}) ++ [mark("one"), mark("two")]
    for _tool <- 1..3, :rand.uniform(2) == 1, do: Enum.random(all)
  end

  defp mark(name), do: %{name: "mark", args: %{"name" => name}}
end
