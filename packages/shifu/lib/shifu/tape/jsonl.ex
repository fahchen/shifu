defmodule Shifu.Tape.Jsonl do
  @moduledoc """
  Keeps each Tape in a directory of its own, with one file for each line.

      Shifu.Tape.new("s_1", {Shifu.Tape.Jsonl, dir: "/var/lib/my_app/tapes"})

      /var/lib/my_app/tapes/s_1/main.jsonl
      /var/lib/my_app/tapes/s_1/21.jsonl

  ## Options

    * `:dir` - the directory of all Tapes. Required. It has to exist, and isn't created,
      because a volume that isn't mounted would otherwise look like a Session that was
      never written to.
    * `:timeout` - how many milliseconds an append, a snapshot or one step of a read may
      take, 5_000 by default. After that the answer is `{:error, :timeout}`. A read goes
      through a long Tape in many steps.

  ## What is in a file

  JSON Lines, one line for each entry, to look at with `cat`, `grep` or `jq`:

      jq -c 'select(.type == "call_finished") | [.number, .data.outcome]' s_1/main.jsonl

  Only `term` is read back, the entry as an Erlang term. The other fields are
  there to be seen. So a file can't be edited or written by hand, and like code it
  must not come from somebody you don't trust. `Shifu.Tape.Jsonl.Format` has the
  details.

  ## What it promises

    * A group that was answered with `:ok` survives a crash of the node and a
      power loss, as far as the disk keeps what it has synced.
    * A group that was never finished doesn't count, and the next one is written
      after it. The file only ever grows.
    * Any number of processes can try to write, also from several nodes on one
      machine. One of them gets the number, the others get a conflict. The lines of a
      Session don't get in each other's way.

  ## What it doesn't

    * It needs a local file system on a POSIX system. Network file systems
      don't append in one step.
    * Damage to the last group looks the same as a group that was never
      finished, so that group is dropped. Damage before it is reported as a
      missing entry.

  ## Snapshots

  A snapshot is a line in the file of the entries it covers. Reading entries passes over
  it, and reading those after it doesn't touch what comes before.

  Old snapshots stay in the file. So that they don't outgrow it, a new one is only
  written once the file has grown by the size of the last one. Until then
  `c:Shifu.Tape.save_snapshot/4` answers `:ok` and keeps the one there is. The more
  a Session has in it, the more entries lie between two snapshots.

  The kernel can't use a snapshot any more once a plugin or its options have
  changed. Then it computes the Session from the first entry at every start, until
  the file has grown enough for the next snapshot. That is slower and nothing
  else.

  A damaged snapshot is passed over for the one before.

  ## File names

  In the name of a directory or a file, everything but `a-z`, `0-9`, `-` and `_` is
  percent-encoded, so that IDs stay apart where file names ignore case. The fork `"21/3"`
  has the file `21%2F3.jsonl`, and the ID `""` the directory `%`. An ID whose name gets too
  long for the file system is an error. So is a fork whose name does, which takes about
  forty of them, each in the one before.

  Before there were lines, a Tape was a single file, `<id>.jsonl`. Such a one is not
  read: it is `{:error, :unknown_format}`, and nothing is written next to it.
  """

  @behaviour Shifu.Tape

  alias Shifu.Kernel.Options
  alias Shifu.Tape.Jsonl.Disk
  alias Shifu.Tape.Jsonl.Limit
  alias Shifu.Tape.Jsonl.Log

  @schema Options.schema!(
            dir: [type: :string, required: true],
            timeout: [type: :timeout, default: 5_000]
          )

  @ending ".jsonl"

  @impl Shifu.Tape
  def append(session_id, line, expected, entries, opts) do
    in_time(session_id, opts, fn directory ->
      with :ok <- make_directory(directory, expected),
           do: directory |> file(line) |> Log.append(expected, entries) |> of_line(line)
    end)
  end

  @impl Shifu.Tape
  def read(session_id, seen, opts) do
    in_time(session_id, opts, fn directory ->
      with {:ok, lines} <- lines(directory), do: read_all(lines, directory, seen, %{})
    end)
  end

  defp read_all([], _directory, _seen, done), do: {:ok, done}

  defp read_all([line | lines], directory, seen, done) do
    with {:ok, entries} <-
           directory |> file(line) |> Log.read(Map.get(seen, line, 0)) |> of_line(line),
         do: read_all(lines, directory, seen, Map.put(done, line, entries))
  end

  # A file knows only its own numbers.
  defp of_line({:error, {:corrupt, number}}, line), do: {:error, {:corrupt, {line, number}}}
  defp of_line(result, _line), do: result

  @impl Shifu.Tape
  def save_snapshot(session_id, line, snapshot, opts) do
    in_time(session_id, opts, fn directory ->
      with :ok <- make_directory(directory),
           do: directory |> file(line) |> Log.save_snapshot(snapshot) |> of_line(line)
    end)
  end

  @impl Shifu.Tape
  def load_snapshot(session_id, line, at_most, opts) do
    in_time(session_id, opts, fn directory ->
      if File.dir?(directory),
        do: directory |> file(line) |> Log.load_snapshot(at_most),
        else: no_snapshot(directory)
    end)
  end

  defp no_snapshot(directory), do: with(:ok <- Disk.parent(directory), do: {:ok, nil})

  # The first group of a line may be the first one of the Session. The directory may be there
  # and not be safe from a power loss yet, if whoever made it was ended.
  defp make_directory(directory, 0), do: Disk.make_directory(directory)
  defp make_directory(_directory, _last), do: :ok

  defp make_directory(directory),
    do: if(File.dir?(directory), do: :ok, else: Disk.make_directory(directory))

  defp in_time(session_id, opts, fun) do
    opts = Options.validate!(opts, @schema)
    directory = Path.join(opts[:dir], encode(session_id))

    Limit.run(opts[:timeout], fn ->
      if File.exists?(directory <> @ending),
        do: {:error, :unknown_format},
        else: fun.(directory)
    end)
  end

  defp lines(directory) do
    case File.ls(directory) do
      {:ok, names} ->
        {:ok,
         for(
           name <- Enum.sort(names),
           String.ends_with?(name, @ending),
           do: name |> String.trim_trailing(@ending) |> URI.decode()
         )}

      {:error, :enoent} ->
        with :ok <- Disk.parent(directory), do: {:ok, []}

      error ->
        error
    end
  end

  defp file(directory, line), do: Path.join(directory, encode(line) <> @ending)

  # Not the directory of all Tapes, where the lines would look like old Tapes.
  defp encode(""), do: "%"

  defp encode(name),
    do: URI.encode(name, &(&1 in ?a..?z or &1 in ?0..?9 or &1 in [?-, ?_]))
end
