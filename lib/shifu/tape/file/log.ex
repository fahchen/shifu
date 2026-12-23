defmodule Shifu.Tape.File.Log do
  @moduledoc """
  Appends groups to one Tape file and reads them back.

  There is no lock. A writer looks at the end of the file, then appends a record
  that says where it expects to land. The operating system puts every append at
  the end of the file as it is at that moment. So the record is in the right
  place exactly if nobody else has written in between, and otherwise it doesn't
  count, neither for this writer nor for any reader. That also holds for writers
  in different operating system processes.
  """

  alias Shifu.Entry
  alias Shifu.Tape.File.Disk
  alias Shifu.Tape.File.Format

  @typedoc "What a writer saw at the end of the file."
  @type tail :: %{marker: Format.marker(), size: pos_integer(), last: non_neg_integer()}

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
        with {:ok, marker} <- Format.marker(bytes),
             :ok <- Disk.sync_directory(path),
             do: {:ok, entries(bytes, marker, from)}

      {:error, :enoent} ->
        # Without its directory the storage is missing, not empty.
        if path |> Path.dirname() |> File.dir?(), do: {:ok, []}, else: {:error, :enoent}

      error ->
        error
    end
  end

  @doc "Looks at the end of a file that is open for `append/3`."
  @spec tail(File.io_device()) :: {:ok, tail()} | {:error, term()}
  def tail(file) do
    with {:ok, size} <- :file.position(file, :eof),
         {:ok, header} <- pread(file, 0, Format.header_size()),
         {:ok, marker} <- Format.marker(header),
         {:ok, last} <- last_position(file, marker, size),
         do: {:ok, %{marker: marker, size: size, last: last}}
  end

  @doc "Appends a group to an open file, unless it has grown since `tail/1`."
  @spec write(File.io_device(), tail(), [Entry.t(), ...]) :: :ok | {:error, :conflict | term()}
  def write(file, tail, entries) do
    record = Format.encode(tail.marker, tail.size, entries)
    expected_end = tail.size + byte_size(record)

    with :ok <- :file.write(file, record),
         {:ok, ^expected_end} <- :file.position(file, :cur) do
      :file.sync(file)
    else
      {:ok, _further_on} -> {:error, :conflict}
      error -> error
    end
  end

  defp create(path) do
    if File.exists?(path), do: :ok, else: Disk.create(path, Format.new_header())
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

  # Usually the last record is whole and in its place, and nothing else is read.
  defp last_position(file, marker, size) do
    with false <- size == Format.header_size(),
         {:ok, bytes} <- pread(file, size - 8, 8),
         {:ok, start} <- Format.start_of_last(bytes, size),
         {:ok, bytes} <- pread(file, start, size - start),
         {:ok, record} <- Format.decode(bytes, marker) do
      if record.offset == start, do: {:ok, record.last}, else: last_position(file, marker, start)
    else
      true -> {:ok, 0}
      _unfinished -> scan(file, marker, size)
    end
  end

  defp scan(file, marker, size) do
    with {:ok, bytes} <- pread(file, 0, size) do
      case bytes |> Format.records(marker) |> List.last() do
        nil -> {:ok, 0}
        record -> {:ok, record.last}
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

  defp entries(bytes, marker, from) do
    bytes
    |> Format.records(marker)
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
