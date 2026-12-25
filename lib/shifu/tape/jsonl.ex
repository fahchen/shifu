defmodule Shifu.Tape.Jsonl do
  @moduledoc """
  Keeps each Tape in a file, in a directory of your choice.

      Shifu.Tape.new("s_1", {Shifu.Tape.Jsonl, dir: "/var/lib/my_app/tapes"})

  The directory has to exist. It isn't created, because a volume that isn't
  mounted would otherwise look like a Session that was never written to.

  ## What it promises

    * A group that was answered with `:ok` survives a crash of the node and a
      power loss, as far as the disk keeps what it has synced.
    * A group that was never finished doesn't count, and the next one is written
      after it. The file only ever grows.
    * Any number of processes can try to write, also from several nodes on one
      machine. One of them gets the position, the others get a conflict.

  ## What it doesn't

    * It needs a local file system on a POSIX system. Network file systems
      don't append in one step.
    * Damage to the last group looks the same as a group that was never
      finished, so that group is dropped. Damage before it is reported as a
      missing position.
    * Reading always goes through the whole file.

  A damaged snapshot is an error too. The Tape has everything that was in it, so
  the Session can be computed from the start instead.

  A Session has two files, `<id>.jsonl` and `<id>.snapshot`. In the names,
  everything but `a-z`, `0-9`, `-` and `_` is percent-encoded, so that IDs stay
  apart where file names ignore case. An ID whose name gets too long for the
  file system is an error.
  """

  @behaviour Shifu.Tape

  alias Shifu.Tape.Jsonl.Disk
  alias Shifu.Tape.Jsonl.Log

  @snapshot_magic "shifu.snapshot"
  @snapshot_version 1

  @impl Shifu.Tape
  def append(session_id, expected, entries, opts),
    do: session_id |> path("jsonl", opts) |> Log.append(expected, entries)

  @impl Shifu.Tape
  def read(session_id, from, opts), do: session_id |> path("jsonl", opts) |> Log.read(from)

  @impl Shifu.Tape
  def save_snapshot(session_id, snapshot, opts) do
    payload = :erlang.term_to_binary(snapshot)
    header = <<@snapshot_magic, @snapshot_version, :erlang.crc32(payload)::32>>

    session_id |> path("snapshot", opts) |> Disk.replace([header, payload])
  end

  @impl Shifu.Tape
  def load_snapshot(session_id, opts) do
    path = path(session_id, "snapshot", opts)

    case File.read(path) do
      {:ok, content} -> decode_snapshot(content)
      {:error, :enoent} -> if Disk.directory?(path), do: {:ok, nil}, else: {:error, :enoent}
      error -> error
    end
  end

  defp decode_snapshot(<<@snapshot_magic, @snapshot_version, checksum::32, payload::binary>>) do
    if :erlang.crc32(payload) == checksum,
      do: {:ok, :erlang.binary_to_term(payload)},
      else: {:error, :damaged_snapshot}
  end

  defp decode_snapshot(_other), do: {:error, :unknown_format}

  defp path(session_id, extension, opts) do
    name = URI.encode(session_id, &(&1 in ?a..?z or &1 in ?0..?9 or &1 in [?-, ?_]))
    opts |> Keyword.fetch!(:dir) |> Path.join("#{name}.#{extension}")
  end
end
