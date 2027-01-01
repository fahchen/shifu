defmodule Shifu.Tape.Jsonl.Log do
  @moduledoc """
  Appends groups and snapshots to the file of one line and reads them back.

  There is no lock. A writer looks at the end of the file, then appends lines that
  say where it expects them to land. The operating system puts every append at
  the end of the file as it is at that moment. So the lines are in the right
  place exactly if nobody else has written in between, and otherwise they don't
  count, neither for this writer nor for any reader. That also holds for writers
  in different operating system processes.

  What got in between may have been a snapshot, which takes no number. So a
  writer whose group landed elsewhere looks at the end again, and it is a conflict
  only if the last number is another one now.
  """

  alias Shifu.Entry
  alias Shifu.Tape.Jsonl.Disk
  alias Shifu.Tape.Jsonl.Format
  alias Shifu.Tape.Jsonl.Limit

  # How much is read at once.
  @block 1_048_576

  @typedoc """
  What a writer saw at the end of the file.

  `group` is where the group of the last entry starts, or the first one would.
  """
  @type tail :: %{
          size: pos_integer(),
          last: non_neg_integer(),
          group: pos_integer(),
          separator: binary()
        }

  @doc """
  Appends a group after the number `expected`, and creates the file for the
  first one.

  Returns once the group is on the disk.
  """
  @spec append(Path.t(), non_neg_integer(), [Entry.t(), ...]) ::
          :ok | {:error, :conflict | term()}
  def append(path, 0, entries) do
    with :ok <- create(path),
         :ok <- append_to(path, 0, entries),
         do: Disk.sync_directory(path)
  end

  def append(path, expected, entries) do
    if File.exists?(path), do: append_to(path, expected, entries), else: {:error, :conflict}
  end

  @doc """
  Reads the entries after the number `seen`.

  Starts at a snapshot if there is one that late, and not at the beginning.

  Everything it returns is on the disk, also when whoever wrote it crashed
  before that was certain.
  """
  @spec read(Path.t(), non_neg_integer()) :: {:ok, [Entry.t()]} | {:error, term()}
  def read(path, seen) do
    with {:ok, groups} <- open_to_read(path, [], &groups_and_sync(&1, seen)),
         :ok <- Disk.sync_directory(path) do
      entries =
        groups
        |> Enum.filter(&(&1.last > seen))
        |> Enum.flat_map(&entries/1)
        |> Enum.drop_while(&(&1.number <= seen))

      {:ok, entries}
    end
  end

  defp entries(group) do
    Limit.further()
    Format.entries(group)
  end

  @doc """
  Appends a snapshot, unless the last one is still good enough.

  That is the case until the file has grown by the size of that one. So however
  often this is called, all snapshots but the last take up no more of the file
  than the entries do.

  It isn't synced, because losing a snapshot costs only time.
  """
  @spec save_snapshot(Path.t(), term()) :: :ok | {:error, :conflict | term()}
  def save_snapshot(path, snapshot) do
    with :ok <- create(path),
         do: Disk.open(path, [:read, :append, :raw, :binary], &append_snapshot(&1, snapshot))
  end

  @doc """
  Reads the last snapshot that counts, `nil` if there is none.

  One that was never finished or was damaged doesn't count, nor does one whose
  last entry isn't there any more. Then the one before is as good, only older.

  With `at_most`, the last one that covers no more than that number. For that the
  snapshot has to be a map with a `:number`.
  """
  @spec load_snapshot(Path.t(), Entry.line_number() | nil) ::
          {:ok, term() | nil} | {:error, term()}
  def load_snapshot(path, at_most \\ nil) do
    open_to_read(path, nil, fn file ->
      with :ok <- check_header(file),
           {:ok, size} <- :file.position(file, :eof),
           {:ok, {commit, stop}} <-
             find_snapshot(file, size, &(counts?(file, &1) and early?(file, &1, at_most))),
           {:ok, line} <- lines(file, commit.offset, stop),
           do: {:ok, Format.snapshot(line)}
    end)
  end

  defp early?(_file, _found, nil), do: true

  # What it covers was on the file before it, so most are early enough without
  # reading them.
  defp early?(_file, {%{after: last}, _stop}, at_most) when last <= at_most, do: true

  defp early?(file, {commit, stop}, at_most) do
    {:ok, line} = lines(file, commit.offset, stop)
    match?(%{number: number} when number <= at_most, Format.snapshot(line))
  end

  @doc "Looks at the end of a file that is open for `append/3`."
  @spec tail(File.io_device()) :: {:ok, tail()} | {:error, term()}
  def tail(file) do
    with :ok <- check_header(file),
         {:ok, size} <- :file.position(file, :eof),
         {:ok, ending} <- pread(file, max(size - Format.commit_size(), 0), Format.commit_size()),
         {:ok, last, group} <- last_entry(file, size, ending),
         do: {:ok, %{size: size, last: last, group: group, separator: Format.separator(ending)}}
  end

  @doc """
  Appends a group or a snapshot to an open file, unless it has grown since
  `tail/1`.
  """
  @spec write(File.io_device(), tail(), [Entry.t(), ...] | {:snapshot, term()}) ::
          :ok | {:error, :conflict | term()}
  def write(file, tail, content) do
    offset = tail.size + byte_size(tail.separator)
    lines = encode(content, tail, offset)
    expected_end = offset + byte_size(lines)

    with :ok <- :file.write(file, [tail.separator, lines]),
         {:ok, ^expected_end} <- :file.position(file, :cur) do
      :ok
    else
      {:ok, _further_on} -> {:error, :conflict}
      error -> error
    end
  end

  defp encode({:snapshot, snapshot}, tail, offset),
    do: Format.encode_snapshot(snapshot, tail.last, tail.group, offset)

  defp encode(entries, _tail, offset), do: Format.encode(entries, offset)

  defp create(path) do
    if File.exists?(path), do: :ok, else: Disk.create(path, Format.header())
  end

  defp append_to(path, expected, entries),
    do: Disk.open(path, [:read, :append, :raw, :binary], &append_group(&1, expected, entries))

  defp append_group(file, expected, entries) do
    with {:ok, %{last: ^expected} = tail} <- tail(file),
         :ok <- write(file, tail, entries) do
      :file.sync(file)
    else
      {:ok, _moved_on} -> {:error, :conflict}
      {:error, :conflict} -> append_group(file, expected, entries)
      error -> error
    end
  end

  # What a snapshot comes after has to be on the disk before it. Otherwise a power
  # loss could leave the snapshot alone, which looks like damage.
  defp append_snapshot(file, snapshot) do
    with {:ok, tail} <- tail(file),
         {:ok, latest} <- latest_snapshot(file),
         true <- due?(tail, latest),
         :ok <- :file.sync(file) do
      write(file, tail, {:snapshot, snapshot})
    else
      false -> :ok
      error -> error
    end
  end

  defp due?(_tail, nil), do: true
  defp due?(tail, {commit, stop}), do: tail.size - stop >= stop - commit.offset

  # Usually the last line is whole and in its place, and nothing else is read.
  defp last_entry(file, size, ending) do
    with {:ok, commit} <- Format.last_commit(ending),
         {:ok, bytes} <- lines(file, commit.offset, size),
         true <- Format.whole?(bytes, commit),
         {:ok, last, group} <- last_entry_of(file, bytes, commit) do
      {:ok, last, group}
    else
      _unfinished -> scan(file, size)
    end
  end

  defp last_entry_of(_file, bytes, %{group: nil} = commit),
    do: {:ok, Format.to_group(bytes, commit).last, commit.offset}

  defp last_entry_of(file, _bytes, commit),
    do: if(after_its_entry?(file, commit), do: {:ok, commit.after, commit.group}, else: :error)

  defp scan(file, size) do
    with {:ok, groups} <- all_groups(file, size) do
      case List.last(groups) do
        nil -> {:ok, 0, byte_size(Format.header())}
        group -> {:ok, group.last, group.offset}
      end
    end
  end

  defp groups_and_sync(file, seen) do
    with {:ok, tail} <- tail(file),
         {:ok, groups} <- groups(file, tail, seen),
         # After reading, so that this covers all that was read.
         :ok <- :file.sync(file),
         do: {:ok, groups}
  end

  # Most lines of a long Tape are forks that are done.
  defp groups(_file, %{last: last}, seen) when last <= seen, do: {:ok, []}
  defp groups(file, %{size: size}, 0), do: all_groups(file, size)

  defp groups(file, %{size: size}, seen) do
    early = fn {commit, _stop} -> commit.after <= seen + 1 end

    with {:ok, {commit, _stop}} <- find_snapshot(file, size, early),
         {:ok, lines} <- lines(file, commit.group, size),
         {:ok, [%{first: first} | _rest] = groups} when first <= seen + 1 <-
           Format.groups(lines, commit.group) do
      {:ok, groups}
    else
      _no_help -> all_groups(file, size)
    end
  end

  defp all_groups(file, size) do
    start = byte_size(Format.header())
    with {:ok, lines} <- lines(file, start, size), do: Format.groups(lines, start)
  end

  defp latest_snapshot(file) do
    with {:ok, size} <- :file.position(file, :eof),
         do: find_snapshot(file, size, &counts?(file, &1))
  end

  # Goes back from `to` until it finds a snapshot that `fun` accepts.
  defp find_snapshot(_file, 0, _fun), do: {:ok, nil}

  defp find_snapshot(file, to, fun) do
    from = max(to - @block, 0)

    # A bit more, for a `commit` that is in two blocks.
    with {:ok, bytes} <- pread(file, from, to - from + Format.commit_size()) do
      bytes
      |> Format.snapshots()
      |> Enum.map(fn {commit, stop} -> {commit, from + stop} end)
      |> Enum.find(fun)
      |> case do
        nil -> find_snapshot(file, from, fun)
        snapshot -> {:ok, snapshot}
      end
    end
  end

  defp counts?(file, {commit, stop}) do
    case lines(file, commit.offset, stop) do
      {:ok, line} -> Format.whole?(line, commit) and after_its_entry?(file, commit)
      _nowhere -> false
    end
  end

  # Whether the last entry before a snapshot is still the one it was made after.
  defp after_its_entry?(file, commit) do
    with {:ok, lines} <- lines(file, commit.group, commit.offset),
         {:ok, groups} <- Format.groups(lines, commit.group) do
      commit.after == if(groups == [], do: 0, else: List.last(groups).last)
    else
      _not_there -> false
    end
  end

  defp open_to_read(path, nothing, fun) do
    case Disk.open(path, [:read, :raw, :binary], fun) do
      {:error, :enoent} ->
        with :ok <- Disk.parent(path), do: {:ok, nothing}

      result ->
        result
    end
  end

  defp check_header(file) do
    with {:ok, header} <- pread(file, 0, byte_size(Format.header())),
         do: Format.check_header(header)
  end

  # The places come from the file, so they may be anywhere if it is damaged.
  defp lines(file, from, to) when from <= to, do: pread(file, from, to - from)
  defp lines(_file, _from, _to), do: :error

  # Nothing to read is no error here. In blocks, as each has the time limit for itself.
  defp pread(file, offset, size), do: pread(file, offset, size, [])

  defp pread(file, offset, size, read) do
    Limit.further()

    case :file.pread(file, offset, min(size, @block)) do
      {:ok, bytes} when byte_size(bytes) == @block and size > @block ->
        pread(file, offset + @block, size - @block, [bytes | read])

      {:ok, bytes} ->
        {:ok, [bytes | read] |> Enum.reverse() |> IO.iodata_to_binary()}

      :eof ->
        {:ok, read |> Enum.reverse() |> IO.iodata_to_binary()}

      error ->
        error
    end
  end
end
