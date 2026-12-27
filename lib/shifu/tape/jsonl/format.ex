defmodule Shifu.Tape.Jsonl.Format do
  @moduledoc """
  The lines of a Tape file: a header, then one line for each entry, and now and
  then a snapshot.

      {"format":"shifu.tape","version":1}
      {"position":1,"type":"input_received", ... ,"term":"g1AA...","commit":{"from":1,"offset":36,"crc":"5f0a66e1"}}
      {"position":2,"type":"call_requested", ... ,"term":"g1AA..."}
      {"position":3,"type":"custom", ... ,"term":"g1AA...","commit":{"from":2,"offset":614,"crc":"0c81d3f7"}}
      {"type":"snapshot","term":"g1AA...","commit":{"after":3,"group":614,"offset":1410,"crc":"b2f04c19"}}

  ## An entry

  `term` is the entry: the external term format, compressed, in Base64. Reading
  uses nothing else, so tuples, atoms and structs come back as they were.

  The fields before it are for people and for `jq`. They show an atom as its
  name, and `inspect/1` of what JSON doesn't have, which may be shortened.
  Changing them changes nothing but the checksum, and then the group is damaged.

  Reading trusts the file as much as code, as `:erlang.binary_to_term/1` does.

  ## A group

  The last line of a group ends with `commit`. Without it none of the group's
  lines count. It says:

    * `from` - the position of the first entry of the group
    * `offset` - the byte where the group was meant to start
    * `crc` - the CRC-32 of everything from there up to the checksum itself

  A group whose lines aren't at its `offset` doesn't count, because then the
  checksum is one of other bytes. Another writer got in between, after this one
  had looked at the end of the file.

  ## A snapshot

  A snapshot has a line of its own, with `offset` and `crc` as a group has them.
  It is no entry and takes no position, and reading entries passes over it. The
  file doesn't know what is in it, only what was there when it was written:

    * `after` - the position of the last entry, 0 if there was none
    * `group` - the byte where the group of that entry starts

  So whoever finds a snapshot can check that this entry is still there, and can
  read on from it without reading what comes before.

  ## What was never finished

  Nothing is ever cut off or overwritten. If the file doesn't end with a line
  feed, a write was never finished. The next writer ends that line with an
  exclamation mark, so that nothing can complete it any more, and starts on a
  line of its own.

  So `cat`, `grep` and `jq` show every entry, but also what doesn't count: lines
  that were never finished, and groups in the wrong place. Both are rare. Only
  `Shifu.Tape.read/2` tells them apart.

  ## Damage

  A group or a snapshot is only ever written after an entry that counts. So if one
  says that it comes after a position that isn't there, that position was
  damaged, and so was everything after it. That is also what happens if somebody
  edits the file and a line gets longer or shorter: nothing after it is in its
  place any more.
  """

  alias Shifu.Entry

  @header ~s({"format":"shifu.tape","version":1}\n)

  # What follows the checksum.
  @closing ~s("}}\n)

  # What a line gets that was never finished. No other line ends like this.
  @unfinished "!\n"

  # The longest `commit` there is, with three numbers of 20 digits.
  @commit_size 120

  # In the order of a line.
  @fields [:position, :branch, :type, :written_at, :version, :data]

  @typedoc """
  What the end of a group or of a snapshot says about it.

  `after` is the position before a group, or the last one before a snapshot.
  Only a snapshot has a `group`.
  """
  @type commit :: %{
          after: non_neg_integer(),
          group: non_neg_integer() | nil,
          offset: non_neg_integer(),
          crc: String.t()
        }

  @type group :: %{
          first: Entry.position(),
          last: Entry.position(),
          offset: non_neg_integer(),
          lines: [binary()]
        }

  @doc "The first line of every file."
  @spec header() :: binary()
  def header, do: @header

  @doc "Checks that a file starts with a header this version knows."
  @spec check_header(binary()) :: :ok | {:error, :unknown_format}
  def check_header(@header <> _lines), do: :ok
  def check_header(_other), do: {:error, :unknown_format}

  @doc "The lines of a group that is meant to start at `offset`."
  @spec encode([Entry.t(), ...], non_neg_integer()) :: binary()
  def encode([%Entry{position: from} | _rest] = entries, offset) do
    entries
    |> Enum.map(&line/1)
    |> Enum.intersperse("\n")
    |> commit(~s("from":#{from},"offset":#{offset}))
  end

  @doc """
  The line of a snapshot that is meant to start at `offset`.

  The last entry has the position `last`, and its group starts at `group`.
  """
  @spec encode_snapshot(term(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          binary()
  def encode_snapshot(snapshot, last, group, offset) do
    commit(
      [~s({"type":"snapshot",), term(snapshot), "}"],
      ~s("after":#{last},"group":#{group},"offset":#{offset})
    )
  end

  @doc "What to write before a group or a snapshot, given how the file ends."
  @spec separator(binary()) :: binary()
  def separator(ending), do: if(String.ends_with?(ending, "\n"), do: "", else: @unfinished)

  @doc "The entries of a group."
  @spec entries(group()) :: [Entry.t()]
  def entries(group), do: Enum.map(group.lines, &entry/1)

  @doc "The content of a snapshot, given its line."
  @spec snapshot(binary()) :: term()
  def snapshot(line), do: read_term(line)

  @doc "How many bytes from the end of a file `last_commit/1` needs."
  @spec commit_size() :: pos_integer()
  def commit_size, do: @commit_size

  @doc """
  The `commit` that some bytes end with, line feed included.

  Only `whole?/2` can tell whether it is true.
  """
  @spec last_commit(binary()) :: {:ok, commit()} | :error
  # Text can't be mistaken for it, because a quote inside of text is escaped. Nor
  # can data that has a `commit` of its own, because more braces follow that one.
  def last_commit(bytes) do
    size = min(byte_size(bytes), @commit_size)
    ending = binary_part(bytes, byte_size(bytes), -size)

    pattern =
      ~r/,"commit":\{"(?:from":(\d+)|after":(\d+),"group":(\d+)),"offset":(\d+),"crc":"([0-9a-f]{8})"\}\}\n\z/

    case Regex.run(pattern, ending, capture: :all_but_first) do
      nil -> :error
      numbers -> {:ok, to_commit(numbers)}
    end
  end

  @doc """
  The `commit` of every snapshot in some bytes, the last one first, each with the
  place where its line ends.
  """
  @spec snapshots(binary()) :: [{commit(), stop :: pos_integer()}]
  def snapshots(bytes) do
    bytes
    |> :binary.matches(~s(,"commit":{"after":))
    |> Enum.reduce([], fn {start, _size}, found ->
      rest = binary_part(bytes, start, min(@commit_size, byte_size(bytes) - start))

      with [line, _next] <- :binary.split(rest, "\n"),
           {:ok, commit} <- last_commit(line <> "\n") do
        [{commit, start + byte_size(line) + 1} | found]
      else
        _something_else -> found
      end
    end)
  end

  @doc "Whether `bytes` are all of what the `commit` at their end belongs to."
  @spec whole?(binary(), commit()) :: boolean()
  def whole?(bytes, commit) do
    checked = byte_size(bytes) - byte_size(commit.crc <> @closing)
    checked > 0 and checksum(binary_part(bytes, 0, checked)) == commit.crc
  end

  @doc "The group that `bytes` are, all of them, with the `commit` at their end."
  @spec to_group(binary(), commit()) :: group()
  def to_group(bytes, commit) do
    lines = :binary.split(bytes, "\n", [:global, :trim])
    first = commit.after + 1
    %{first: first, last: commit.after + length(lines), offset: commit.offset, lines: lines}
  end

  @doc """
  The groups that count, in order, given the lines of a file from the byte `start`
  on.

  Skips what was never finished and what landed in the wrong place. A group that
  was damaged later is skipped as well. If there are groups after it, that leaves
  a gap in the positions. If only something is left that was written after it,
  that is an error with the first position that is missing.
  """
  @spec groups(binary(), non_neg_integer()) ::
          {:ok, [group()]} | {:error, {:corrupt, Entry.position()}}
  def groups(lines, start) do
    commits = commits(lines)
    {groups, _free} = Enum.flat_map_reduce(commits, 0, &group(lines, start, &1, &2))

    last = groups |> Enum.map(& &1.last) |> Enum.max(fn -> 0 end)
    claimed = commits |> Enum.map(&claimed(lines, &1)) |> Enum.max(fn -> 0 end)

    if claimed > last, do: {:error, {:corrupt, last + 1}}, else: {:ok, groups}
  end

  # Every line that ends with a `commit`, with where it starts and stops.
  defp commits(lines) do
    {commits, _line} =
      lines
      |> :binary.matches("\n")
      |> Enum.flat_map_reduce(0, fn {position, 1}, line ->
        stop = position + 1

        case lines |> binary_part(line, stop - line) |> last_commit() do
          {:ok, commit} -> {[{line, stop, commit}], stop}
          :error -> {[], stop}
        end
      end)

    commits
  end

  # The position that has to be there. A snapshot is only a cache, so damage to one
  # must not count as damage to the entries.
  defp claimed(_lines, {_line, _stop, %{group: nil} = commit}), do: commit.after

  defp claimed(lines, {line, stop, commit}),
    do: if(lines |> binary_part(line, stop - line) |> whole?(commit), do: commit.after, else: 0)

  # `free` is where the last group ended. A group may start in the middle of a
  # line, if the line feed before it was damaged.
  defp group(lines, start, {_line, stop, %{group: nil} = commit}, free)
       when (commit.offset - start) in free..(stop - 1)//1 do
    from = commit.offset - start
    bytes = binary_part(lines, from, stop - from)

    if whole?(bytes, commit), do: {[to_group(bytes, commit)], stop}, else: {[], free}
  end

  defp group(_lines, _start, _other, free), do: {[], free}

  defp to_commit([from, "", "", offset, crc]),
    do: %{
      after: String.to_integer(from) - 1,
      group: nil,
      offset: String.to_integer(offset),
      crc: crc
    }

  defp to_commit(["", last, group, offset, crc]) do
    [last, group, offset] = Enum.map([last, group, offset], &String.to_integer/1)
    %{after: last, group: group, offset: offset, crc: crc}
  end

  # `lines` end with a brace, which moves behind the `commit`.
  defp commit(lines, fields) do
    lines = IO.iodata_to_binary(lines)
    checked = ~s(#{binary_part(lines, 0, byte_size(lines) - 1)},"commit":{#{fields},"crc":")

    checked <> checksum(checked) <> @closing
  end

  # What the entry has nothing to say with is left out, so that a Tape without
  # branches is written as before there were any.
  defp line(entry) do
    entry =
      Map.reject(entry, fn {field, value} -> field in [:number, :branch] and value == nil end)

    fields =
      for {field, value} <- fields(entry), do: [JSON.encode_to_iodata!(field), ":", value, ","]

    ["{", fields, term(entry), "}"]
  end

  defp entry(line) do
    # A field that `Entry` got since then has its default.
    struct(Entry, line |> read_term() |> Map.from_struct())
  end

  defp term(term),
    do: [~s("term":"), term |> :erlang.term_to_binary(compressed: 1) |> Base.encode64(), ?"]

  defp read_term(line) do
    line
    |> JSON.decode!()
    |> Map.fetch!("term")
    |> Base.decode64!()
    |> :erlang.binary_to_term()
  end

  defp fields(entry) do
    for field <- @fields, is_map_key(entry, field) do
      {field, entry |> Map.fetch!(field) |> readable() |> JSON.encode_to_iodata!()}
    end
  end

  # Never raises, whatever an entry holds. So it doesn't use `JSON.Encoder` for
  # structs, which an application can define.
  defp readable(plain) when is_nil(plain) or is_boolean(plain) or is_number(plain), do: plain
  defp readable(atom) when is_atom(atom), do: name(atom)

  defp readable(text) when is_binary(text),
    do: if(String.valid?(text), do: text, else: inspected(text))

  defp readable(list) when is_list(list),
    do: if(List.improper?(list), do: inspected(list), else: Enum.map(list, &readable/1))

  defp readable(%DateTime{calendar: Calendar.ISO} = time), do: DateTime.to_iso8601(time)
  defp readable(%_module{} = struct), do: inspected(struct)

  defp readable(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key(key), readable(value)} end)

  defp readable(other), do: inspected(other)

  defp key(key) when is_binary(key), do: readable(key)
  defp key(key) when is_atom(key), do: name(key)
  defp key(key), do: inspected(key)

  # `Shifu.DefaultLoop` and not `Elixir.Shifu.DefaultLoop`.
  defp name(atom), do: atom |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

  defp inspected(term) do
    text = inspect(term)
    if String.valid?(text), do: text, else: inspect(text)
  end

  defp checksum(bytes) do
    bytes
    |> :erlang.crc32()
    |> Integer.to_string(16)
    |> String.pad_leading(8, "0")
    |> String.downcase()
  end
end
