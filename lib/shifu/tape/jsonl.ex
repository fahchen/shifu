defmodule Shifu.Tape.Jsonl do
  @moduledoc """
  Keeps each Tape in a file, in a directory of your choice.

      Shifu.Tape.new("s_1", {Shifu.Tape.Jsonl, dir: "/var/lib/my_app/tapes"})

  The directory has to exist. It isn't created, because a volume that isn't
  mounted would otherwise look like a Session that was never written to.

  ## What is in a file

  JSON Lines, one line for each entry, to look at with `cat`, `grep` or `jq`:

      jq -c 'select(.type == "call_finished") | [.position, .data.outcome]' s_1.jsonl

  Only `term` is read back, the entry as an Erlang term. The other fields are
  there to be seen. So a file can't be edited or written by hand, and like code it
  must not come from somebody you don't trust. `Shifu.Tape.Jsonl.Format` has the
  details.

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

  ## Snapshots

  A snapshot is a line in the same file. Reading entries passes over it, and
  reading from a position after it doesn't touch what comes before.

  Old snapshots stay in the file. So that they don't outgrow it, a new one is only
  written once the file has grown by the size of the last one. Until then
  `c:Shifu.Tape.save_snapshot/3` answers `:ok` and keeps the one there is. The more
  a Session has in it, the more entries lie between two snapshots.

  The kernel can't use a snapshot any more once a plugin or its options have
  changed. Then it computes the Session from the first entry at every start, until
  the file has grown enough for the next snapshot. That is slower and nothing
  else.

  A damaged snapshot is passed over for the one before.

  ## File names

  A Session has one file, `<id>.jsonl`. In the name, everything but `a-z`, `0-9`,
  `-` and `_` is percent-encoded, so that IDs stay apart where file names ignore
  case. An ID whose name gets too long for the file system is an error.
  """

  @behaviour Shifu.Tape

  alias Shifu.Tape.Jsonl.Log

  @impl Shifu.Tape
  def append(session_id, expected, entries, opts),
    do: session_id |> path(opts) |> Log.append(expected, entries)

  @impl Shifu.Tape
  def read(session_id, from, opts), do: session_id |> path(opts) |> Log.read(from)

  @impl Shifu.Tape
  def save_snapshot(session_id, snapshot, opts),
    do: session_id |> path(opts) |> Log.save_snapshot(snapshot)

  @impl Shifu.Tape
  def load_snapshot(session_id, opts), do: session_id |> path(opts) |> Log.load_snapshot()

  @impl Shifu.Tape
  def load_snapshot(session_id, at_most, opts),
    do: session_id |> path(opts) |> Log.load_snapshot(at_most)

  defp path(session_id, opts) do
    name = URI.encode(session_id, &(&1 in ?a..?z or &1 in ?0..?9 or &1 in [?-, ?_]))
    opts |> Keyword.fetch!(:dir) |> Path.join("#{name}.jsonl")
  end
end
