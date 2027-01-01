defmodule Shifu.Tape.JsonlTest do
  use ExUnit.Case, async: true

  import Shifu.SessionCase, only: [await: 1]

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{storage: {Shifu.Tape.Jsonl, dir: dir}}
  end

  use Shifu.TapeContract

  alias Shifu.Tape.Jsonl.Disk
  alias Shifu.Traced

  # What is in the directory, with the content of the files.
  defp files(dir) do
    for path <- dir |> Path.join("**") |> Path.wildcard(match_dot: true), into: %{} do
      {Path.relative_to(path, dir),
       if(File.regular?(path), do: File.read!(path), else: :directory)}
    end
  end

  test "any Session ID gets a directory of its own", %{storage: storage, tmp_dir: dir} do
    ids = ["a", "A", "a.b", "a/b", "../a", "a%2Fb", "会话 1", "", "main", "%"]

    for id <- ids,
        do: assert(Tape.append(Tape.new(id, storage), "main", 0, [entry(1, id)]) == :ok)

    for id <- ids,
        do: assert(Tape.read(Tape.new(id, storage)) == {:ok, %{"main" => [entry(1, id)]}})

    names = File.ls!(dir)
    assert "a" in names
    assert "%2E%2E%2Fa" in names
    assert names |> Enum.uniq_by(&String.downcase/1) |> length() == length(ids)
  end

  test "each line has a file of its own, and other files are none", context do
    %{tape: tape, tmp_dir: dir} = context
    lines = Map.new(["main", "21", "21/3"], &{&1, [entry(&1, 1, "a")]})
    for {line, entries} <- lines, do: :ok = Tape.append(tape, line, 0, entries)

    directory = Path.join(dir, "s_1")
    assert Enum.sort(File.ls!(directory)) == ["21%2F3.jsonl", "21.jsonl", "main.jsonl"]

    # Such as one that a crash has left behind.
    File.write!(Path.join(directory, "main.jsonl.0a.tmp"), "half")
    assert Tape.read(tape) == {:ok, lines}
  end

  test "an ID that is too long is an error", %{storage: storage} do
    tape = Tape.new(String.duplicate("a", 300), storage)

    assert Tape.append(tape, "main", 0, [entry(1, "a")]) == {:error, :enametoolong}
    assert Tape.read(tape) == {:error, :enametoolong}
    assert Tape.save_snapshot(tape, "main", %{number: 0}) == {:error, :enametoolong}
    # No snapshot is there. Reading tells what is wrong.
    assert Tape.load_snapshot(tape, "main") == {:ok, nil}
  end

  test "a missing directory is an error", %{tmp_dir: dir} do
    tape = Tape.new("s_1", {Shifu.Tape.Jsonl, dir: Path.join(dir, "missing")})

    assert Tape.append(tape, "main", 0, [entry(1, "a")]) == {:error, :enoent}
    assert Tape.read(tape) == {:error, :enoent}
    assert Tape.save_snapshot(tape, "main", %{number: 0}) == {:error, :enoent}
    assert Tape.load_snapshot(tape, "main") == {:error, :enoent}
  end

  test "the first group of a line makes sure of the directory, whoever made that", context do
    %{tape: tape, tmp_dir: dir} = context
    directory = Path.join(dir, "s_1")
    # By a writer that was ended before it could sync.
    File.mkdir!(directory)

    synced = fn line, expected ->
      append = fn ->
        :ok = Tape.append(tape, line, expected, [entry(line, expected + 1, "a")])
      end

      for [path] <- Traced.calls({Disk, :sync_directory, 1}, append), do: path
    end

    assert directory in synced.("main", 0)
    assert directory in synced.("2", 0)
    # By now it is safe.
    assert synced.("main", 1) == []
  end

  test "a group that isn't the first one creates nothing", %{tape: tape, tmp_dir: dir} do
    assert Tape.append(tape, "main", 2, [entry(3, "a")]) == {:error, :conflict}
    assert files(dir) == %{}
  end

  describe "a Tape in another format is refused, and left as it is:" do
    # Each way to use it, and a Session that starts with it.
    defp refused(storage, dir) do
      before = files(dir)
      tape = Tape.new("refused", storage)

      assert Tape.read(tape) == {:error, :unknown_format}
      assert Tape.append(tape, "main", 0, [entry(1, "a")]) == {:error, :unknown_format}
      assert Tape.append(tape, "main", 26, [entry(27, "a")]) == {:error, :unknown_format}
      assert Tape.save_snapshot(tape, "main", %{number: 1}) == {:error, :unknown_format}
      assert Tape.load_snapshot(tape, "main") == {:error, :unknown_format}

      opts = [id: "refused", tape: storage, plugins: [Shifu.Plugins.DefaultLoop]]
      assert Shifu.start_session(opts) == {:error, :unknown_format}
      assert files(dir) == before
    end

    # Written by the code of 1a8f641, with snapshots. Its Sessions had one file.
    @tag :capture_log
    test "one from before there were lines", %{storage: storage, tmp_dir: dir} do
      File.cp!("test/fixtures/tape_1a8f641.jsonl", Path.join(dir, "refused.jsonl"))
      refused(storage, dir)
      assert Map.keys(files(dir)) == ["refused.jsonl"]
    end

    @tag :capture_log
    test "one with another version in the header", context do
      %{storage: storage, tmp_dir: dir} = context
      :ok = Tape.append(Tape.new("refused", storage), "main", 0, [entry(1, "a")])
      path = Path.join([dir, "refused", "main.jsonl"])

      for version <- [1, 3] do
        content =
          String.replace(File.read!(path), ~r/"version":\d+/, ~s("version":#{version}),
            global: false
          )

        File.write!(path, content)
        refused(storage, dir)
      end
    end
  end

  describe "a file that hangs" do
    # Whoever opens a named pipe to read waits for somebody who writes.
    setup %{tape: tape, tmp_dir: dir} do
      :ok = Tape.append(tape, "main", 0, [entry(1, "a")])
      path = Path.join([dir, "s_1", "21.jsonl"])
      {"", 0} = System.cmd("mkfifo", [path])
      # Nobody else must be left waiting for it, whatever becomes of the test.
      on_exit(fn -> {:ok, :ok} = File.open(path, [:read, :write, :raw], fn _pipe -> :ok end) end)
      %{tape: Tape.new("s_1", {Shifu.Tape.Jsonl, dir: dir, timeout: 100}), path: path}
    end

    # Capturing logs gives the test a child of its own.
    @tag capture_log: false
    test "is a timeout, and nothing goes on", %{tape: tape} do
      assert Tape.read(tape) == {:error, :timeout}
      assert Tape.load_snapshot(tape, "21") == {:error, :timeout}

      # The other lines don't have to do with it.
      assert Tape.append(tape, "main", 1, [entry(2, "b")]) == :ok
      assert Tape.load_snapshot(tape, "main") == {:ok, nil}

      await(fn -> children() == [] end)
      assert Process.info(self(), :messages) == {:messages, []}
    end

    defp children do
      for pid <- Process.list(), Process.info(pid, :parent) == {:parent, self()}, do: pid
    end
  end

  # Capturing logs gives the test a child of its own.
  @tag capture_log: false
  test "writing that takes too long is a timeout, too", %{tape: tape, tmp_dir: dir} do
    hurried = Tape.new("s_1", {Shifu.Tape.Jsonl, dir: dir, timeout: 0})
    entries = [entry(1, "a")]

    assert Tape.append(hurried, "main", 0, entries) == {:error, :timeout}
    assert Tape.save_snapshot(hurried, "main", %{number: 0}) == {:error, :timeout}
    await(fn -> children() == [] end)

    # Whether it was written is unknown, but it goes on from what is there.
    assert {:ok, lines} = Tape.read(tape)
    if lines == %{}, do: assert(Tape.append(tape, "main", 0, entries) == :ok)
    assert Tape.read(tape) == {:ok, %{"main" => entries}}
  end

  describe "after a crash or damage" do
    setup %{tape: tape, tmp_dir: dir} do
      groups = [[entry(1, "a"), entry(2, "b")], [entry(3, "c")], [entry(4, "d")]]
      path = Path.join([dir, "s_1", "main.jsonl"])

      ends =
        for [%{number: first} | _rest] = group <- groups do
          :ok = Tape.append(tape, "main", first - 1, group)
          File.stat!(path).size
        end

      %{path: path, groups: groups, ends: ends}
    end

    test "a write that stopped at any byte leaves the groups before it", context do
      %{tape: tape, path: path, groups: groups, ends: [_first, from, to]} = context
      content = File.read!(path)
      whole = groups |> Enum.take(2) |> Enum.concat()

      for size <- from..(to - 1) do
        File.write!(path, binary_part(content, 0, size))
        assert Tape.read(tape) == {:ok, %{"main" => whole}}

        # The Session goes on from there.
        assert Tape.append(tape, "main", 3, [entry(4, size)]) == :ok
        assert Tape.append(tape, "main", 4, [entry(5, size)]) == :ok
        more = [entry(4, size), entry(5, size)]
        assert Tape.read(tape) == {:ok, %{"main" => whole ++ more}}
      end
    end

    test "damage before the last group is found when it is read", context do
      %{tape: tape, path: path, ends: [first, second, _third]} = context
      content = File.read!(path)

      for offset <- first..(second - 1) do
        <<before::binary-size(^offset), byte, rest::binary>> = content
        File.write!(path, <<before::binary, Bitwise.bxor(byte, 1), rest::binary>>)

        assert Tape.read(tape) == {:error, {:corrupt, {"main", 3}}}
        assert Tape.read(tape, %{"main" => 3}) == {:ok, %{"main" => [entry(4, "d")]}}
      end
    end

    test "a line that gets longer or shorter is damage to all that follows", context do
      %{tape: tape, path: path} = context
      content = File.read!(path)
      [_header, _first, _second, third, _fourth] = String.split(content, "\n", trim: true)

      for edited <- [String.replace(third, "note", "a note"), String.replace(third, "note", "")] do
        File.write!(path, String.replace(content, third, edited))

        assert Tape.read(tape) == {:error, {:corrupt, {"main", 3}}}

        for {last, entry} <- [{2, entry(3, "x")}, {4, entry(5, "x")}] do
          assert Tape.append(tape, "main", last, [entry]) == {:error, {:corrupt, {"main", 3}}}
        end

        assert Tape.save_snapshot(tape, "main", %{number: 4}) ==
                 {:error, {:corrupt, {"main", 3}}}
      end
    end

    test "damage to the line of a fork says which one it is", context do
      %{tape: tape, path: path, tmp_dir: dir} = context
      File.cp!(path, Path.join([dir, "s_1", "2%2F1.jsonl"]))
      assert Tape.read(tape) == {:error, {:corrupt, {"2/1", 1}}}
    end

    test "many writers that keep trying write every number once", %{tape: tape} do
      1..8
      |> Task.async_stream(fn writer -> write_until(tape, writer, 60) end, timeout: 60_000)
      |> Stream.run()

      # Reading fails if a number is there twice or not at all.
      assert {:ok, %{"main" => entries}} = Tape.read(tape)
      assert length(entries) >= 60
    end
  end

  # Appends groups of two, starting over from what is there on every conflict.
  defp write_until(tape, writer, stop) do
    {:ok, %{"main" => entries}} = Tape.read(tape)
    last = length(entries)

    if last < stop do
      group = [entry(last + 1, writer), entry(last + 2, writer)]
      assert Tape.append(tape, "main", last, group) in [:ok, {:error, :conflict}]
      write_until(tape, writer, stop)
    end
  end
end
