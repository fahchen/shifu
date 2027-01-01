defmodule Shifu.Tape do
  @moduledoc """
  Storage for the entries of a Session, and for snapshots of it.

  A Tape is a log of facts. Entries are appended in groups, and nothing on it
  is ever changed or removed. Each Session has one, with one or several lines: the
  main one, `"main"`, and one for each fork. A line counts its own entries from 1.

  An adapter implements the callbacks. The functions of this module call it and
  check the lines, numbers and versions on both sides, so that an entry that is out of
  place, or in a format nobody can read, never gets on a Tape or comes off one.

  ## Rules for an adapter

    * A group is written as a whole or not at all, also when the node goes down
      in the middle.
    * `c:append/5` answers `:ok` only once the group survives a restart, as far
      as this adapter promises that at all.
    * `c:append/5` answers `{:error, :conflict}` and writes nothing if the last
      number of the line is not the expected one. Somebody else is writing then. The
      check and the write are one atomic step.
    * Several lines of one Session may be appended to at the same time. For a database,
      the Session, the line and the number together are the primary key.
    * `c:read/3` may be called while lines are appended to. It gives whole groups only.
      What it gives of two lines needn't be of one moment.
    * No callback may take forever: a line waits while it writes, and answers neither a stop
      nor a question for its status. An adapter ends what
      takes too long by itself, and answers `{:error, :timeout}`. Those that come with
      Shifu have the option `:timeout` for that. The kernel looks at an option of this
      name, too, 5_000 milliseconds without one: after a failure, storage that is quiet
      for longer than that counts as working again.
    * Any other error, a timeout or a crash means that the group may or may not
      have been written. The caller reads the Tape again to find out.
    * Entries and snapshots come back equal to what was written. They hold
      plain data, which includes tuples, atoms and structs.
    * A Session that was never written to has an empty Tape and no snapshot.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Rules

  typed_structor do
    field :session_id, String.t(), enforce: true
    field :adapter, module(), enforce: true
    field :opts, keyword(), default: []
  end

  @typedoc "How storage is configured. The options go to every callback."
  @type spec :: module() | {module(), keyword()}

  @typedoc "Up to which number of each line the entries are known. The others are not."
  @type seen :: %{optional(Entry.line()) => non_neg_integer()}

  @typedoc """
  What the kernel stores as a snapshot, a map with the `:number` of the last entry of the
  line that it covers. An adapter looks at no more than that.
  """
  @type snapshot :: term()

  @doc "Appends a group to a line after `expected`, its last number or 0 if it has none."
  @callback append(
              session_id :: String.t(),
              line :: Entry.line(),
              expected :: non_neg_integer(),
              entries :: [Entry.t(), ...],
              opts :: keyword()
            ) :: :ok | {:error, :conflict | term()}

  @doc """
  Reads the entries of all lines, each in order. Of a line that is in `seen` it reads
  those with a higher number, of any other line all of them. A line without entries to
  read may be left out.
  """
  @callback read(session_id :: String.t(), seen(), opts :: keyword()) ::
              {:ok, %{optional(Entry.line()) => [Entry.t()]}} | {:error, term()}

  @doc """
  Keeps a snapshot of a line for `c:load_snapshot/4`.

  An adapter may keep the ones it has and still answer `:ok`, because a snapshot
  only saves time.
  """
  @callback save_snapshot(
              session_id :: String.t(),
              line :: Entry.line(),
              snapshot(),
              opts :: keyword()
            ) :: :ok | {:error, term()}

  @doc """
  Reads the latest snapshot of a line that covers no more than the number `at_most`, or
  the latest of all if that is `nil`. `nil` if there is none.

  A rewind goes back to an earlier position, which an earlier snapshot helps with. An
  adapter that keeps only one answers `nil` if that isn't early enough.
  """
  @callback load_snapshot(
              session_id :: String.t(),
              line :: Entry.line(),
              at_most :: Entry.line_number() | nil,
              opts :: keyword()
            ) :: {:ok, snapshot() | nil} | {:error, term()}

  @doc "The Tape of a Session."
  @spec new(String.t(), spec()) :: t()
  def new(session_id, {adapter, opts}) when is_binary(session_id) and is_atom(adapter),
    do: %__MODULE__{session_id: session_id, adapter: adapter, opts: opts}

  def new(session_id, adapter), do: new(session_id, {adapter, []})

  @doc """
  Appends a group to a line after the number `expected`.

  Raises if the entries aren't those that follow it, or if one has a version that
  couldn't be read back.
  """
  @spec append(t(), Entry.line(), non_neg_integer(), [Entry.t(), ...]) ::
          :ok | {:error, :conflict | term()}
  def append(%__MODULE__{} = tape, line, expected, [_first | _rest] = entries) do
    number = misplaced(entries, line, expected)

    if number do
      raise ArgumentError,
            "entries to append after #{inspect({line, expected})} have none that is written " <>
              "at #{inspect({line, number})}"
    end

    unknown = unknown_version(entries)

    if unknown do
      raise ArgumentError,
            "the entry to append at #{inspect(Entry.position(unknown))} has the unknown " <>
              "version #{inspect(unknown.version)}"
    end

    tape.adapter.append(tape.session_id, line, expected, entries, tape.opts)
  end

  @doc """
  Reads the entries of all lines, but for those that `seen` says are known.

  A missing or repeated number is an error, not something to skip. So is an entry
  with a version this Shifu doesn't know: a newer one may have written it, and nothing
  converts it. See `Shifu.Entry.known_version?/1`.
  """
  @spec read(t(), seen()) ::
          {:ok, %{optional(Entry.line()) => [Entry.t(), ...]}}
          | {:error,
             {:corrupt, Entry.position()}
             | {:unknown_version, Entry.position(), version :: term()}
             | term()}
  def read(%__MODULE__{} = tape, seen \\ %{}) when is_map(seen) do
    with {:ok, lines} <- tape.adapter.read(tape.session_id, seen, tape.opts),
         lines = Map.reject(lines, fn {_line, entries} -> entries == [] end),
         nil <- Enum.find_value(lines, &unreadable(&1, seen)),
         do: {:ok, lines}
  end

  defp unreadable({line, entries}, seen) do
    number = misplaced(entries, line, Map.get(seen, line, 0))
    unknown = unknown_version(entries)

    cond do
      number -> {:error, {:corrupt, {line, number}}}
      unknown -> {:error, {:unknown_version, Entry.position(unknown), unknown.version}}
      true -> nil
    end
  end

  @doc "Keeps a snapshot of a line, unless the adapter still has one that is good enough."
  @spec save_snapshot(t(), Entry.line(), snapshot()) :: :ok | {:error, term()}
  def save_snapshot(%__MODULE__{} = tape, line, snapshot),
    do: tape.adapter.save_snapshot(tape.session_id, line, snapshot, tape.opts)

  @doc """
  Reads the last snapshot of a line, `nil` if there is none. With `at_most`, one that
  covers no more than that number.
  """
  @spec load_snapshot(t(), Entry.line(), Entry.line_number() | nil) ::
          {:ok, snapshot() | nil} | {:error, term()}
  def load_snapshot(%__MODULE__{} = tape, line, at_most \\ nil),
    do: tape.adapter.load_snapshot(tape.session_id, line, at_most, tape.opts)

  # The first number after `last` that should be there and isn't.
  defp misplaced(entries, line, last) do
    entries
    |> Enum.with_index(last + 1)
    |> Enum.find_value(fn {entry, number} ->
      if entry.line != line or entry.number != number or entry.written_at == nil, do: number
    end)
  end

  # Also with other fields than its type has now.
  defp unknown_version(entries), do: Enum.find(entries, &(not Rules.well_formed?(&1)))
end
