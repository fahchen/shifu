defmodule Shifu.Kernel.Storage do
  @moduledoc """
  What the kernel does with a Tape.

  An adapter that crashes or runs into a timeout is the same as one that answers
  with an error: whether something was written is unknown.
  """

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Snapshot
  alias Shifu.Kernel.State
  alias Shifu.Tape

  @doc """
  Reads what the state of a line is computed from: where to start, and the steps after
  that. The line is that of `initial`, and it ends at `to`, or at its last entry.

  A snapshot only saves time. It is used if it was made with this configuration, the
  Tape has all of it, and it is on the path. If the latest one isn't on the path, an
  earlier one is looked for. Without any the Tape is read from the start.

  `further` is called before each call of the adapter but the first, see `read/3`.
  """
  @spec load(Tape.t(), State.t(), (-> term()), Entry.position() | 0 | nil) ::
          {:ok, State.t(), [State.step()]} | {:error, term()}
  def load(%Tape{} = tape, %State{} = initial, further \\ &nothing/0, to \\ nil) do
    open = fn snapshot ->
      with {:ok, state} <- Snapshot.unpack(initial, snapshot),
           do: {:ok, state, state.session, state.lines}
    end

    branch = initial.session.branch

    case from_snapshot(tape, open, further, branch, to) do
      {:ok, state, _session, entries, lines} ->
        state = put_in(state.session.branch, branch)
        {:ok, state, steps(lines, to || Lines.tip(lines, branch), entries)}

      other ->
        warn_unusable(tape, other)
        from_start(tape, initial, further, to)
    end
  end

  defp from_start(tape, initial, further, to) do
    with {:ok, entries} <- read(tape, 1, further) do
      {entries, lines} = Lines.fill(%Lines{}, entries)
      tip = to || Lines.tip(lines, initial.session.branch)
      {:ok, initial, steps(lines, tip, entries)}
    end
  end

  defp warn_unusable(tape, {_kind, reason}) when reason != nil,
    do: Logger.warning("shifu can't use the snapshot of #{tape.session_id}: #{inspect(reason)}")

  defp warn_unusable(_tape, _none), do: :ok

  # Marks the entries that are not on the path which ends at `tip`.
  defp steps(lines, tip, entries), do: mark(entries, Lines.path(lines, tip))

  defp mark([], _path), do: []

  defp mark([%{position: at} | _rest] = entries, [{_first, last} | later]) when at > last,
    do: mark(entries, later)

  defp mark([%{position: at} = entry | rest], [{first, _last} | _later] = path) when at >= first,
    do: [entry | mark(rest, path)]

  defp mark([entry | rest], path), do: [{:off, entry} | mark(rest, path)]

  # The latest snapshot that is on the path, with what `open` makes of it, its Session,
  # the entries after it and the lines as of the last of them. `{:none, reason}` without
  # one, `{:error, reason}` if the entries can't be read.
  #
  # Reading from the last entry a snapshot covers also shows that it is there.
  defp from_snapshot(tape, open, further, branch, to, before \\ nil) do
    with {:ok, snapshot} when snapshot != nil <- latest(tape, before),
         {:ok, opened, session, earlier} <- open.(snapshot),
         _told = further.(),
         {:ok, [_last | entries]} <- read(tape, session.position, further) do
      {entries, lines} = Lines.fill(earlier, entries)
      tip = to || Lines.tip(lines, branch)
      %{position: position} = session

      cond do
        Lines.last_on_path(lines, tip, position) == Lines.tip(earlier, session.branch) ->
          {:ok, opened, session, entries, lines}

        position > 1 ->
          from_snapshot(tape, open, further, branch, to, position - 1)

        true ->
          {:none, nil}
      end
    else
      {:ok, nil} -> {:none, nil}
      {:ok, []} -> {:none, nil}
      :error -> {:none, nil}
      {:none, reason} -> {:none, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # Without the snapshot the Tape can still be read from the start.
  defp latest(tape, before) do
    with {:error, reason} <- guard(fn -> Tape.load_snapshot(tape, before) end),
         do: {:none, reason}
  end

  @doc """
  The list of plugins on the path of the main line, which ends at `to` or at its last
  entry, `nil` if there is none there. And the last position of the Tape.
  """
  @spec configured(Tape.t(), (-> term()), Entry.position() | 0 | nil) ::
          {:ok, PluginList.t() | nil, Entry.position() | 0} | {:error, term()}
  def configured(%Tape{} = tape, further, to \\ nil) do
    open = fn snapshot ->
      with {:ok, session, lines} <- Snapshot.peek(snapshot, tape.session_id),
           do: {:ok, session.configured, session, lines}
    end

    case from_snapshot(tape, open, further, nil, to) do
      {:ok, list, session, entries, lines} ->
        steps = steps(lines, to || Lines.tip(lines, nil), entries)
        {:ok, last_list(steps, list), session.position + length(entries)}

      {:error, reason} ->
        {:error, reason}

      # `load/4` says so when it comes to it.
      {:none, _reason} ->
        with {:ok, entries} <- read(tape, 1, further) do
          {entries, lines} = Lines.fill(%Lines{}, entries)
          steps = steps(lines, to || Lines.tip(lines, nil), entries)
          {:ok, last_list(steps, nil), length(entries)}
        end
    end
  end

  defp last_list(steps, list) do
    Enum.reduce(steps, list, fn
      %Entry{type: :configured, data: data}, _earlier -> Map.delete(data, :meta)
      _other, list -> list
    end)
  end

  @doc "Writes the group of a draft."
  @spec append(Tape.t(), Entry.position() | 0, [Entry.t(), ...]) :: :ok | {:error, term()}
  def append(%Tape{} = tape, expected, entries),
    do: guard(fn -> Tape.append(tape, expected, entries) end)

  @doc "Reads the Tape, in parts if the adapter can. `further` is called before each but the first."
  @spec read(Tape.t(), Entry.position(), (-> term())) :: {:ok, [Entry.t()]} | {:error, term()}
  def read(%Tape{} = tape, from, further \\ &nothing/0), do: parts(tape, from, further, [])

  defp parts(tape, from, further, read) do
    case guard(fn -> Tape.read_part(tape, from) end) do
      {:ok, entries, :more} ->
        further.()
        parts(tape, from + length(entries), further, [entries | read])

      {:ok, entries, :done} ->
        {:ok, [entries | read] |> Enum.reverse() |> Enum.concat()}

      error ->
        error
    end
  end

  defp nothing, do: :ok

  @doc "Stores a snapshot, unless the state isn't fit for one."
  @spec save_snapshot(Tape.t(), State.t()) :: :ok | {:error, term()}
  def save_snapshot(%Tape{} = tape, %State{} = state) do
    case Snapshot.pack(state) do
      {:ok, snapshot} -> guard(fn -> Tape.save_snapshot(tape, snapshot) end)
      :error -> :ok
    end
  end

  defp guard(fun) do
    fun.()
  catch
    # Not with the arguments of a call that got no answer: they are what is written.
    kind, reason -> {:error, {kind, Crash.without_args(reason)}}
  end
end
