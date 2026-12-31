defmodule Shifu.Tape.Jsonl.LogTest do
  use ExUnit.Case, async: true

  import Shifu.TapeContract, only: [entry: 2]

  alias Shifu.Tape.Jsonl.Format
  alias Shifu.Tape.Jsonl.Limit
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
    [first, second, third] = entries = for number <- 1..3, do: entry(number, "x")

    assert Log.read(path, 0) == {:ok, []}
    assert Log.append(path, 0, [first, second]) == :ok
    assert Log.append(path, 2, [third]) == :ok

    assert Log.read(path, 0) == {:ok, entries}
    # In the middle of a group.
    assert Log.read(path, 1) == {:ok, [second, third]}
    assert Log.read(path, 3) == {:ok, []}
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

    assert Log.read(path, 0) == {:ok, [entry(1, "a")]}
    assert Log.append(path, 2, [entry(3, "c")]) == {:error, :conflict}
    assert Log.append(path, 1, [entry(2, "again")]) == :ok
    assert Log.append(path, 2, [entry(3, "c")]) == :ok
    assert Log.read(path, 0) == {:ok, [entry(1, "a"), entry(2, "again"), entry(3, "c")]}
  end

  test "the first group was never finished", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])
    cut(path, 1)

    assert Log.read(path, 0) == {:ok, []}
    assert Log.append(path, 0, [entry(1, "again")]) == :ok
    assert Log.read(path, 0) == {:ok, [entry(1, "again")]}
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
    assert Log.read(path, 0) == {:ok, [entry(1, "a"), entry(2, "fast")]}
    assert Log.append(path, 3, [entry(4, "x")]) == {:error, :conflict}
    assert Log.append(path, 2, [entry(3, "next")]) == :ok
    assert Log.read(path, 1) == {:ok, [entry(2, "fast"), entry(3, "next")]}
  end

  test "another writer is in the middle of its write", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])

    opened(path, fn file ->
      {:ok, tail} = Log.tail(file)
      lines = Format.encode([entry(2, "other")], tail.size)
      half = div(byte_size(lines), 2)

      # This writer sees the first half only and takes it for unfinished.
      :ok = :file.write(file, binary_part(lines, 0, half))
      {:ok, seen} = Log.tail(file)
      assert %{last: 1} = seen

      :ok = :file.write(file, binary_part(lines, half, byte_size(lines) - half))
      assert Log.write(file, seen, [entry(2, "mine")]) == {:error, :conflict}
    end)

    assert Log.read(path, 0) == {:ok, [entry(1, "a"), entry(2, "other")]}
  end

  test "a missing directory isn't an empty Tape", %{path: path} do
    path = Path.join(path, "log")

    assert Log.read(path, 0) == {:error, :enoent}
    assert Log.append(path, 0, [entry(1, "a")]) == {:error, :enoent}
  end

  test "a file that isn't a Tape is left alone", %{path: path} do
    for content <- ["", "something else that is longer than a header"] do
      File.write!(path, content)

      assert Log.read(path, 0) == {:error, :unknown_format}
      assert Log.append(path, 0, [entry(1, "a")]) == {:error, :unknown_format}
      assert File.read!(path) == content
    end
  end

  test "other errors are passed on", %{path: path} do
    File.mkdir!(path)
    assert Log.read(path, 0) == {:error, :eisdir}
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

  test "a failed read is an error, too", %{path: path} do
    :ok = Log.append(path, 0, [entry(1, "a")])
    assert File.open(path, [:append, :raw, :binary], &Log.tail/1) == {:ok, {:error, :ebadf}}
  end

  # So that a time limit is one for each of them, see `Shifu.Tape.Jsonl.Limit`.
  test "each block that is read and each group is a step of its own", %{path: path} do
    text = Base.encode64(:rand.bytes(300_000))
    for number <- 1..6, do: :ok = Log.append(path, number - 1, [entry(number, text)])
    blocks = div(File.stat!(path).size, 1_048_576) + 1
    assert blocks >= 3

    steps = :trace.session_create(:steps, self(), [])
    test = self()

    reader =
      Task.async(fn ->
        send(test, {:reader, self()})
        receive(do: (:read -> Log.read(path, 0)))
      end)

    assert_receive {:reader, pid}
    1 = :trace.process(steps, pid, true, [:call])
    1 = :trace.function(steps, {Limit, :further, 0}, true, [:local])
    send(pid, :read)
    assert {:ok, [_1, _2, _3, _4, _5, _6]} = Task.await(reader)
    delivered = :trace.delivered(steps, pid)
    assert_receive {:trace_delivered, ^pid, ^delivered}
    true = :trace.session_destroy(steps)

    assert length(further()) >= blocks + 6
  end

  defp further do
    receive do
      {:trace, _pid, :call, {Limit, :further, []}} = step -> [step | further()]
    after
      0 -> []
    end
  end

  describe "snapshots" do
    defp commits(path), do: path |> File.read!() |> Format.snapshots() |> Enum.reverse()

    # What the kernel does: a snapshot, and the entries from the last one it covers.
    defp from_snapshot(path) do
      {:ok, %{number: number} = snapshot} = Log.load_snapshot(path)
      {:ok, entries} = Log.read(path, number - 1)
      {snapshot, entries}
    end

    test "are in the file, but not among the entries", %{path: path} do
      assert Log.load_snapshot(path) == {:ok, nil}
      assert Log.save_snapshot(path, "empty") == :ok
      assert Log.load_snapshot(path) == {:ok, "empty"}
      assert Log.read(path, 0) == {:ok, []}

      assert Log.append(path, 0, [entry(1, "a"), entry(2, "b")]) == :ok
      assert Log.save_snapshot(path, %{number: 2}) == :ok
      assert Log.append(path, 2, [entry(3, "c")]) == :ok

      assert [{%{after: 0}, _first_stop}, {%{after: 2}, _second_stop}] = commits(path)
      assert Log.read(path, 0) == {:ok, [entry(1, "a"), entry(2, "b"), entry(3, "c")]}
      assert from_snapshot(path) == {%{number: 2}, [entry(2, "b"), entry(3, "c")]}
    end

    test "are written once the file has grown by the size of the last one", %{path: path} do
      big = :rand.bytes(10_000)
      :ok = Log.append(path, 0, [entry(1, "x")])

      for number <- 2..200 do
        :ok = Log.append(path, number - 1, [entry(number, "x")])
        :ok = Log.save_snapshot(path, {number, big})
      end

      snapshots = commits(path)
      assert length(snapshots) in 3..10

      for [{_commit, stop}, {next, _next_stop}] <- Enum.chunk_every(snapshots, 2, 1, :discard) do
        assert next.offset - stop > byte_size(big)
      end

      {last, _stop} = List.last(snapshots)
      assert Log.load_snapshot(path) == {:ok, {last.after, big}}
    end

    test "are found in a file of any size", %{path: path} do
      # Over two of the blocks that are read at once.
      text = Base.encode64(:rand.bytes(300_000))
      :ok = Log.append(path, 0, [entry(1, "a")])
      :ok = Log.save_snapshot(path, %{number: 1})
      for number <- 2..7, do: :ok = Log.append(path, number - 1, [entry(number, text)])

      assert File.stat!(path).size > 2 * 1_048_576
      assert {%{number: 1}, [%{number: 1} | _rest] = entries} = from_snapshot(path)
      assert length(entries) == 7
    end

    test "are passed over if they were cut, changed or in the wrong place", %{path: path} do
      :ok = Log.append(path, 0, [entry(1, "a")])
      :ok = Log.save_snapshot(path, %{number: 1})
      :ok = Log.append(path, 1, [entry(2, String.duplicate("改", 300))])
      before = File.read!(path)
      :ok = Log.save_snapshot(path, %{number: 2})
      content = File.read!(path)

      for stop <- byte_size(before)..(byte_size(content) - 1) do
        <<_same::binary-size(^stop), byte, rest::binary>> = content

        for broken <- [
              binary_part(content, 0, stop),
              binary_part(content, 0, stop) <> <<Bitwise.bxor(byte, 1)>> <> rest
            ] do
          File.write!(path, broken)
          assert Log.load_snapshot(path) == {:ok, %{number: 1}}

          assert Log.append(path, 2, [entry(3, "c")]) == :ok
          assert {:ok, [_first, _second, %{number: 3}]} = Log.read(path, 0)
        end
      end

      File.write!(
        path,
        before <>
          "somewhere else" <>
          binary_part(content, byte_size(content), byte_size(before) - byte_size(content))
      )

      assert Log.load_snapshot(path) == {:ok, %{number: 1}}
    end

    test "don't count without the entry they were made after", %{path: path} do
      :ok = Log.append(path, 0, [entry(1, "a")])
      :ok = Log.save_snapshot(path, %{number: 1})
      start = File.stat!(path).size
      :ok = Log.append(path, 1, [entry(2, String.duplicate("改", 300))])
      :ok = Log.save_snapshot(path, %{number: 2})
      assert Log.load_snapshot(path) == {:ok, %{number: 2}}

      content = File.read!(path)
      <<before::binary-size(^start), _byte, rest::binary>> = content
      File.write!(path, before <> "?" <> rest)

      assert Log.load_snapshot(path) == {:ok, %{number: 1}}
      assert Log.read(path, 0) == {:error, {:corrupt, 2}}
      assert Log.append(path, 1, [entry(2, "b")]) == {:error, {:corrupt, 2}}
    end

    test "that got in between don't take the place of a group", %{path: path} do
      :ok = Log.append(path, 0, [entry(1, "a")])

      opened(path, fn slow ->
        {:ok, tail} = Log.tail(slow)
        :ok = Log.save_snapshot(path, %{number: 1})

        assert Log.write(slow, tail, [entry(2, "b")]) == {:error, :conflict}
        assert Log.write(slow, tail, {:snapshot, "old"}) == {:error, :conflict}
      end)

      assert Log.load_snapshot(path) == {:ok, %{number: 1}}
      assert Log.append(path, 1, [entry(2, "b")]) == :ok
      assert Log.read(path, 0) == {:ok, [entry(1, "a"), entry(2, "b")]}
    end

    test "that are saved all the time never cause a conflict", %{path: path} do
      :ok = Log.append(path, 0, [entry(1, "x")])
      parent = self()

      saver =
        spawn_link(fn ->
          for nth <- Stream.iterate(1, &(&1 + 1)) do
            opened(path, fn file ->
              {:ok, tail} = Log.tail(file)
              Log.write(file, tail, {:snapshot, nth})
            end)

            if nth == 20, do: send(parent, :started)
          end
        end)

      assert_receive :started, 5_000

      for number <- 2..40,
          do: assert(Log.append(path, number - 1, [entry(number, "x")]) == :ok)

      Process.unlink(saver)
      Process.exit(saver, :kill)

      assert {:ok, entries} = Log.read(path, 0)
      assert length(entries) == 40
    end

    test "a file that isn't a Tape has none and gets none", %{path: path} do
      File.write!(path, "something else that is longer than a header")

      assert Log.load_snapshot(path) == {:error, :unknown_format}
      assert Log.save_snapshot(path, "a") == {:error, :unknown_format}
    end
  end

  test "random writes, crashes and late writers", %{path: path} do
    for seed <- 1..15 do
      :rand.seed(:exsss, seed)
      file = "#{path}_#{seed}"
      :ok = Log.append(file, 0, [entry(1, 0)])

      Enum.reduce(1..60, [entry(1, 0)], fn _step, entries ->
        entries = step(:rand.uniform(6), file, entries)
        assert Log.read(file, 0) == {:ok, entries}, "seed #{seed}"

        case Log.load_snapshot(file) do
          {:ok, nil} ->
            :ok

          {:ok, {number, hash, _filling}} ->
            assert hash == entries |> Enum.take(number) |> :erlang.phash2()
            assert Log.read(file, number - 1) == {:ok, Enum.drop(entries, number - 1)}
        end

        entries
      end)
    end
  end

  # What the kernel stores: something that is computed from the entries so far.
  defp snapshot(entries),
    do: {length(entries), :erlang.phash2(entries), :rand.bytes(:rand.uniform(3_000))}

  defp more(entries) do
    last = length(entries)
    for nth <- 1..:rand.uniform(3), do: entry(last + nth, :rand.bytes(:rand.uniform(500)))
  end

  defp step(kind, file, entries) when kind in [1, 2] do
    group = more(entries)
    assert Log.append(file, length(entries), group) == :ok
    entries ++ group
  end

  defp step(3, file, entries) do
    assert Log.save_snapshot(file, snapshot(entries)) == :ok
    entries
  end

  # A write that stops somewhere.
  defp step(kind, file, entries) when kind in [4, 5] do
    content = if kind == 4, do: more(entries), else: {:snapshot, snapshot(entries)}
    size = File.stat!(file).size

    opened(file, fn io ->
      {:ok, tail} = Log.tail(io)
      :ok = Log.write(io, tail, content)
    end)

    cut(file, :rand.uniform(File.stat!(file).size - size))
    entries
  end

  # Two that saw the same end of the file.
  defp step(6, file, entries) do
    contents = Enum.shuffle([more(entries), {:snapshot, snapshot(entries)}])

    [first, second] =
      opened(file, fn io ->
        {:ok, tail} = Log.tail(io)
        for content <- contents, do: Log.write(io, tail, content)
      end)

    assert {first, second} == {:ok, {:error, :conflict}}
    if is_list(hd(contents)), do: entries ++ hd(contents), else: entries
  end
end
