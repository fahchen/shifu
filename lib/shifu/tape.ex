defmodule Shifu.Tape do
  @moduledoc """
  Storage for the entries of a Session, and for a snapshot of it.

  A Tape is a log of facts. Entries are appended in groups, and nothing on it
  is ever changed or removed. Each Session has one, and only the process that
  owns the Session writes to it.

  An adapter implements the callbacks. The functions of this module call it and
  check the positions on both sides, so that an entry without a position never
  gets on a Tape or comes off one.

  ## Rules for an adapter

    * A group is written as a whole or not at all, also when the node goes down
      in the middle.
    * `c:append/4` answers `:ok` only once the group survives a restart, as far
      as this adapter promises that at all.
    * `c:append/4` answers `{:error, :conflict}` and writes nothing if the last
      position is not the expected one. Somebody else is writing then. The check
      and the write are one atomic step.
    * Any other error, a timeout or a crash means that the group may or may not
      have been written. The caller reads the Tape again to find out.
    * Entries and snapshots come back equal to what was written. They hold
      plain data, which includes tuples, atoms and structs.
    * A Session that was never written to has an empty Tape and no snapshot.
  """

  use TypedStructor

  alias Shifu.Entry

  typed_structor do
    field :session_id, String.t(), enforce: true
    field :adapter, module(), enforce: true
    field :opts, keyword(), default: []
  end

  @typedoc "How storage is configured. The options go to every callback."
  @type spec :: module() | {module(), keyword()}

  @typedoc "What the kernel stores as a snapshot. An adapter doesn't look inside."
  @type snapshot :: term()

  @doc "Appends a group after `expected`, the last position or 0 for an empty Tape."
  @callback append(
              session_id :: String.t(),
              expected :: non_neg_integer(),
              entries :: [Entry.t(), ...],
              opts :: keyword()
            ) :: :ok | {:error, :conflict | term()}

  @doc "Reads every entry from position `from` on, in order."
  @callback read(session_id :: String.t(), from :: Entry.position(), opts :: keyword()) ::
              {:ok, [Entry.t()]} | {:error, term()}

  @doc """
  Keeps a snapshot for `c:load_snapshot/2`, in place of the one before.

  An adapter may keep the one it has and still answer `:ok`, because a snapshot
  only saves time.
  """
  @callback save_snapshot(session_id :: String.t(), snapshot(), opts :: keyword()) ::
              :ok | {:error, term()}

  @doc "Reads the snapshot that was kept, `nil` if there is none."
  @callback load_snapshot(session_id :: String.t(), opts :: keyword()) ::
              {:ok, snapshot() | nil} | {:error, term()}

  @doc "The Tape of a Session."
  @spec new(String.t(), spec()) :: t()
  def new(session_id, {adapter, opts}) when is_binary(session_id) and is_atom(adapter),
    do: %__MODULE__{session_id: session_id, adapter: adapter, opts: opts}

  def new(session_id, adapter), do: new(session_id, {adapter, []})

  @doc """
  Appends a group after the position `expected`.

  Raises if the entries don't carry the positions that follow it.
  """
  @spec append(t(), non_neg_integer(), [Entry.t(), ...]) :: :ok | {:error, :conflict | term()}
  def append(%__MODULE__{} = tape, expected, [_first | _rest] = entries) do
    case misplaced(entries, expected + 1) do
      nil ->
        tape.adapter.append(tape.session_id, expected, entries, tape.opts)

      position ->
        raise ArgumentError,
              "entries to append after position #{expected} have none at position #{position}"
    end
  end

  @doc """
  Reads every entry from position `from` on.

  A missing or repeated position is an error, not something to skip.
  """
  @spec read(t(), Entry.position()) :: {:ok, [Entry.t()]} | {:error, {:corrupt, term()} | term()}
  def read(%__MODULE__{} = tape, from \\ 1) when is_integer(from) and from > 0 do
    with {:ok, entries} <- tape.adapter.read(tape.session_id, from, tape.opts) do
      case misplaced(entries, from) do
        nil -> {:ok, entries}
        position -> {:error, {:corrupt, position}}
      end
    end
  end

  @doc "Keeps a snapshot, unless the adapter still has one that is good enough."
  @spec save_snapshot(t(), snapshot()) :: :ok | {:error, term()}
  def save_snapshot(%__MODULE__{} = tape, snapshot),
    do: tape.adapter.save_snapshot(tape.session_id, snapshot, tape.opts)

  @doc "Reads the snapshot that was kept, `nil` if there is none."
  @spec load_snapshot(t()) :: {:ok, snapshot() | nil} | {:error, term()}
  def load_snapshot(%__MODULE__{} = tape),
    do: tape.adapter.load_snapshot(tape.session_id, tape.opts)

  # The first position that should be there and isn't.
  defp misplaced(entries, from) do
    entries
    |> Enum.with_index(from)
    |> Enum.find_value(fn {entry, position} ->
      if entry.position != position or entry.written_at == nil, do: position
    end)
  end
end
