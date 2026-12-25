defmodule Shifu.Tape.Jsonl.Format do
  @moduledoc """
  The lines of a Tape file: a header, then one line for each entry.

      {"format":"shifu.tape","version":1}
      {"position":1,"type":"input_received", ... ,"term":"g1AA...","commit":{"from":1,"offset":36,"crc":"5f0a66e1"}}
      {"position":2,"type":"call_requested", ... ,"term":"g1AA..."}
      {"position":3,"type":"custom", ... ,"term":"g1AA...","commit":{"from":2,"offset":614,"crc":"0c81d3f7"}}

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

  Nothing is ever cut off or overwritten. If the file doesn't end with a line
  feed, a write was never finished. The next writer ends that line with an
  exclamation mark, so that nothing can complete it any more, and starts on a
  line of its own.

  So `cat`, `grep` and `jq` show every entry, but also what doesn't count: lines
  that were never finished, and groups in the wrong place. Both are rare. Only
  `Shifu.Tape.read/2` tells them apart.
  """

  alias Shifu.Entry

  @header ~s({"format":"shifu.tape","version":1}\n)

  # What follows the checksum.
  @closing ~s("}}\n)

  # What a line gets that was never finished. No line of a group ends like this.
  @unfinished "!\n"

  # The longest `commit` there is, with two numbers of 20 digits.
  @commit_size 100

  # In the order of a line.
  @fields [:position, :type, :written_at, :version, :data]

  @typedoc "What the last line of a group says about it."
  @type commit :: %{from: Entry.position(), offset: non_neg_integer(), crc: String.t()}

  @type group :: %{first: Entry.position(), last: Entry.position(), lines: [binary()]}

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
    lines = entries |> Enum.map(&line/1) |> Enum.intersperse("\n") |> IO.iodata_to_binary()
    open = binary_part(lines, 0, byte_size(lines) - 1)
    checked = ~s(#{open},"commit":{"from":#{from},"offset":#{offset},"crc":")

    checked <> checksum(checked) <> @closing
  end

  @doc "What to write before a group, given how the file ends."
  @spec separator(binary()) :: binary()
  def separator(ending), do: if(String.ends_with?(ending, "\n"), do: "", else: @unfinished)

  @doc "The entries of a group."
  @spec entries(group()) :: [Entry.t()]
  def entries(group), do: Enum.map(group.lines, &entry/1)

  @doc "How many bytes from the end of a file `last_commit/1` needs."
  @spec commit_size() :: pos_integer()
  def commit_size, do: @commit_size

  @doc """
  The `commit` that some bytes end with, line feed included.

  Only `group/2` can tell whether it is true.
  """
  @spec last_commit(binary()) :: {:ok, commit()} | :error
  # Text can't be mistaken for it, because a quote inside of text is escaped. Nor
  # can data that has a `commit` of its own, because more braces follow that one.
  def last_commit(bytes) do
    size = min(byte_size(bytes), @commit_size)
    pattern = ~r/,"commit":\{"from":(\d+),"offset":(\d+),"crc":"([0-9a-f]{8})"\}\}\n\z/

    case Regex.run(pattern, binary_part(bytes, byte_size(bytes), -size), capture: :all_but_first) do
      [from, offset, crc] ->
        {:ok, %{from: String.to_integer(from), offset: String.to_integer(offset), crc: crc}}

      nil ->
        :error
    end
  end

  @doc "The group that `bytes` are, if they are all of it and nothing else."
  @spec group(binary(), commit()) :: {:ok, group()} | :error
  def group(bytes, commit) do
    checked = byte_size(bytes) - byte_size(commit.crc <> @closing)

    if checked > 0 and checksum(binary_part(bytes, 0, checked)) == commit.crc do
      lines = :binary.split(bytes, "\n", [:global, :trim])
      {:ok, %{first: commit.from, last: commit.from + length(lines) - 1, lines: lines}}
    else
      :error
    end
  end

  @doc """
  All groups of a file that count, in order.

  Skips what was never finished and what landed in the wrong place. A group that
  was damaged later is skipped as well, which leaves a gap in the positions if
  there is anything after it.
  """
  @spec groups(binary()) :: [group()]
  def groups(file) do
    start = byte_size(@header)
    ends = for {position, 1} <- :binary.matches(file, "\n"), position >= start, do: position + 1

    {groups, _free, _line} =
      Enum.reduce(ends, {[], start, start}, fn stop, {groups, free, line} ->
        case group_until(file, free, line, stop) do
          {:ok, group} -> {[group | groups], stop, stop}
          :error -> {groups, free, stop}
        end
      end)

    Enum.reverse(groups)
  end

  # `free` is where the last group ended, `line` where the line up to `stop` starts.
  # A group starts in the middle of a line if the line feed before it was damaged.
  defp group_until(file, free, line, stop) do
    with {:ok, commit} <- file |> binary_part(line, stop - line) |> last_commit(),
         true <- commit.offset >= free and commit.offset < stop do
      file |> binary_part(commit.offset, stop - commit.offset) |> group(commit)
    else
      _no_group -> :error
    end
  end

  defp line(entry) do
    fields =
      for {field, value} <- fields(entry), do: [JSON.encode_to_iodata!(field), ":", value, ","]

    [
      "{",
      fields,
      ~s("term":"),
      entry |> :erlang.term_to_binary(compressed: 1) |> Base.encode64(),
      ~s("})
    ]
  end

  defp entry(line) do
    fields =
      line
      |> JSON.decode!()
      |> Map.fetch!("term")
      |> Base.decode64!()
      |> :erlang.binary_to_term()
      |> Map.from_struct()

    # A field that `Entry` got since then has its default.
    struct(Entry, fields)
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
