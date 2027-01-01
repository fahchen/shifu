defmodule Shifu.Kernel.Lines do
  @moduledoc """
  What the lines of a Tape are to each other, computed from its entries.

  Each line counts its own entries, from 1 and without a gap. It goes on from its last
  entry, or from the position that a `:fork_started` or `:thread_rewound` entry of it
  names. So the path of a line is found by going back from its last entry, and where it
  doesn't go back one number at a time, that is kept in `jumps`.

  It also keeps what concerns all lines together: which calls have no outcome, and
  which forks there are. A fork is named after the call that opened it, and it is
  finished once that call is, with all the forks below it. None of their calls counts as
  open then: one that was given up may have some without an outcome, which nobody is
  left to write.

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
      * `open` - the calls of all lines without an outcome
      * `forks` - whether each one that was opened is finished
      * `sent` - which IDs the application has sent to forks, see `sent?/3`
    """

    field :last, %{optional(Entry.line()) => Entry.line_number()}, default: %{}
    field :jumps, %{optional(Entry.line()) => [{Entry.line_number(), Entry.from()}]}, default: %{}
    field :open, MapSet.t(Entry.call_id()), default: MapSet.new()
    field :forks, %{optional(Entry.line()) => :open | :finished}, default: %{}
    field :sent, MapSet.t({Entry.line(), term()}), default: MapSet.new()
  end

  @typedoc "A stretch of a path: the numbers of a line from the first to the last."
  @type stretch :: {Entry.line(), Entry.line_number(), Entry.line_number()}

  @doc "The name of the main line."
  @spec main() :: Entry.line()
  def main, do: @main

  @doc "The name of the fork that a call opens."
  @spec child(Entry.call_id()) :: Entry.line()
  def child({@main, number}), do: Integer.to_string(number)
  def child({line, number}), do: "#{line}/#{number}"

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

  defp note(lines, %Entry{type: type, line: line, number: number, data: %{from: from}})
       when type in [:fork_started, :thread_rewound],
       do: %{
         lines
         | jumps: Map.update(lines.jumps, line, [{number, from}], &[{number, from} | &1])
       }

  defp note(lines, %Entry{type: :call_requested, line: line, data: data} = entry) do
    call = Entry.position(entry)
    lines = %{lines | open: MapSet.put(lines.open, call)}
    lines = if data[:fork], do: put_in(lines.forks[child(call)], :open), else: lines

    # Two lines have no order, so this may come after the end of the fork it is of.
    if finished?(lines, call), do: finish(lines, line), else: lines
  end

  # Only on its own line. A fork cancels for itself what is open where it goes on from.
  defp note(lines, %Entry{
         type: :call_finished,
         line: line,
         data: %{call_id: {line, _number} = call}
       }) do
    name = child(call)
    lines = %{lines | open: MapSet.delete(lines.open, call)}
    if is_map_key(lines.forks, name), do: finish(lines, name), else: lines
  end

  defp note(lines, %Entry{}), do: lines

  defp finish(lines, name) do
    below? = &(&1 == name or String.starts_with?(&1, name <> "/"))

    forks =
      Map.new(lines.forks, fn {fork, how} ->
        {fork, if(below?.(fork), do: :finished, else: how)}
      end)

    lines = %{lines | forks: forks}
    %{lines | open: MapSet.reject(lines.open, &finished?(lines, &1))}
  end

  @doc "Whether a call is of a fork that is finished."
  @spec finished?(t(), Entry.call_id()) :: boolean()
  def finished?(%__MODULE__{forks: forks}, {line, _number}), do: forks[line] == :finished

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
