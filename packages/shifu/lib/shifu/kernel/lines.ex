defmodule Shifu.Kernel.Lines do
  @moduledoc """
  What the lines of a Tape are to each other, computed from its entries.

  Each line counts its own entries, from 1 and without a gap. It goes on from its last
  entry, or from the position that a `:fork_started` or `:thread_rewound` entry of it
  names. So the path of a line is found by going back from its last entry, and where it
  doesn't go back one number at a time, that is kept in `jumps`.

  ## Forks

  A fork is named after the call that opened it, and its own line says how it is, see
  `t:how/0`. Once it is closed, so are all the forks below it.

  What a fork reports is for the line it was opened from. `reports/2` has those that line
  hasn't taken yet: it has an outcome to write for each call the fork was at work for, or,
  if there is none, a copy of the report. So nothing but the Tape has to get from one to
  the other.

  ## The order of two lines

  There is none, except that a line comes after what it goes on from. `merge/2` puts the
  entries of several lines into one order that keeps to that, by the time they were
  written.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Session

  @main "main"

  typed_structor do
    @typedoc """
      * `last` - the last number of each line
      * `jumps` - for each line its entries that go on from elsewhere, with where that is,
        newest first
      * `forks` - how each one is, see `t:fork/0`
      * `reports` - what forks have concluded with that wasn't taken yet, oldest first
      * `about` - the fork that each open call is about
      * `sent` - which IDs the application has sent to forks, see `sent?/3`
    """

    field :last, %{optional(Entry.line()) => Entry.line_number()}, default: %{}
    field :jumps, %{optional(Entry.line()) => [{Entry.line_number(), Entry.from()}]}, default: %{}
    field :forks, %{optional(Entry.line()) => fork()}, default: %{}
    field :reports, [report()], default: []
    field :about, %{optional(Entry.call_id()) => Entry.line()}, default: %{}
    field :sent, MapSet.t({Entry.line(), term()}), default: MapSet.new()
  end

  @typedoc """
  How a fork is.

    * `:requested` - its call is on the Tape, and the fork hasn't written anything
    * `:running` - it has something to do
    * `:idle` - it has reported since, and can go on
    * `:closed` - it can't go on
  """
  @type how :: :requested | :running | :idle | :closed

  @typedoc """
    * `limit` - the time limit for what it is asked to do, in milliseconds
    * `asked` - the calls that wait for its next report
    * `ended` - the calls about it that have ended, and that it hasn't named in a report
    * `copied` - the number of the last report that was copied to the line it is from
    * `never?` - its call says that it was never opened, so it stays closed if what opens it
      is written after all
  """
  @type fork :: %{
          how: how(),
          limit: pos_integer() | nil,
          asked: [Entry.call_id()],
          ended: [Entry.call_id()],
          copied: non_neg_integer(),
          never?: boolean()
        }

  @typedoc "What is at that number of the line of a fork, and which calls wait for it."
  @type report :: %{
          fork: Entry.line(),
          number: Entry.line_number(),
          calls: [Entry.call_id()],
          outcome: {Entry.outcome(), value :: term(), meta :: map()}
        }

  @new %{how: :requested, limit: nil, asked: [], ended: [], copied: 0, never?: false}

  @typedoc "A stretch of a path: the numbers of a line from the first to the last."
  @type stretch :: {Entry.line(), Entry.line_number(), Entry.line_number()}

  @doc "The name of the main line."
  @spec main() :: Entry.line()
  def main, do: @main

  @doc "The name of the fork that a call opens."
  @spec child(Entry.call_id()) :: Entry.line()
  def child({@main, number}), do: Integer.to_string(number)
  def child({line, number}), do: "#{line}/#{number}"

  @doc "The call that opened a fork."
  @spec opening(Entry.line()) :: Entry.call_id()
  def opening(fork) do
    number = fork |> String.split("/") |> List.last() |> String.to_integer()
    {parent(fork), number}
  end

  @doc """
  The number of the call on the main line that a fork is from, however many forks are in
  between.
  """
  @spec opened_at(Entry.line()) :: Entry.line_number()
  def opened_at(fork), do: fork |> String.split("/") |> hd() |> String.to_integer()

  @doc "The line that a fork was opened from."
  @spec parent(Entry.line()) :: Entry.line()
  def parent(fork) do
    case fork |> String.split("/") |> Enum.drop(-1) do
      [] -> @main
      names -> Enum.join(names, "/")
    end
  end

  @doc """
  The neighbour of a line in the tree on the way to another one, `nil` to itself: a fork of
  its own, or the line it was opened from.
  """
  @spec toward(Entry.line(), Entry.line()) :: Entry.line() | nil
  def toward(line, line), do: nil

  def toward(line, other) do
    {names, further} = {names(line), names(other)}

    if further != names and List.starts_with?(further, names),
      do: further |> Enum.take(length(names) + 1) |> Enum.join("/"),
      else: parent(line)
  end

  defp names(@main), do: []
  defp names(fork), do: String.split(fork, "/")

  @doc "Takes the next entry of a line."
  @spec add(t(), Entry.t()) :: t()
  def add(%__MODULE__{} = lines, %Entry{line: line, number: number} = entry) do
    next = last(lines, line) + 1

    if number != next do
      raise ArgumentError,
            "expected the entry #{next} of the line #{inspect(line)}, " <>
              "got: #{inspect(number)}"
    end

    note(%{lines | last: Map.put(lines.last, line, number), sent: sent(lines.sent, entry)}, entry)
  end

  # The Session of the main line has its own, as long as there is anything to ask.
  defp sent(sent, %Entry{line: @main}), do: sent

  defp sent(sent, %Entry{line: line} = entry) do
    case Session.id_key(entry) do
      nil -> sent
      key -> MapSet.put(sent, {line, key})
    end
  end

  @doc "Whether the application has sent this entry to a fork before, whatever is in it."
  @spec sent?(t(), Entry.line(), Entry.t()) :: boolean()
  def sent?(%__MODULE__{sent: sent}, fork, %Entry{} = entry),
    do: MapSet.member?(sent, {fork, Session.id_key(entry)})

  @doc "Takes entries that are in an order of the Tape."
  @spec add_all(t(), [Entry.t()]) :: t()
  def add_all(%__MODULE__{} = lines, entries), do: Enum.reduce(entries, lines, &add(&2, &1))

  defp note(lines, %Entry{type: :fork_started, line: line} = entry) do
    lines
    |> jump(entry)
    |> change(line, &%{&1 | how: :running, asked: [opening(line)]})
  end

  defp note(lines, %Entry{type: :thread_rewound} = entry), do: jump(lines, entry)

  # Two lines have no order, so this may come after what the fork has written.
  defp note(lines, %Entry{type: :call_requested, data: %{fork: true, args: args}} = entry) do
    call = Entry.position(entry)

    lines = put_in(lines.about[call], child(call))
    change(lines, child(call), &%{&1 | limit: args[:timeout]})
  end

  defp note(
         lines,
         %Entry{type: :call_requested, data: %{fork: :continue, args: %{"line" => fork}}} = entry
       ),
       do: put_in(lines.about[Entry.position(entry)], fork)

  # Only on its own line. A fork cancels for itself what is open where it goes on from.
  defp note(lines, %Entry{
         type: :call_finished,
         line: line,
         data: %{call_id: {line, _number} = call, meta: meta}
       }) do
    name = child(call)
    lines = ended(lines, call)

    case lines.forks do
      %{^name => _fork} when meta.opened == false -> change(lines, name, &%{&1 | never?: true})
      %{^name => %{how: :requested}} -> change(lines, name, &%{&1 | how: :closed})
      _opened_or_no_fork -> lines
    end
  end

  defp note(lines, %Entry{type: :run_started, line: line}) when line != @main,
    do: change(lines, line, &%{&1 | how: :running})

  defp note(lines, %Entry{
         type: :input_received,
         line: line,
         data: %{input_id: {:shifu_fork, call}}
       })
       when line != @main,
       do: change(lines, line, &%{&1 | asked: Enum.uniq(Enum.concat(&1.asked, [call]))})

  defp note(lines, %Entry{type: :fork_reported, line: line, data: %{fork: line} = data} = entry) do
    lines
    |> reported(entry, data.calls, {data.outcome, data.value, data.meta})
    |> change(line, &%{&1 | how: :idle, asked: [], ended: &1.ended -- data.calls})
  end

  # The line it is from has a copy.
  defp note(lines, %Entry{type: :fork_reported, data: %{fork: fork, at: {fork, number}}}) do
    lines = change(lines, fork, &%{&1 | copied: number})
    %{lines | reports: Enum.reject(lines.reports, &(&1.fork == fork and &1.number == number))}
  end

  # Nobody is left to take what its own forks have concluded with. What is further below
  # belongs to the lines there.
  defp note(lines, %Entry{type: :fork_closed, line: line, data: data} = entry) do
    lines = %{lines | reports: Enum.reject(lines.reports, &(parent(&1.fork) == line))}

    lines =
      case data do
        %{reason: {:failed, reason}} -> reported(lines, entry, data.calls, {:error, reason, %{}})
        %{calls: []} -> lines
        %{calls: calls} -> reported(lines, entry, calls, {:cancelled, nil, %{}})
      end

    change(lines, line, &%{&1 | how: :closed, asked: [], ended: []})
  end

  defp note(lines, %Entry{}), do: lines

  defp jump(lines, %Entry{line: line, number: number, data: %{from: from}}),
    do: %{lines | jumps: Map.update(lines.jumps, line, [{number, from}], &[{number, from} | &1])}

  defp change(lines, fork, fun) do
    changed = fun.(Map.get(lines.forks, fork, @new))
    changed = if changed.never?, do: %{changed | how: :closed}, else: changed
    %{lines | forks: Map.put(lines.forks, fork, changed)}
  end

  # The fork may have reported for it, or does so later and names it all the same.
  # A closed fork takes no more, whatever order the two lines are read in.
  defp ended(lines, call) do
    {fork, about} = Map.pop(lines.about, call)
    lines = %{lines | about: about}

    cond do
      Enum.any?(lines.reports, &(call in &1.calls)) ->
        left = for report <- lines.reports, report.calls != [call], do: without(report, call)
        %{lines | reports: left}

      match?(%{how: how} when how != :closed, lines.forks[fork]) ->
        change(lines, fork, &%{&1 | ended: [call | &1.ended]})

      true ->
        lines
    end
  end

  defp without(report, call), do: %{report | calls: List.delete(report.calls, call)}

  defp reported(lines, %Entry{line: fork, number: number}, calls, outcome) do
    %{copied: copied, ended: ended} = Map.get(lines.forks, fork, @new)
    waiting = calls -- ended

    if waiting == [] and (calls != [] or number <= copied) do
      lines
    else
      report = %{fork: fork, number: number, calls: waiting, outcome: outcome}
      %{lines | reports: Enum.concat(lines.reports, [report])}
    end
  end

  @doc "How a fork is, `nil` if there is none of that name."
  @spec how(t(), Entry.line()) :: how() | nil
  def how(%__MODULE__{forks: forks}, fork) do
    case forks do
      %{^fork => %{how: how}} -> if(closed_above?(forks, fork), do: :closed, else: how)
      _no_such_one -> nil
    end
  end

  defp closed_above?(forks, fork) do
    case parent(fork) do
      @main -> false
      above -> match?(%{^above => %{how: :closed}}, forks) or closed_above?(forks, above)
    end
  end

  @doc "The calls that wait for the next report of a fork, in the order they are on its line."
  @spec asked(t(), Entry.line()) :: [Entry.call_id()]
  def asked(%__MODULE__{forks: forks}, fork), do: Map.get(forks, fork, @new).asked

  @doc "The time limit for what a fork is asked to do, in milliseconds."
  @spec limit(t(), Entry.line()) :: pos_integer() | nil
  def limit(%__MODULE__{forks: forks}, fork), do: Map.get(forks, fork, @new).limit

  @doc "The forks that aren't closed, of all lines or of one."
  @spec open_forks(t(), Entry.line() | nil) :: [Entry.line()]
  def open_forks(%__MODULE__{forks: forks} = lines, line \\ nil) do
    for {fork, %{how: how}} <- forks,
        how != :closed,
        line == nil or parent(fork) == line,
        how(lines, fork) != :closed,
        do: fork
  end

  @doc "The forks below a line that are on the Tape and aren't closed, each after those below it."
  @spec open_below(t(), Entry.line()) :: [Entry.line()]
  def open_below(%__MODULE__{last: last} = lines, line) do
    open = for fork <- open_forks(lines), below?(fork, line), is_map_key(last, fork), do: fork
    Enum.sort_by(open, &{-length(names(&1)), &1})
  end

  @doc "The calls that wait for the next report of a fork and have no outcome yet."
  @spec waiting(t(), Entry.line()) :: [Entry.call_id()]
  def waiting(%__MODULE__{forks: forks}, fork) do
    %{asked: asked, ended: ended} = Map.get(forks, fork, @new)
    asked -- ended
  end

  @doc "Whether a fork below a line has something to do."
  @spec running?(t(), Entry.line()) :: boolean()
  def running?(%__MODULE__{forks: forks} = lines, line) do
    Enum.any?(forks, fn {fork, %{how: how}} ->
      how == :running and below?(fork, line) and how(lines, fork) == :running
    end)
  end

  @doc "Whether a fork was opened from a line, or from a fork below that."
  @spec below?(Entry.line(), Entry.line()) :: boolean()
  def below?(@main, _line), do: false
  def below?(_fork, @main), do: true
  def below?(fork, line), do: String.starts_with?(fork, line <> "/")

  @doc """
  What the forks of a line have reported that it hasn't taken yet, oldest first. One that is
  closed takes nothing more.
  """
  @spec reports(t(), Entry.line()) :: [report()]
  def reports(%__MODULE__{reports: reports} = lines, line),
    do:
      for(report <- reports, parent(report.fork) == line, how(lines, line) != :closed, do: report)

  @doc "Whether a line, or a fork below it, has yet to take what a fork of its own has reported."
  @spec untaken?(t(), Entry.line()) :: boolean()
  def untaken?(%__MODULE__{reports: reports} = lines, line) do
    Enum.any?(reports, fn %{fork: fork} ->
      below?(fork, line) and how(lines, parent(fork)) != :closed
    end)
  end

  @doc "The last number of a line, 0 if it has none."
  @spec last(t(), Entry.line()) :: non_neg_integer()
  def last(%__MODULE__{last: last}, line), do: Map.get(last, line, 0)

  @doc "Where a line is: the position of its last entry."
  @spec tip(t(), Entry.line()) :: Entry.from()
  def tip(%__MODULE__{} = lines, line), do: {line, last(lines, line)}

  @doc """
  Whether a line has ever been at a position: it is one of the line, or one that the
  line has gone on from. `{"main", 0}`, a blank start, counts.
  """
  @spec been_at?(t(), Entry.line(), Entry.from()) :: boolean()
  def been_at?(%__MODULE__{}, _line, {@main, 0}), do: true

  def been_at?(%__MODULE__{} = lines, line, {line, number}),
    do: number > 0 and number <= last(lines, line)

  def been_at?(%__MODULE__{jumps: jumps} = lines, line, position) do
    jumps
    |> Map.get(line, [])
    |> Enum.any?(fn {_number, from} -> on_path?(lines, from, position) end)
  end

  @doc "The path that ends at a position, as stretches, the oldest first."
  @spec path(t(), Entry.from()) :: [stretch()]
  def path(%__MODULE__{jumps: jumps}, tip), do: path(jumps, tip, [])

  defp path(_jumps, {_line, 0}, path), do: path

  defp path(jumps, {line, last}, path) do
    case jumps |> Map.get(line, []) |> Enum.find(fn {number, _from} -> number <= last end) do
      {first, from} -> path(jumps, from, [{line, first, last} | path])
      nil -> [{line, 1, last} | path]
    end
  end

  @doc "Whether a position is on the path that ends at another one. A blank start always is."
  @spec on_path?(t(), Entry.from(), Entry.from()) :: boolean()
  def on_path?(%__MODULE__{}, _tip, {@main, 0}), do: true
  def on_path?(%__MODULE__{} = lines, tip, position), do: in_path?(path(lines, tip), position)

  @doc "The same for a path."
  @spec in_path?([stretch()], Entry.from()) :: boolean()
  def in_path?(path, {line, number}) do
    Enum.any?(path, fn {of, first, last} -> of == line and number >= first and number <= last end)
  end

  @doc "The last number of a line that is on both paths, 0 if none is."
  @spec common([stretch()], [stretch()], Entry.line()) :: non_neg_integer()
  def common(one, other, line) do
    shared =
      for {^line, first, last} <- one,
          {^line, other_first, other_last} <- other,
          max(first, other_first) <= min(last, other_last),
          do: min(last, other_last)

    Enum.max(shared, fn -> 0 end)
  end

  @doc """
  The entries of several lines in one order: each line's own is kept, a line comes after
  what it goes on from, and otherwise they go by the time they were written.

  `lines` is what came before. An entry that goes on from a position that isn't there is
  an error.
  """
  @spec merge(t(), %{optional(Entry.line()) => [Entry.t()]}) ::
          {:ok, [Entry.t()]} | {:error, {:corrupt, Entry.position()}}
  def merge(%__MODULE__{last: last}, entries) do
    entries
    |> Map.values()
    |> Enum.reject(&(&1 == []))
    |> Enum.reduce({last, :gb_sets.new(), %{}, []}, &line_up/2)
    |> merge()
  end

  # `next` has the lines whose next entry can be taken, `waiting` those that go on from
  # something that hasn't been taken yet, by the position of that.
  defp merge({last, next, waiting, done}) do
    if :gb_sets.is_empty(next) do
      case waiting |> Map.values() |> Enum.concat() do
        [] -> {:ok, Enum.reverse(done)}
        [[entry | _later] | _others] -> {:error, {:corrupt, Entry.position(entry)}}
      end
    else
      {{_at, line, [entry | later]}, next} = :gb_sets.take_smallest(next)
      {woken, waiting} = Map.pop(waiting, Entry.position(entry), [])
      state = {Map.put(last, line, entry.number), next, waiting, [entry | done]}
      state = Enum.reduce(woken, state, &line_up/2)
      merge(if(later == [], do: state, else: line_up(later, state)))
    end
  end

  defp line_up([entry | _later] = list, {last, next, waiting, done}) do
    if comes_after?(last, entry) do
      at = DateTime.to_unix(entry.written_at, :microsecond)
      {last, :gb_sets.add({at, entry.line, list}, next), waiting, done}
    else
      {last, next, Map.update(waiting, entry.data.from, [list], &[list | &1]), done}
    end
  end

  # Whether what it goes on from has been taken.
  defp comes_after?(last, %Entry{type: type, data: %{from: {line, number}}})
       when type in [:fork_started, :thread_rewound],
       do: number <= Map.get(last, line, 0)

  defp comes_after?(_last, %Entry{}), do: true
end
