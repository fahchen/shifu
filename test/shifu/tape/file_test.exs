defmodule Shifu.Tape.FileTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{storage: {Shifu.Tape.File, dir: dir}}
  end

  use Shifu.TapeContract

  test "any Session ID gets files of its own", %{storage: storage, tmp_dir: dir} do
    ids = ["a", "A", "a.b", "a/b", "../a", "a%2Fb", "会话 1", ""]

    for id <- ids, do: assert(Tape.append(Tape.new(id, storage), 0, [entry(1, id)]) == :ok)
    for id <- ids, do: assert(Tape.read(Tape.new(id, storage)) == {:ok, [entry(1, id)]})

    names = File.ls!(dir)
    assert "a.tape" in names
    assert "%2E%2E%2Fa.tape" in names
    assert names |> Enum.uniq_by(&String.downcase/1) |> length() == length(ids)
  end

  test "an ID that is too long is an error", %{storage: storage} do
    tape = Tape.new(String.duplicate("a", 300), storage)

    assert Tape.append(tape, 0, [entry(1, "a")]) == {:error, :enametoolong}
    assert Tape.read(tape) == {:error, :enametoolong}
    assert Tape.save_snapshot(tape, %{}) == {:error, :enametoolong}
    assert Tape.load_snapshot(tape) == {:error, :enametoolong}
  end

  test "a snapshot that was changed or cut isn't loaded", %{tape: tape, tmp_dir: dir} do
    path = Path.join(dir, "s_1.snapshot")
    :ok = Tape.save_snapshot(tape, %{position: 1})
    content = File.read!(path)
    size = byte_size(content) - 1

    File.write!(path, binary_part(content, 0, size))
    assert Tape.load_snapshot(tape) == {:error, :damaged_snapshot}

    File.write!(path, "something else")
    assert Tape.load_snapshot(tape) == {:error, :unknown_format}

    assert Tape.save_snapshot(tape, %{position: 2}) == :ok
    assert Tape.load_snapshot(tape) == {:ok, %{position: 2}}
  end

  test "a missing directory is an error", %{tmp_dir: dir} do
    tape = Tape.new("s_1", {Shifu.Tape.File, dir: Path.join(dir, "missing")})

    assert Tape.append(tape, 0, [entry(1, "a")]) == {:error, :enoent}
    assert Tape.read(tape) == {:error, :enoent}
    assert Tape.save_snapshot(tape, %{}) == {:error, :enoent}
    assert Tape.load_snapshot(tape) == {:error, :enoent}
  end
end
