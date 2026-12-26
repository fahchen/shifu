defmodule Shifu.Tape.Jsonl.FormatTest do
  use ExUnit.Case, async: true

  import Shifu.TapeContract, only: [entry: 2]

  alias Shifu.Awkward
  alias Shifu.Entry
  alias Shifu.Tape.Jsonl.Format

  setup_all do
    %{
      first: [entry(1, "a"), entry(2, {:b, "改完\n了"})],
      second: [entry(3, nil)],
      third: [entry(4, %{x: [1, 2.5]})]
    }
  end

  # Adds each group where the file ends, the way a writer does.
  defp add(file, groups), do: Enum.reduce(groups, file, &(&2 <> next(&2, &1)))

  defp next(file, group) do
    separator = Format.separator(file)
    separator <> Format.encode(group, byte_size(file) + byte_size(separator))
  end

  defp entries(file) do
    {:ok, groups} = groups(file)
    Enum.flat_map(groups, &Format.entries/1)
  end

  defp groups(file) do
    start = byte_size(Format.header())
    file |> binary_part(start, byte_size(file) - start) |> Format.groups(start)
  end

  defp flip(file, offset) do
    <<before::binary-size(^offset), byte, rest::binary>> = file
    <<before::binary, Bitwise.bxor(byte, 1), rest::binary>>
  end

  defp lines(file), do: file |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

  defp random(0), do: random_plain()

  defp random(depth) do
    some = fn -> for _nth <- 1..:rand.uniform(4), do: random(depth - 1) end

    case :rand.uniform(6) do
      1 -> some.()
      2 -> List.to_tuple(some.())
      3 -> Map.new(some.(), &{random(depth - 1), &1})
      4 -> %Awkward.Garbled{value: random(depth - 1)}
      5 -> [random(depth - 1) | random_plain()]
      6 -> random_plain()
    end
  end

  defp random_plain do
    Enum.random([
      nil,
      true,
      :ok,
      :"an atom\n",
      Shifu.Tape,
      :rand.uniform(1_000_000) - 500_000,
      Integer.pow(7, 90),
      :rand.uniform(),
      -0.0,
      "",
      "改完\n了 \"commit\" \\ \0",
      :rand.bytes(:rand.uniform(40)),
      <<5::3>>,
      ~D[2026-12-25],
      ~U[2026-12-25 13:30:00.123456Z],
      ~r/a+/
    ])
  end

  test "each entry is a line that any JSON parser reads", %{first: first, second: second} do
    [header | lines] = Format.header() |> add([first, second]) |> lines()

    assert header == %{"format" => "shifu.tape", "version" => 1}

    assert [
             %{"position" => 1, "type" => "custom", "data" => %{"name" => "note", "data" => "a"}} =
               line,
             %{"position" => 2, "commit" => %{"from" => 1, "offset" => 36}},
             %{"position" => 3, "commit" => %{"from" => 3}}
           ] = lines

    assert line["written_at"] == "2026-12-23T12:30:00Z"
    refute is_map_key(line, "commit")
  end

  test "a line starts with what one looks for" do
    entry =
      Entry.put_position(
        Entry.call_finished(1, :ok, %{"count" => 2}),
        7,
        ~U[2026-12-25 13:30:00.12Z]
      )

    assert ~s({"position":7,"type":"call_finished","written_at":"2026-12-25T13:30:00.12Z","version":1,) <>
             ~s("data":{"call_id":1,"meta":{},"outcome":"ok","value":{"count":2}},"term":") <>
             _rest =
             Format.encode([entry], 36)
  end

  test "what JSON doesn't have is shown as text, and comes back as it was" do
    for {value, shown} <- [
          {[nil, true, 1, 1.5, "text", %{"a" => 1}], [nil, true, 1, 1.5, "text", %{"a" => 1}]},
          {:ok, "ok"},
          {Shifu.Tape, "Shifu.Tape"},
          {{3, 1}, "{3, 1}"},
          {%{:a => 1, {3, 1} => 2, <<255>> => 3}, %{"a" => 1, "{3, 1}" => 2, "<<255>>" => 3}},
          {[1 | 2], "[1 | 2]"},
          {<<255>>, "<<255>>"},
          {<<5::3>>, "<<5::size(3)>>"},
          {~U[2026-12-25 13:30:00Z], "2026-12-25T13:30:00Z"},
          {~D[2026-12-25], "~D[2026-12-25]"},
          {1..3, "1..3"},
          {self(), inspect(self())},
          {&String.length/1, "&String.length/1"}
        ] do
      group = [entry(1, value)]
      file = add(Format.header(), [group])

      assert [_header, %{"data" => %{"data" => ^shown}}] = lines(file)
      assert entries(file) == group
    end
  end

  test "nothing an application defines keeps an entry from being written" do
    for value <- [
          %Awkward.Raises{},
          %{%Awkward.Raises{} => [%Awkward.Raises{}]},
          %Awkward.Garbled{}
        ] do
      file = add(Format.header(), [[entry(1, value)]])

      assert [_header, %{"data" => %{"data" => _shown}}] = lines(file)
      assert entries(file) == [entry(1, value)]
    end
  end

  test "random entries come back as they were" do
    for seed <- 1..300 do
      :rand.seed(:exsss, seed)
      group = for position <- 1..:rand.uniform(4), do: entry(position, random(4))
      file = add(Format.header(), [group])

      assert length(lines(file)) == length(group) + 1
      assert entries(file) === group, "seed #{seed}"
    end
  end

  test "a line that somebody edited makes its group count no more", context do
    %{first: first, second: second, third: third} = context
    file = add(Format.header(), [first, second, third])
    line = file |> String.split("\n") |> Enum.at(3)
    %{"position" => 3, "term" => term} = JSON.decode!(line)

    for edited <- [
          # What people see, though reading doesn't use it.
          String.replace(line, ~s("name":"note"), ~s("name":"memo")),
          # What is read.
          String.replace(line, term, String.reverse(term))
        ] do
      assert edited != line
      assert file |> String.replace(line, edited) |> entries() == first ++ third
    end
  end

  test "a snapshot is a line that takes no position", context do
    %{first: first, second: second} = context
    before = add(Format.header(), [first])
    line = Format.encode_snapshot(%{sum: {1, 2}}, 2, 36, byte_size(before))
    file = before <> line

    assert %{"type" => "snapshot", "commit" => %{"after" => 2, "group" => 36}} =
             JSON.decode!(line)

    assert Format.snapshot(line) == %{sum: {1, 2}}

    assert {:ok, commit} = Format.last_commit(file)
    assert commit.offset == byte_size(before)
    assert Format.whole?(line, commit)
    assert Format.snapshots(file) == [{commit, byte_size(file)}]

    assert entries(add(file, [second])) == first ++ second
  end

  test "the snapshots of a file are found, and nothing that looks like one", context do
    %{first: first, second: second} = context
    commit = %{"after" => 0, "group" => 36, "offset" => 36, "crc" => "00000000"}
    text = ~s(,"commit":{"after":0,"group":36,"offset":36,"crc":"00000000"}}\n)

    group = [entry(3, commit), entry(4, %{"commit" => commit}), entry(5, text)]
    file = add(Format.header(), [first])
    file = file <> Format.encode_snapshot("a", 2, 36, byte_size(file))
    file = add(file, [group])
    file = file <> Format.encode_snapshot(text, 5, 0, byte_size(file))
    file = add(file, [second]) <> ~s(,"commit":{"after":)

    assert [{%{after: 5}, _second_stop}, {%{after: 2}, _first_stop}] = Format.snapshots(file)
  end

  test "what comes after a missing entry is damage", %{first: first, second: second} do
    before = add(Format.header(), [first])
    file = add(before, [second])
    snapshot = Format.encode_snapshot("a", 3, byte_size(before), byte_size(file))

    # Without anything after it, the last group may never have been finished.
    assert entries(flip(file, byte_size(before) + 20)) == first

    assert groups(flip(file <> snapshot, byte_size(before) + 20)) == {:error, {:corrupt, 3}}
    assert groups(before <> "gone\n" <> snapshot) == {:error, {:corrupt, 3}}
  end

  test "an entry from before a change of its struct gets the defaults of now" do
    old = 1 |> entry("a") |> Map.delete(:version) |> Map.put(:gone, true)

    assert entries(add(Format.header(), [[old]])) == [entry(1, "a")]
  end

  test "metadata added to entry data stays absent in entries already on a Tape" do
    old = Entry.call_finished(1, :ok, nil)
    old = %{old | data: Map.delete(old.data, :meta)}
    old = Entry.put_position(old, 1, ~U[2026-12-25 13:30:00Z])

    assert [read] = entries(add(Format.header(), [[old]]))
    assert read.data == old.data
    refute Map.has_key?(read.data, :meta)
  end

  test "a file with another header isn't read" do
    assert Format.check_header(Format.header() <> "more") == :ok
    assert Format.check_header("") == {:error, :unknown_format}

    assert Format.check_header(~s({"format":"shifu.tape","version":2}\n)) ==
             {:error, :unknown_format}
  end

  test "groups come back in order", %{first: first, second: second} do
    file = add(Format.header(), [first, second])

    assert entries(Format.header()) == []
    assert entries(file) == first ++ second
    assert {:ok, [%{first: 1, last: 2}, %{first: 3, last: 3}]} = groups(file)
  end

  test "the last group is found from the end", %{first: first, second: second} do
    before = add(Format.header(), [first])
    file = add(before, [second])
    ending = binary_part(file, byte_size(file), -Format.commit_size())

    assert {:ok, %{offset: offset} = commit} = Format.last_commit(ending)
    assert offset == byte_size(before)

    group = binary_part(file, offset, byte_size(file) - offset)
    assert Format.whole?(group, commit)
    assert %{first: 3, last: 3} = Format.to_group(group, commit)

    refute Format.whole?(file, commit)
    refute Format.whole?("{}", commit)
  end

  test "the largest numbers fit into what is read from the end" do
    huge = Integer.pow(2, 64) - 1
    before = huge - 1
    snapshot = Format.encode_snapshot("a", huge, huge, huge)
    lines = Format.encode([entry(huge, "a")], huge)

    assert {:ok, %{after: ^huge, group: ^huge, offset: ^huge}} =
             snapshot
             |> binary_part(byte_size(snapshot), -Format.commit_size())
             |> Format.last_commit()

    assert {:ok, %{after: ^before, offset: ^huge}} =
             lines |> binary_part(byte_size(lines), -Format.commit_size()) |> Format.last_commit()
  end

  test "a file cut at any byte keeps the groups before the cut, whatever is written next", %{
    first: first,
    second: second,
    third: third
  } do
    groups = [first, second, third]
    file = add(Format.header(), groups)

    ends = Enum.map(1..3, &byte_size(add(Format.header(), Enum.take(groups, &1))))

    for size <- byte_size(Format.header())..byte_size(file) do
      whole = groups |> Enum.take(Enum.count(ends, &(&1 <= size))) |> Enum.concat()
      cut = binary_part(file, 0, size)
      assert entries(cut) == whole

      for more <- [[second], [third, second], [first]] do
        assert entries(add(cut, more)) == whole ++ Enum.concat(more)
      end
    end
  end

  test "a changed bit takes out no group but its own, or the one before it", %{
    first: first,
    second: second,
    third: third
  } do
    file = add(Format.header(), [first, second, third])
    from = byte_size(add(Format.header(), [first]))
    to = byte_size(add(Format.header(), [first, second]))

    for offset <- from..(to - 1), do: assert(entries(flip(file, offset)) == first ++ third)

    # The line feed after a group keeps it apart from the next one.
    assert entries(flip(file, from - 1)) == second ++ third
  end

  test "blocks that never reached the disk are skipped", %{first: first, second: second} do
    file = add(Format.header(), [first]) <> <<0::size(4096)-unit(8)>>

    assert entries(file) == first
    assert entries(add(file, [second])) == first ++ second
  end

  test "a group in the wrong place doesn't count", %{first: first, second: second, third: third} do
    # Both writers saw the same end of the file. The first one got there.
    file = add(Format.header(), [first])
    winner = Format.encode(second, byte_size(file))
    loser = Format.encode([entry(3, "loser"), entry(4, "loser")], byte_size(file))

    assert entries(file <> winner <> loser) == first ++ second
    assert entries(add(file <> winner <> loser, [third])) == first ++ second ++ third

    # The first one stopped in the middle, so both are on one line.
    for size <- 1..(byte_size(winner) - 1) do
      assert entries(file <> binary_part(winner, 0, size) <> loser) == first
    end
  end

  test "content that looks like the end of a group isn't one", %{second: second} do
    commit = %{"from" => 1, "offset" => 36, "crc" => "00000000"}
    text = ~s(,"commit":{"from":1,"offset":36,"crc":"00000000"}})

    for data <- [commit, %{"commit" => commit}, [%{"commit" => commit}], text, text <> "\n"] do
      group = [entry(1, data), entry(2, data)]
      file = add(Format.header(), [group])
      [_header, first, _last] = String.split(file, "\n", trim: true)

      assert Format.last_commit(first) == :error
      assert entries(file) == group
      assert entries(add(file, [second])) == group ++ second
    end
  end
end
