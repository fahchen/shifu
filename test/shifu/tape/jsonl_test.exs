defmodule Shifu.Tape.JsonlTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{storage: {Shifu.Tape.Jsonl, dir: dir}}
  end

  use Shifu.TapeContract

  test "any Session ID gets a file of its own", %{storage: storage, tmp_dir: dir} do
    ids = ["a", "A", "a.b", "a/b", "../a", "a%2Fb", "会话 1", ""]

    for id <- ids, do: assert(Tape.append(Tape.new(id, storage), 0, [entry(1, id)]) == :ok)
    for id <- ids, do: assert(Tape.read(Tape.new(id, storage)) == {:ok, [entry(1, id)]})

    names = File.ls!(dir)
    assert "a.jsonl" in names
    assert "%2E%2E%2Fa.jsonl" in names
    assert names |> Enum.uniq_by(&String.downcase/1) |> length() == length(ids)
  end

  test "an ID that is too long is an error", %{storage: storage} do
    tape = Tape.new(String.duplicate("a", 300), storage)

    assert Tape.append(tape, 0, [entry(1, "a")]) == {:error, :enametoolong}
    assert Tape.read(tape) == {:error, :enametoolong}
    assert Tape.save_snapshot(tape, %{}) == {:error, :enametoolong}
    assert Tape.load_snapshot(tape) == {:error, :enametoolong}
  end

  test "a missing directory is an error", %{tmp_dir: dir} do
    tape = Tape.new("s_1", {Shifu.Tape.Jsonl, dir: Path.join(dir, "missing")})

    assert Tape.append(tape, 0, [entry(1, "a")]) == {:error, :enoent}
    assert Tape.read(tape) == {:error, :enoent}
    assert Tape.save_snapshot(tape, %{}) == {:error, :enoent}
    assert Tape.load_snapshot(tape) == {:error, :enoent}
  end

  describe "after a crash or damage" do
    setup %{tape: tape, tmp_dir: dir} do
      groups = [[entry(1, "a"), entry(2, "b")], [entry(3, "c")], [entry(4, "d")]]

      ends =
        for [%{position: first} | _rest] = group <- groups do
          :ok = Tape.append(tape, first - 1, group)
          File.stat!(Path.join(dir, "s_1.jsonl")).size
        end

      %{path: Path.join(dir, "s_1.jsonl"), groups: groups, ends: ends}
    end

    test "a write that stopped at any byte leaves the groups before it", context do
      %{tape: tape, path: path, groups: groups, ends: [_first, from, to]} = context
      content = File.read!(path)
      whole = groups |> Enum.take(2) |> Enum.concat()

      for size <- from..(to - 1) do
        File.write!(path, binary_part(content, 0, size))
        assert Tape.read(tape) == {:ok, whole}

        # The Session goes on from there.
        assert Tape.append(tape, 3, [entry(4, size)]) == :ok
        assert Tape.append(tape, 4, [entry(5, size)]) == :ok
        assert Tape.read(tape) == {:ok, whole ++ [entry(4, size), entry(5, size)]}
      end
    end

    test "damage before the last group is found when it is read", context do
      %{tape: tape, path: path, ends: [first, second, _third]} = context
      content = File.read!(path)

      for offset <- first..(second - 1) do
        <<before::binary-size(^offset), byte, rest::binary>> = content
        File.write!(path, <<before::binary, Bitwise.bxor(byte, 1), rest::binary>>)

        assert Tape.read(tape) == {:error, {:corrupt, 3}}
        assert Tape.read(tape, 4) == {:ok, [entry(4, "d")]}
      end
    end

    test "a line that gets longer or shorter is damage to all that follows", context do
      %{tape: tape, path: path} = context
      content = File.read!(path)
      [_header, _first, _second, third, _fourth] = String.split(content, "\n", trim: true)

      for edited <- [String.replace(third, "note", "a note"), String.replace(third, "note", "")] do
        File.write!(path, String.replace(content, third, edited))

        assert Tape.read(tape) == {:error, {:corrupt, 3}}
        assert Tape.append(tape, 2, [entry(3, "x")]) == {:error, {:corrupt, 3}}
        assert Tape.append(tape, 4, [entry(5, "x")]) == {:error, {:corrupt, 3}}
      end
    end

    test "many writers that keep trying write every position once", %{tape: tape} do
      1..8
      |> Task.async_stream(fn writer -> write_until(tape, writer, 60) end, timeout: 60_000)
      |> Stream.run()

      # Reading fails if a position is there twice or not at all.
      assert {:ok, entries} = Tape.read(tape)
      assert length(entries) >= 60
    end
  end

  # Appends groups of two, starting over from what is there on every conflict.
  defp write_until(tape, writer, stop) do
    {:ok, entries} = Tape.read(tape)
    last = length(entries)

    if last < stop do
      group = [entry(last + 1, writer), entry(last + 2, writer)]
      assert Tape.append(tape, last, group) in [:ok, {:error, :conflict}]
      write_until(tape, writer, stop)
    end
  end
end
