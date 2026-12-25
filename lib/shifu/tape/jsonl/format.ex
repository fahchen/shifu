defmodule Shifu.Tape.Jsonl.Format do
  @moduledoc """
  The bytes of a Tape file: a header, then one record for each group.

  | record | bytes |
  | --- | --- |
  | marker | 16, the same in the whole file |
  | offset | 8, where the record was meant to start |
  | first and last position | 8 each |
  | size of the entries | 8 |
  | entries | any |
  | checksum of all of the above | 4 |
  | size of the entries again | 8 |
  | last byte | 1, always 255 |

  Four of these are there because nothing is ever cut off or overwritten:

    * The **marker** is random and never leaves the file. It finds the next
      record after bytes that were never finished, whatever the entries contain.
    * A record that isn't at its own **offset** doesn't count. Another writer
      got in between, after this one had looked at the end of the file.
    * The **size at the end** finds the last record without reading the rest.
    * The **last byte** is one that no marker contains. When a write stops just
      before its end, the bytes of the next record come where the missing ones
      should be. They can't be equal, so the first record stays unfinished and
      can't take a piece of the next one.
  """

  alias Shifu.Entry

  @magic "shifu.tape"
  @version 1
  @marker_size 16
  @last_byte 255

  @header_size byte_size(@magic) + 1 + @marker_size
  @prefix_size @marker_size + 4 * 8
  @trailer_size 8 + 1
  @suffix_size 4 + @trailer_size

  @typedoc "Separates the records of one file."
  @type marker :: <<_::128>>

  @typedoc "A record as it is in the file. `offset` is where it was meant to be."
  @type group_record :: %{
          offset: non_neg_integer(),
          first: Entry.position(),
          last: Entry.position(),
          payload: binary(),
          size: pos_integer()
        }

  @doc "Size of the header, where the first record starts."
  @spec header_size() :: pos_integer()
  def header_size, do: @header_size

  @doc "The header of a new file, with a marker of its own."
  @spec new_header() :: binary()
  def new_header do
    marker = for <<byte <- :rand.bytes(@marker_size)>>, into: <<>>, do: <<rem(byte, @last_byte)>>
    <<@magic, @version, marker::binary>>
  end

  @doc "Reads the marker from the start of a file."
  @spec marker(binary()) :: {:ok, marker()} | {:error, :unknown_format}
  def marker(<<@magic, @version, marker::binary-size(@marker_size), _records::binary>>),
    do: {:ok, marker}

  def marker(_other), do: {:error, :unknown_format}

  @doc "The record of a group that is meant to start at `offset`."
  @spec encode(marker(), non_neg_integer(), [Entry.t(), ...]) :: binary()
  def encode(marker, offset, [%Entry{position: first} | _rest] = entries) do
    payload = :erlang.term_to_binary(entries)
    size = byte_size(payload)
    last = first + length(entries) - 1

    checked = <<marker::binary, offset::64, first::64, last::64, size::64, payload::binary>>

    <<checked::binary, :erlang.crc32(checked)::32, size::64, @last_byte>>
  end

  @doc "The entries of a record."
  @spec entries(group_record()) :: [Entry.t()]
  def entries(record), do: :erlang.binary_to_term(record.payload)

  @doc "Reads the record that `bytes` start with."
  @spec decode(binary(), marker()) :: {:ok, group_record()} | :error
  def decode(bytes, marker) do
    with <<^marker::binary-size(@marker_size), offset::64, first::64, last::64, size::64,
           payload::binary-size(size), checksum::32, size::64, @last_byte, _rest::binary>> <-
           bytes,
         ^checksum <- :erlang.crc32(binary_part(bytes, 0, @prefix_size + size)) do
      {:ok, %{offset: offset, first: first, last: last, payload: payload, size: total(size)}}
    else
      _damaged -> :error
    end
  end

  @doc "How many bytes `start_of_last/2` needs from the end of a record."
  @spec trailer_size() :: pos_integer()
  def trailer_size, do: @trailer_size

  @doc """
  Where the record that ends at `stop` starts, going by the size at its end.

  `trailer` are the last bytes before `stop`. Only `decode/2` can tell whether
  there really is a record.
  """
  @spec start_of_last(binary(), non_neg_integer()) :: {:ok, non_neg_integer()} | :error
  def start_of_last(<<size::64, @last_byte>>, stop)
      when stop - size >= @header_size + @prefix_size + @suffix_size,
      do: {:ok, stop - total(size)}

  def start_of_last(_trailer, _stop), do: :error

  @doc """
  All records of a file that count, in order.

  Skips what was never finished and what landed in the wrong place. A record
  that was damaged later is skipped as well, which leaves a gap in the positions
  if there is anything after it.
  """
  @spec records(binary(), marker()) :: [group_record()]
  def records(file, marker), do: records(file, marker, @header_size, [])

  defp records(file, marker, offset, found) do
    case file |> tail(offset) |> decode(marker) do
      {:ok, %{offset: ^offset} = record} ->
        records(file, marker, offset + record.size, [record | found])

      {:ok, misplaced} ->
        records(file, marker, offset + misplaced.size, found)

      :error ->
        case next_marker(file, marker, offset + 1) do
          nil -> Enum.reverse(found)
          next -> records(file, marker, next, found)
        end
    end
  end

  defp next_marker(file, _marker, from) when from >= byte_size(file), do: nil

  defp next_marker(file, marker, from) do
    case :binary.match(file, marker, scope: {from, byte_size(file) - from}) do
      {offset, _size} -> offset
      :nomatch -> nil
    end
  end

  defp tail(file, offset), do: binary_part(file, offset, byte_size(file) - offset)

  defp total(size), do: @prefix_size + size + @suffix_size
end
