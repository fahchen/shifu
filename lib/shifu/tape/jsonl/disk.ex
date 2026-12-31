defmodule Shifu.Tape.Jsonl.Disk do
  @moduledoc """
  Creates files whole, so that a crash never leaves half of one, and the directories
  they are in.

  The content goes to a temporary file in the same directory, is synced, and
  only then gets its name. Needs a local file system with hard links.

  A crash in the middle can leave the temporary file behind. It ends in `.tmp`,
  is never read, and can be deleted while nothing writes to the directory.
  """

  @type result :: :ok | {:error, File.posix() | :badarg | :terminated}

  @doc """
  Creates a file, or leaves the one that is there alone.

  Of several processes that do this at once, one creates the file and the others
  find it.
  """
  @spec create(Path.t(), iodata()) :: result()
  def create(path, content) do
    temporary = "#{path}.#{Base.encode16(:rand.bytes(8), case: :lower)}.tmp"
    write = fn file -> with :ok <- :file.write(file, content), do: :file.sync(file) end

    try do
      with :ok <- open(temporary, [:write, :exclusive, :raw, :binary], write),
           do: link(temporary, path)
    after
      File.rm(temporary)
    end
  end

  @doc "Creates a directory, unless it is there. The one that it goes into has to be."
  @spec make_directory(Path.t()) :: result()
  def make_directory(path) do
    case File.mkdir(path) do
      made when made in [:ok, {:error, :eexist}] -> sync_directory(path)
      error -> error
    end
  end

  @doc "Makes sure that a file is still in its directory after a power loss."
  @spec sync_directory(Path.t()) :: result()
  def sync_directory(path) do
    # `File.open/2` doesn't know the option for directories.
    with {:ok, directory} <- :file.open(Path.dirname(path), [:read, :raw, :directory]) do
      result = :file.sync(directory)
      :ok = :file.close(directory)
      result
    end
  end

  @doc """
  Whether the directory is there that something would go into. Without it the storage is
  missing, not empty.
  """
  @spec parent(Path.t()) :: result()
  def parent(path),
    do: if(path |> Path.dirname() |> File.dir?(), do: :ok, else: {:error, :enoent})

  @doc """
  Opens a file for the duration of `fun` and returns what that returns.

  An error to open the file is returned the same way as one from `fun`.
  """
  @spec open(Path.t(), [File.mode()], (File.io_device() -> result)) ::
          result | {:error, File.posix() | :badarg}
        when result: term()
  def open(path, modes, fun) do
    case File.open(path, modes, fun) do
      {:ok, result} -> result
      error -> error
    end
  end

  defp link(temporary, path) do
    case File.ln(temporary, path) do
      {:error, :eexist} -> :ok
      result -> result
    end
  end
end
