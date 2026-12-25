defmodule Shifu.Tape.Jsonl.FormatTest do
  use ExUnit.Case, async: true

  import Shifu.TapeContract, only: [entry: 2]

  alias Shifu.Tape.Jsonl.Format

  setup do
    header = Format.new_header()
    {:ok, marker} = Format.marker(header)
    %{header: header, marker: marker}
  end

  # Adds each group where the file ends, the way a writer does.
  defp add(file, marker, groups) do
    Enum.reduce(groups, file, &(&2 <> Format.encode(marker, byte_size(&2), &1)))
  end

  defp entries(file, marker) do
    file |> Format.records(marker) |> Enum.flat_map(&Format.entries/1)
  end

  defp flip(file, offset) do
    <<before::binary-size(^offset), byte, rest::binary>> = file
    <<before::binary, Bitwise.bxor(byte, 1), rest::binary>>
  end

  test "every file has a marker of its own", %{header: header, marker: marker} do
    assert byte_size(header) == Format.header_size()
    assert {:ok, other} = Format.marker(Format.new_header())
    assert other != marker
  end

  test "a file with another header isn't read", %{header: header} do
    assert Format.marker("") == {:error, :unknown_format}
    assert Format.marker(flip(header, 0)) == {:error, :unknown_format}
    # A later version of the format.
    assert Format.marker(flip(header, 10)) == {:error, :unknown_format}
  end

  test "groups come back in order", %{header: header, marker: marker} do
    first = [entry(1, "a"), entry(2, {:b, "改完"})]
    second = [entry(3, nil)]
    file = add(header, marker, [first, second])

    assert Format.records(header, marker) == []
    assert entries(file, marker) == first ++ second
    assert [%{first: 1, last: 2}, %{first: 3, last: 3}] = Format.records(file, marker)
  end

  test "the last record is found from the end", %{header: header, marker: marker} do
    before = add(header, marker, [[entry(1, "a")]])
    file = add(before, marker, [[entry(2, "b")]])
    size = byte_size(file)

    trailer = binary_part(file, size, -Format.trailer_size())

    assert Format.start_of_last(trailer, size) == {:ok, byte_size(before)}
  end

  test "a size that doesn't fit into the file is no record" do
    assert Format.start_of_last(<<100::64, 255>>, 120) == :error
    assert Format.start_of_last("short", 1000) == :error
  end

  test "a file cut at any byte keeps the groups before the cut", %{header: header, marker: marker} do
    groups = [[entry(1, "a"), entry(2, "b")], [entry(3, "c")], [entry(4, "d")]]
    file = add(header, marker, groups)

    ends = Enum.map(1..3, &byte_size(add(header, marker, Enum.take(groups, &1))))

    for size <- byte_size(header)..byte_size(file) do
      whole = Enum.count(ends, &(&1 <= size))
      cut = binary_part(file, 0, size)

      assert entries(cut, marker) == groups |> Enum.take(whole) |> Enum.concat()

      # Writing goes on after the cut, and what was cut off stays gone.
      next = [entry(whole + 10, "next")]
      continued = add(cut, marker, [next])
      assert entries(continued, marker) == entries(cut, marker) ++ next
    end
  end

  test "nothing that follows completes a record that was cut", %{header: header} do
    prefix = binary_part(header, 0, byte_size(header) - 16)

    # The next record starts with the marker, so its first byte can be anything
    # that a marker has. One of them would be the byte that is missing.
    for byte <- 0..254 do
      marker = :binary.copy(<<byte>>, 16)
      start = add(prefix <> marker, marker, [[entry(1, "a")]])
      whole = add(start, marker, [[entry(2, "cut")]])

      for missing <- 1..20 do
        cut = binary_part(whole, 0, byte_size(whole) - missing)
        next = [entry(2, "next")]

        assert entries(cut, marker) == [entry(1, "a")]
        assert entries(add(cut, marker, [next]), marker) == [entry(1, "a") | next]
      end
    end
  end

  test "a marker never has the byte that ends a record", %{marker: marker} do
    record = Format.encode(marker, 0, [entry(1, "a")])
    last = :binary.last(record)

    for _file <- 1..200 do
      {:ok, marker} = Format.marker(Format.new_header())
      assert :binary.match(marker, <<last>>) == :nomatch
    end
  end

  test "a changed bit anywhere takes out its own group only", %{header: header, marker: marker} do
    [first, second, third] = groups = [[entry(1, "a")], [entry(2, "b")], [entry(3, "c")]]
    file = add(header, marker, groups)
    from = byte_size(add(header, marker, [first]))
    to = byte_size(add(header, marker, [first, second]))

    for offset <- from..(to - 1) do
      assert entries(flip(file, offset), marker) == first ++ third
    end
  end

  test "blocks that never reached the disk are skipped", %{header: header, marker: marker} do
    file = add(header, marker, [[entry(1, "a")]]) <> <<0::size(4096)-unit(8)>>

    assert entries(file, marker) == [entry(1, "a")]
    assert entries(add(file, marker, [[entry(2, "b")]]), marker) == [entry(1, "a"), entry(2, "b")]
  end

  test "a record in the wrong place doesn't count", %{header: header, marker: marker} do
    # Both writers saw the same end of the file. The first one got there.
    offset = byte_size(header)
    winner = Format.encode(marker, offset, [entry(1, "winner")])
    loser = Format.encode(marker, offset, [entry(1, "loser"), entry(2, "loser")])
    file = header <> winner <> loser

    assert entries(file, marker) == [entry(1, "winner")]

    assert entries(add(file, marker, [[entry(2, "next")]]), marker) == [
             entry(1, "winner"),
             entry(2, "next")
           ]
  end

  test "content that looks like a record isn't one", %{header: header, marker: marker} do
    {:ok, other} = Format.marker(Format.new_header())
    offset = byte_size(header)
    forged = Format.encode(other, offset, [entry(9, "forged")])
    file = add(header, marker, [[entry(1, forged)]])

    # The record around it is cut off, so its content is searched for markers.
    assert entries(binary_part(file, 0, byte_size(file) - 1), marker) == []
  end
end
