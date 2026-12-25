defmodule Shifu.Tape.Jsonl.Log do
  @moduledoc """
  Appends groups to one Tape file and reads them back.

  There is no lock. A writer looks at the end of the file, then appends lines that
  say where it expects them to land. The operating system puts every append at
  the end of the file as it is at that moment. So the group is in the right
  place exactly if nobody else has written in between, and otherwise it doesn't
  count, neither for this writer nor for any reader. That also holds for writers
  in different operating system processes.
  """

  alias Shifu.Entry
  alias Shifu.Tape.Jsonl.Disk
  alias Shifu.Tape.Jsonl.Format

  @typedoc "What a writer saw at the end of the file."
  @type tail :: %{size: pos_integer(), last: non_neg_integer(), separator: binary()}

  @doc """
  Appends a group after the position `expected`, and creates the file for the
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
  Reads the entries from position `from` on.

  Everything it returns is on the disk, also when whoever wrote it crashed
  before that was certain.
  """
  @spec read(Path.t(), Entry.position()) :: {:ok, [Entry.t()]} | {:error, term()}
  def read(path, from) do
    case Disk.open(path, [:read, :raw, :binary], &read_and_sync/1) do
      {:ok, bytes} ->
        with :ok <- Format.check_header(bytes),
             :ok <- Disk.sync_directory(path),
             do: {:ok, entries(bytes, from)}

      {:error, :enoent} ->
        if Disk.directory?(path), do: {:ok, []}, else: {:error, :enoent}

      error ->
        error
    end
  end

  @doc "Looks at the end of a file that is open for `append/3`."
  @spec tail(File.io_device()) :: {:ok, tail()} | {:error, term()}
  def tail(file) do
    with {:ok, size} <- :file.position(file, :eof),
         {:ok, header} <- pread(file, 0, byte_size(Format.header())),
         :ok <- Format.check_header(header),
         {:ok, ending} <- pread(file, max(size - Format.commit_size(), 0), Format.commit_size()),
         {:ok, last} <- last_position(file, size, ending),
         do: {:ok, %{size: size, last: last, separator: Format.separator(ending)}}
  end

  @doc "Appends a group to an open file, unless it has grown since `tail/1`."
  @spec write(File.io_device(), tail(), [Entry.t(), ...]) :: :ok | {:error, :conflict | term()}
  def write(file, tail, entries) do
    offset = tail.size + byte_size(tail.separator)
    lines = Format.encode(entries, offset)
    expected_end = offset + byte_size(lines)

    with :ok <- :file.write(file, [tail.separator, lines]),
         {:ok, ^expected_end} <- :file.position(file, :cur) do
      :file.sync(file)
    else
      {:ok, _further_on} -> {:error, :conflict}
      error -> error
    end
  end

  defp create(path) do
    if File.exists?(path), do: :ok, else: Disk.create(path, Format.header())
  end

  defp append_to(path, expected, entries) do
    Disk.open(path, [:read, :append, :raw, :binary], fn file ->
      case tail(file) do
        {:ok, %{last: ^expected} = tail} -> write(file, tail, entries)
        {:ok, _moved_on} -> {:error, :conflict}
        error -> error
      end
    end)
  end

  # Usually the last group is whole and in its place, and nothing else is read.
  defp last_position(file, size, ending) do
    with {:ok, commit} <- Format.last_commit(ending),
         true <- commit.offset < size,
         {:ok, bytes} <- pread(file, commit.offset, size - commit.offset),
         {:ok, group} <- Format.group(bytes, commit) do
      {:ok, group.last}
    else
      _unfinished -> scan(file, size)
    end
  end

  defp scan(file, size) do
    with {:ok, bytes} <- pread(file, 0, size) do
      case bytes |> Format.groups() |> List.last() do
        nil -> {:ok, 0}
        group -> {:ok, group.last}
      end
    end
  end

  # Synced after reading, so that this covers all that was read.
  defp read_and_sync(file) do
    with {:ok, size} <- :file.position(file, :eof),
         {:ok, bytes} <- pread(file, 0, size),
         :ok <- :file.sync(file),
         do: {:ok, bytes}
  end

  defp entries(bytes, from) do
    bytes
    |> Format.groups()
    |> Enum.filter(&(&1.last >= from))
    |> Enum.flat_map(&Format.entries/1)
    |> Enum.drop_while(&(&1.position < from))
  end

  # An empty file has nothing to read, which is no error here.
  defp pread(file, offset, size) do
    case :file.pread(file, offset, size) do
      :eof -> {:ok, ""}
      result -> result
    end
  end
end
