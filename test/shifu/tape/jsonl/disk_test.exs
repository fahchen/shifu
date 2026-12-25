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

  test "replaces a file", %{path: path, tmp_dir: dir} do
    assert Disk.replace(path, "first") == :ok
    assert Disk.replace(path, ["sec", "ond"]) == :ok

    assert File.read!(path) == "second"
    assert File.ls!(dir) == ["file"]
  end

  test "nothing is left behind when the name can't be given", %{path: path, tmp_dir: dir} do
    File.mkdir!(path)

    assert {:error, _reason} = Disk.replace(path, "content")
    assert File.ls!(dir) == ["file"]
  end

  test "a directory that isn't there is an error", %{path: path} do
    path = Path.join(path, "file")

    assert Disk.create(path, "content") == {:error, :enoent}
    assert Disk.replace(path, "content") == {:error, :enoent}
    assert Disk.sync_directory(path) == {:error, :enoent}
    refute Disk.directory?(path)
  end
end
