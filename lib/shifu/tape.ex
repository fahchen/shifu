defmodule Shifu.Tape do
  @moduledoc """
  Storage for the entries of a Session, and for a snapshot of it.

  A Tape is a log of facts. Entries are appended in groups, and nothing on it
  is ever changed or removed. Each Session has one, and only the process that
  owns the Session writes to it.

  An adapter implements the callbacks. The functions of this module call it and
  check the positions and versions on both sides, so that an entry without a
  position, or in a format nobody can read, never gets on a Tape or comes off one.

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
      plain data, which includes tuples, atoms and structs. That includes `branch`
      of an entry. An adapter written before there was one may leave it out, and an
      entry without it is on the main line.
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

  @typedoc """
  What the kernel stores as a snapshot, a map with the `:position` of the last entry it
  covers. An adapter looks at no more than that.
  """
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

  @doc """
  Reads a part of what `c:read/3` would: some entries from position `from` on, in
  order, and whether there are more after them. A part with `:more` can't be empty.

  Optional, for a Tape that may take longer to read in one go than the time limit of a
  Session allows, see the `:storage_timeout` option of `Shifu.start_session/1`. Each
  part has that long.
  """
  @callback read_part(session_id :: String.t(), from :: Entry.position(), opts :: keyword()) ::
              {:ok, [Entry.t()], :more | :done} | {:error, term()}

  @doc """
  Reads the latest snapshot that covers no more than the position `at_most`, `nil` if
  there is none.

  Optional. A rewind goes back to an earlier position, and an adapter that keeps
  several snapshots doesn't need to read the whole Tape for that. Without it only the
  one of `c:load_snapshot/2` is looked at.
  """
  @callback load_snapshot(
              session_id :: String.t(),
              at_most :: Entry.position(),
              opts :: keyword()
            ) ::
              {:ok, snapshot() | nil} | {:error, term()}

  @optional_callbacks read_part: 3, load_snapshot: 3

  @doc "The Tape of a Session."
  @spec new(String.t(), spec()) :: t()
  def new(session_id, {adapter, opts}) when is_binary(session_id) and is_atom(adapter),
    do: %__MODULE__{session_id: session_id, adapter: adapter, opts: opts}

  def new(session_id, adapter), do: new(session_id, {adapter, []})

  @doc """
  Appends a group after the position `expected`.

  Raises if the entries don't carry the positions that follow it, or if one has a
  version that couldn't be read back.
  """
  @spec append(t(), non_neg_integer(), [Entry.t(), ...]) :: :ok | {:error, :conflict | term()}
  def append(%__MODULE__{} = tape, expected, [_first | _rest] = entries) do
    position = misplaced(entries, expected + 1)

    if position do
      raise ArgumentError,
            "entries to append after position #{expected} have none at position #{position}"
    end

    unknown = unknown_version(entries)

    if unknown do
      raise ArgumentError,
            "the entry to append at position #{unknown.position} has the unknown version " <>
              inspect(unknown.version)
    end

    # A number is not on the Tape: it follows from what is there.
    entries = Enum.map(entries, &%{&1 | number: nil})
    tape.adapter.append(tape.session_id, expected, entries, tape.opts)
  end

  @doc """
  Reads every entry from position `from` on.

  A missing or repeated position is an error, not something to skip. So is an entry
  with a version this Shifu doesn't know: a newer one may have written it, and nothing
  converts it. See `Shifu.Entry.known_version?/1`.
  """
  @spec read(t(), Entry.position()) ::
          {:ok, [Entry.t()]}
          | {:error,
             {:corrupt, term()}
             | {:unknown_version, Entry.position(), version :: term()}
             | term()}
  def read(%__MODULE__{} = tape, from \\ 1) when is_integer(from) and from > 0 do
    with {:ok, entries} <- tape.adapter.read(tape.session_id, from, tape.opts),
         :ok <- readable(entries, from),
         do: {:ok, Enum.map(entries, &complete/1)}
  end

  @doc """
  Reads some of the entries from position `from` on, checked as `read/2` does.

  With an adapter that has no `c:read_part/3` that is all of them.
  """
  @spec read_part(t(), Entry.position()) ::
          {:ok, [Entry.t()], :more | :done} | {:error, term()}
  def read_part(%__MODULE__{} = tape, from) when is_integer(from) and from > 0 do
    if optional?(tape, :read_part) do
      with {:ok, entries, more} <- tape.adapter.read_part(tape.session_id, from, tape.opts),
           :ok <- not_empty(entries, more, from),
           :ok <- readable(entries, from),
           do: {:ok, Enum.map(entries, &complete/1), more}
    else
      with {:ok, entries} <- read(tape, from), do: {:ok, entries, :done}
    end
  end

  defp optional?(tape, callback),
    do: Code.ensure_loaded?(tape.adapter) and function_exported?(tape.adapter, callback, 3)

  # An adapter may give back entries as they were before they had these fields.
  defp complete(entry), do: entry |> Map.put_new(:branch, nil) |> Map.put(:number, nil)

  # It would be asked for the same again and again.
  defp not_empty([], :more, from), do: {:error, {:empty_part, from}}
  defp not_empty(_entries, _more, _from), do: :ok

  defp readable(entries, from) do
    position = misplaced(entries, from)
    unknown = unknown_version(entries)

    cond do
      position -> {:error, {:corrupt, position}}
      unknown -> {:error, {:unknown_version, unknown.position, unknown.version}}
      true -> :ok
    end
  end

  @doc "Keeps a snapshot, unless the adapter still has one that is good enough."
  @spec save_snapshot(t(), snapshot()) :: :ok | {:error, term()}
  def save_snapshot(%__MODULE__{} = tape, snapshot),
    do: tape.adapter.save_snapshot(tape.session_id, snapshot, tape.opts)

  @doc """
  Reads the snapshot that was kept, `nil` if there is none. With `at_most`, one that
  covers no more than that position.
  """
  @spec load_snapshot(t(), Entry.position() | nil) :: {:ok, snapshot() | nil} | {:error, term()}
  def load_snapshot(%__MODULE__{} = tape, at_most \\ nil) do
    cond do
      at_most == nil ->
        tape.adapter.load_snapshot(tape.session_id, tape.opts)

      optional?(tape, :load_snapshot) ->
        tape.adapter.load_snapshot(tape.session_id, at_most, tape.opts)

      true ->
        with {:ok, snapshot} <- load_snapshot(tape),
             do: {:ok, if(covers_at_most?(snapshot, at_most), do: snapshot)}
    end
  end

  defp covers_at_most?(%{position: position}, at_most), do: position <= at_most
  defp covers_at_most?(_none, _at_most), do: false

  # The first position that should be there and isn't.
  defp misplaced(entries, from) do
    entries
    |> Enum.with_index(from)
    |> Enum.find_value(fn {entry, position} ->
      if entry.position != position or entry.written_at == nil, do: position
    end)
  end

  defp unknown_version(entries), do: Enum.find(entries, &(not Entry.known_version?(&1)))
end
