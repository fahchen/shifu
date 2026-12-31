defmodule Shifu.Tape.Jsonl.DiskTest do
  use ExUnit.Case, async: true

  alias Shifu.Tape.Jsonl.Disk

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{path: Path.join(dir, "file")}
  end

  test "creates a file once", %{path: path, tmp_dir: dir} do
    assert Disk.create(path, "first") == :ok
    assert Disk.create(path, "second") == :ok

    assert File.read!(path) == "first"
    assert File.ls!(dir) == ["file"]
  end

  test "of many that create a file, all find the same one", %{path: path, tmp_dir: dir} do
    contents =
      1..20
      |> Task.async_stream(fn writer ->
        :ok = Disk.create(path, String.duplicate("#{writer} ", 1000))
        File.read!(path)
      end)
      |> Enum.map(fn {:ok, content} -> content end)

    assert [_content] = Enum.uniq(contents)
    assert File.ls!(dir) == ["file"]
  end

  test "a directory that isn't there is an error", %{path: path} do
    path = Path.join(path, "file")

    assert Disk.create(path, "content") == {:error, :enoent}
    assert Disk.sync_directory(path) == {:error, :enoent}
    assert Disk.make_directory(path) == {:error, :enoent}
    assert Disk.parent(path) == {:error, :enoent}
  end

  test "creates a directory once", %{path: path, tmp_dir: dir} do
    assert Disk.make_directory(path) == :ok
    assert Disk.make_directory(path) == :ok
    assert File.ls!(dir) == ["file"]
    assert Disk.parent(Path.join(path, "file")) == :ok
  end
end
