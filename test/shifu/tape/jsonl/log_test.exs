defmodule Shifu.Tape.Jsonl.LogTest do
  use ExUnit.Case, async: true

  import Shifu.TapeContract, only: [entry: 2]

  alias Shifu.Tape.Jsonl.Format
  alias Shifu.Tape.Jsonl.Log

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{path: Path.join(dir, "log")}
  end

  defp opened(path, fun) do
    {:ok, result} = File.open(path, [:read, :append, :raw, :binary], fun)
    result
  end

  # Takes bytes off the end, the way a power loss does.
  defp cut(path, bytes) do
    content = File.read!(path)
    File.write!(path, binary_part(content, 0, byte_size(content) - bytes))
  end

  test "appends and reads", %{path: path} do
    [first, second, third] = entries = for position <- 1..3, do: entry(position, "x")

    assert Log.read(path, 1) == {:ok, []}
    assert Log.append(path, 0, [first, second]) == :ok
    assert Log.append(path, 2, [third]) == :ok

    assert Log.read(path, 1) == {:ok, entries}
    # In the middle of a group.
    assert Log.read(path, 2) == {:ok, [second, third]}
    assert Log.read(path, 4) == {:ok, []}
  end

  test "a conflict writes nothing, not even a file", %{path: path} do
    assert Log.append(path, 2, [entry(3, "x")]) == {:error, :conflict}
    refute File.exists?(path)

    assert Log.append(path, 0, [entry(1, "x")]) == :ok
    content = File.read!(path)

    assert Log.append(path, 0, [entry(1, "other")]) == {:error, :conflict}
    assert Log.append(path, 2, [entry(3, "other")]) == {:error, :conflict}
    assert File.read!(path) == content
  end

  test "a group is written after one that was never finished", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])
    :ok = Log.append(path, 1, [entry(2, "b")])
    cut(path, 1)

    assert Log.read(path, 1) == {:ok, [entry(1, "a")]}
    assert Log.append(path, 2, [entry(3, "c")]) == {:error, :conflict}
    assert Log.append(path, 1, [entry(2, "again")]) == :ok
    assert Log.append(path, 2, [entry(3, "c")]) == :ok
    assert Log.read(path, 1) == {:ok, [entry(1, "a"), entry(2, "again"), entry(3, "c")]}
  end

  test "the first group was never finished", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])
    cut(path, 1)

    assert Log.read(path, 1) == {:ok, []}
    assert Log.append(path, 0, [entry(1, "again")]) == :ok
    assert Log.read(path, 1) == {:ok, [entry(1, "again")]}
  end

  test "a writer whose view of the file is old doesn't get in", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])

    opened(path, fn slow ->
      {:ok, tail} = Log.tail(slow)
      assert %{last: 1} = tail

      # Another writer, between the look at the end and the write.
      assert Log.append(path, 1, [entry(2, "fast")]) == :ok
      assert Log.write(slow, tail, [entry(2, "slow"), entry(3, "slow")]) == {:error, :conflict}
    end)

    # What the slow one wrote is there, but it doesn't count.
    assert File.read!(path) =~ "slow"
    assert Log.read(path, 1) == {:ok, [entry(1, "a"), entry(2, "fast")]}
    assert Log.append(path, 3, [entry(4, "x")]) == {:error, :conflict}
    assert Log.append(path, 2, [entry(3, "next")]) == :ok
    assert Log.read(path, 2) == {:ok, [entry(2, "fast"), entry(3, "next")]}
  end

  test "another writer is in the middle of its write", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])

    opened(path, fn file ->
      {:ok, tail} = Log.tail(file)
      record = Format.encode(tail.marker, tail.size, [entry(2, "other")])
      half = div(byte_size(record), 2)

      # This writer sees the first half only and takes it for unfinished.
      :ok = :file.write(file, binary_part(record, 0, half))
      {:ok, seen} = Log.tail(file)
      assert %{last: 1} = seen

      :ok = :file.write(file, binary_part(record, half, byte_size(record) - half))
      assert Log.write(file, seen, [entry(2, "mine")]) == {:error, :conflict}
    end)

    assert Log.read(path, 1) == {:ok, [entry(1, "a"), entry(2, "other")]}
  end

  test "a missing directory isn't an empty Tape", %{path: path} do
    path = Path.join(path, "log")

    assert Log.read(path, 1) == {:error, :enoent}
    assert Log.append(path, 0, [entry(1, "a")]) == {:error, :enoent}
  end

  test "a file that isn't a Tape is left alone", %{path: path} do
    for content <- ["", "something else that is longer than a header"] do
      File.write!(path, content)

      assert Log.read(path, 1) == {:error, :unknown_format}
      assert Log.append(path, 0, [entry(1, "a")]) == {:error, :unknown_format}
      assert File.read!(path) == content
    end
  end

  test "other errors are passed on", %{path: path} do
    File.mkdir!(path)
    assert Log.read(path, 1) == {:error, :eisdir}
  end

  test "a failed write is an error, not a conflict", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])

    {:ok, result} =
      File.open(path, [:read, :raw, :binary], fn read_only ->
        {:ok, tail} = Log.tail(read_only)
        Log.write(read_only, tail, [entry(2, "b")])
      end)

    assert result == {:error, :ebadf}
  end
end
