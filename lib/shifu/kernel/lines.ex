defmodule Shifu.Kernel.Lines do
  @moduledoc """
  What the lines of a Tape are to each other, computed from all of its entries in
  order.

  A line goes on from its last entry, or from the position that a `:branched` entry
  of it names. So the path of a line is found by going back from its last entry, and
  where it doesn't go back one position at a time, that is kept in `jumps`.

  Each line counts its own numbers, which are never used twice. A `:branched` entry
  goes on from the highest number that its line has used, and if it goes on from
  another line, from the highest of both. A `run` is a stretch of the Tape in which
  one line writes and its numbers go up by one, so that the number of any position
  can be told later. A Tape of one line has one run and no jumps.

  It also keeps what concerns all lines together: which calls have no outcome, and
  which branches there are. A branch is named after the call that opened it, and it
  is finished once that call is, with all the branches below it. None of their calls
  counts as open then: one that was given up may have some without an outcome, which
  nobody is left to write.
  """

  use TypedStructor

  alias Shifu.Entry

  typed_structor do
    @typedoc """
      * `position` - the last one
      * `tips` - the last position of each line
      * `highest` - the last number each line has used
      * `runs` - `{first position, line, its number}`, newest first
      * `jumps` - `{position, the one before it on its path}`, newest first
      * `open` - the calls of all lines without an outcome, see `call/2`
      * `branches` - whether each one that was opened is finished
    """

    field :position, non_neg_integer(), default: 0
    field :tips, %{optional(Entry.branch()) => Entry.position()}, default: %{}
    field :highest, %{optional(Entry.branch()) => Entry.line_number()}, default: %{}
    field :runs, [{Entry.position(), Entry.branch(), Entry.line_number()}], default: []
    field :jumps, [{Entry.position(), non_neg_integer()}], default: []
    field :open, MapSet.t(call()), default: MapSet.new()
    field :branches, %{optional(String.t()) => :open | :finished}, default: %{}
  end

  @typedoc "A call among those of all lines: its ID on the main line, else with the line."
  @type call :: Entry.call_id() | {String.t(), Entry.call_id()}

  @doc "What tells a call of a line apart from those of the others."
  @spec call(Entry.branch(), Entry.call_id()) :: call()
  def call(nil, call_id), do: call_id
  def call(branch, call_id), do: {branch, call_id}

  @doc "The name of the branch that the call of a line opens."
  @spec child(Entry.branch(), Entry.call_id()) :: String.t()
  def child(nil, call_id), do: Integer.to_string(call_id)
  def child(branch, call_id), do: "#{branch}/#{call_id}"

  @doc "Takes the entry at the next position, which comes back with its number."
  @spec add(t(), Entry.t()) :: {Entry.t(), t()}
  def add(%__MODULE__{} = lines, %Entry{position: position, branch: branch} = entry) do
    number = number_after(lines, entry)

    lines = %{
      lines
      | position: position,
        jumps: jumps(lines, entry),
        runs: runs(lines.runs, position, branch, number),
        tips: Map.put(lines.tips, branch, position),
        highest: Map.put(lines.highest, branch, number)
    }

    entry = %{entry | number: number}
    {entry, calls(lines, entry)}
  end

  defp calls(lines, %Entry{type: :call_requested, branch: branch, number: number, data: data}) do
    lines = %{lines | open: MapSet.put(lines.open, call(branch, number))}

    if data[:fork],
      do: put_in(lines.branches[child(branch, number)], :open),
      else: lines
  end

  defp calls(lines, %Entry{type: :call_finished, branch: branch, data: %{call_id: id}}) do
    name = child(branch, id)
    lines = %{lines | open: MapSet.delete(lines.open, call(branch, id))}

    if is_map_key(lines.branches, name), do: finish(lines, name), else: lines
  end

  defp calls(lines, %Entry{}), do: lines

  defp finish(lines, name) do
    below? = &(&1 == name or String.starts_with?(&1, name <> "/"))

    branches =
      Map.new(lines.branches, fn {branch, how} ->
        {branch, if(below?.(branch), do: :finished, else: how)}
      end)

    lines = %{lines | branches: branches}
    %{lines | open: MapSet.reject(lines.open, &finished?(lines, &1))}
  end

  @doc "Whether a call is of a branch that is finished."
  @spec finished?(t(), call()) :: boolean()
  def finished?(%__MODULE__{branches: branches}, {branch, _call_id}),
    do: branches[branch] == :finished

  def finished?(%__MODULE__{}, _of_the_main_line), do: false

  @doc """
  Fills in the numbers of entries in the order of the Tape, and takes those that
  are new.
  """
  @spec fill(t(), [Entry.t()]) :: {[Entry.t()], t()}
  def fill(%__MODULE__{} = lines, entries) do
    Enum.map_reduce(entries, lines, fn
      %Entry{position: position} = entry, %{position: last} = lines when position > last ->
        add(lines, entry)

      entry, lines ->
        {%{entry | number: number(lines, entry.position)}, lines}
    end)
  end

  @doc "The number the next entry of a line gets, unless it is a `:branched` one."
  @spec next_number(t(), Entry.branch()) :: Entry.line_number()
  def next_number(%__MODULE__{highest: highest}, branch), do: Map.get(highest, branch, 0) + 1

  @doc "The last position of a line, 0 if it has none."
  @spec tip(t(), Entry.branch()) :: non_neg_integer()
  def tip(%__MODULE__{tips: tips}, branch), do: Map.get(tips, branch, 0)

  @doc """
  Whether a line has ever been at a position: it is one of the line, or one that
  the line has gone on from. 0, a blank start, counts.
  """
  @spec been_at?(t(), Entry.branch(), integer()) :: boolean()
  def been_at?(%__MODULE__{position: last}, _branch, position)
      when position < 0 or position > last,
      do: false

  def been_at?(%__MODULE__{}, _branch, 0), do: true

  def been_at?(%__MODULE__{jumps: jumps} = lines, branch, position) do
    line(lines, position) == branch or
      Enum.any?(jumps, fn {at, before} ->
        line(lines, at) == branch and last_on_path(lines, before, position) == position
      end)
  end

  @doc """
  The path that ends at `tip`, as stretches `{first, last}` of positions in the
  order of the Tape.
  """
  @spec path(t(), non_neg_integer()) :: [{Entry.position(), Entry.position()}]
  def path(%__MODULE__{jumps: jumps}, tip), do: path(jumps, tip, [])

  defp path(_jumps, 0, path), do: path

  defp path(jumps, last, path) do
    case Enum.drop_while(jumps, fn {position, _before} -> position > last end) do
      [{first, before} | earlier] -> path(earlier, before, [{first, last} | path])
      [] -> [{1, last} | path]
    end
  end

  @doc "The last position that is on both paths, as `path/2` returns them, 0 if none is."
  @spec common([{Entry.position(), Entry.position()}], [{Entry.position(), Entry.position()}]) ::
          non_neg_integer()
  def common(one, other), do: latest_shared(Enum.reverse(one), Enum.reverse(other))

  # Newest first. Of two stretches that don't meet, the one that starts later is all
  # after the other, and can't meet what comes before that either.
  defp latest_shared([{first, last} | rest] = one, [{other_first, other_last} | later] = other) do
    cond do
      max(first, other_first) <= min(last, other_last) -> min(last, other_last)
      first > other_first -> latest_shared(rest, other)
      true -> latest_shared(one, later)
    end
  end

  defp latest_shared(_one, _other), do: 0

  @doc "The last position up to `position` on the path that ends at `tip`, 0 if none."
  @spec last_on_path(t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def last_on_path(%__MODULE__{} = lines, tip, position) do
    lines
    |> path(tip)
    |> Enum.reduce(0, fn
      {first, last}, _found when first <= position -> min(last, position)
      _later, found -> found
    end)
  end

  defp number_after(lines, %Entry{type: :branched, branch: branch, data: %{from: from}}) do
    other = if from > 0, do: Map.get(lines.highest, line(lines, from), 0), else: 0
    max(next_number(lines, branch), other + 1)
  end

  defp number_after(lines, %Entry{branch: branch}), do: next_number(lines, branch)

  # A `:branched` entry is always kept, also where it goes on from the position before.
  defp jumps(lines, %Entry{type: :branched, position: position, data: %{from: from}}),
    do: [{position, from} | lines.jumps]

  defp jumps(lines, %Entry{position: position, branch: branch}) do
    case tip(lines, branch) do
      before when before == position - 1 -> lines.jumps
      before -> [{position, before} | lines.jumps]
    end
  end

  defp runs([{first, branch, start} | _rest] = runs, position, branch, number)
       when number - start == position - first,
       do: runs

  defp runs(runs, position, branch, number), do: [{position, branch, number} | runs]

  # The line and the number of a position that was taken.
  defp run(lines, position), do: Enum.find(lines.runs, &(elem(&1, 0) <= position))

  defp line(lines, position), do: elem(run(lines, position), 1)

  defp number(lines, position) do
    {first, _branch, number} = run(lines, position)
    number + position - first
  end
end
