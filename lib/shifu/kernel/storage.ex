defmodule Shifu.Kernel.Storage do
  @moduledoc """
  What the kernel does with a Tape.

  An adapter that crashes or runs into a timeout is the same as one that answers
  with an error: whether something was written is unknown. The log has the stacktrace,
  because the error alone doesn't say where the adapter broke.
  """

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Snapshot
  alias Shifu.Kernel.State
  alias Shifu.Tape

  @doc """
  Reads what the state of a line is computed from: where to start, and the steps after
  that. The line is that of `initial`, and it ends at `to`, or at its last entry.

  A snapshot only saves time. It is used if it was made with this configuration, the
  Tape has all of it, and it is on the path. The first one asked for is the latest
  that covers no more than `to`. If that isn't on the path, the next one is at or
  before the last position that its path and the wanted one have in common, see
  `from_snapshot/6`. Without any the Tape is read from the start.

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

    case from_snapshot(tape, open, further, branch, to, to) do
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

  # A snapshot that is on the path, with what `open` makes of it, its Session, the
  # entries after it and the lines as of the last of them. `{:none, reason}` without
  # one, `{:error, reason}` if the entries can't be read. It is looked for at or before
  # the position `before`, `nil` for anywhere. At 0 there is none to ask for.
  #
  # Reading from the last entry a snapshot covers also shows that it is there.
  #
  # One that isn't on the path is followed by one at or before where its path and the
  # wanted one part: everything between is off the path too. So there are no more tries
  # than rewinds in between, however many snapshots there are. A later one whose line
  # hadn't moved since then would count as well, and is passed over: that only means
  # an earlier start.
  defp from_snapshot(_tape, _open, _further, _branch, _to, 0), do: {:none, nil}

  defp from_snapshot(tape, open, further, branch, to, before) do
    with {:ok, snapshot} when snapshot != nil <- latest(tape, before),
         {:ok, opened, session, earlier} <- open.(snapshot),
         _told = further.(),
         {:ok, [_last | entries]} <- read(tape, session.position, further) do
      {entries, lines} = Lines.fill(earlier, entries)
      tip = to || Lines.tip(lines, branch)
      own = Lines.tip(earlier, session.branch)

      if Lines.last_on_path(lines, tip, session.position) == own do
        {:ok, opened, session, entries, lines}
      else
        common = Lines.common(Lines.path(lines, own), Lines.path(lines, tip))
        from_snapshot(tape, open, further, branch, to, common)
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
    with {:error, reason} <- guard(tape, fn -> Tape.load_snapshot(tape, before) end),
         do: {:none, reason}
  end

  @doc """
  What a rewind that the call `call_id` of a line asks for needs to know of its
  inputs, without the texts that rewinds have left: the position of the last one,
  `nil` if there is none, and whether one has come that whoever asked for the call
  hasn't seen.

  That is one after the request of the call, or, if the call comes from the answer
  of another one, such as of a model, after the request of that one.
  """
  @spec inputs(Tape.t(), Entry.branch(), Entry.call_id(), (-> term())) ::
          {:ok, Entry.position() | nil, boolean()} | {:error, term()}
  def inputs(%Tape{} = tape, branch, call_id, further) do
    with {:ok, entries} <- read(tape, 1, further) do
      {entries, lines} = Lines.fill(%Lines{}, entries)
      path = for %Entry{} = entry <- steps(lines, Lines.tip(lines, branch), entries), do: entry

      inputs =
        for %{type: :input_received, data: data} = entry <- path,
            not ModelRewind.input?(data.input_id),
            do: entry

      last = List.last(inputs)
      new? = last != nil and last.number > asked_at(path, call_id)
      {:ok, last && last.position, new?}
    end
  end

  # A source of `{number, index}` names the outcome that asked for the call.
  defp asked_at(path, call_id) do
    with %{data: %{source: {answer, _index}}} <- Enum.find(path, &(&1.number == call_id)),
         %{type: :call_finished, data: data} <- Enum.find(path, &(&1.number == answer)) do
      data.call_id
    else
      _not_from_an_answer -> call_id
    end
  end

  @doc """
  The list of plugins on the path of a line, `nil` if there is none there, or the line
  isn't opened. And the last position of the Tape.
  """
  @spec configured(Tape.t(), (-> term()), Entry.branch()) ::
          {:ok, PluginList.t() | nil, Entry.position() | 0} | {:error, term()}
  def configured(%Tape{} = tape, further, branch \\ nil) do
    open = fn snapshot ->
      with {:ok, session, lines} <- Snapshot.peek(snapshot, tape.session_id),
           do: {:ok, session.configured, session, lines}
    end

    case from_snapshot(tape, open, further, branch, nil, nil) do
      {:ok, list, session, entries, lines} ->
        {:ok, list_of(lines, branch, entries, list), session.position + length(entries)}

      {:error, reason} ->
        {:error, reason}

      # `load/4` says so when it comes to it.
      {:none, _reason} ->
        with {:ok, entries} <- read(tape, 1, further) do
          {entries, lines} = Lines.fill(%Lines{}, entries)
          {:ok, list_of(lines, branch, entries, nil), length(entries)}
        end
    end
  end

  defp list_of(%Lines{tips: tips}, branch, _entries, _list)
       when branch != nil and not is_map_key(tips, branch),
       do: nil

  defp list_of(lines, branch, entries, list),
    do: lines |> steps(Lines.tip(lines, branch), entries) |> last_list(list)

  defp last_list(steps, list) do
    Enum.reduce(steps, list, fn
      %Entry{type: :configured, data: data}, _earlier -> Map.delete(data, :meta)
      _other, list -> list
    end)
  end

  @doc "Writes the group of a draft."
  @spec append(Tape.t(), Entry.position() | 0, [Entry.t(), ...]) :: :ok | {:error, term()}
  def append(%Tape{} = tape, expected, entries),
    do: guard(tape, fn -> Tape.append(tape, expected, entries) end)

  @doc "Reads the Tape, in parts if the adapter can. `further` is called before each but the first."
  @spec read(Tape.t(), Entry.position(), (-> term())) :: {:ok, [Entry.t()]} | {:error, term()}
  def read(%Tape{} = tape, from, further \\ &nothing/0), do: parts(tape, from, further, [])

  defp parts(tape, from, further, read) do
    case guard(tape, fn -> Tape.read_part(tape, from) end) do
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
      {:ok, snapshot} -> guard(tape, fn -> Tape.save_snapshot(tape, snapshot) end)
      :error -> :ok
    end
  end

  defp guard(tape, fun) do
    fun.()
  catch
    # Without the arguments of a call: they are what is written.
    kind, reason ->
      trace = Crash.without_args(__STACKTRACE__)
      text = Crash.text(kind, reason, trace) <> "\n" <> Exception.format_stacktrace(trace)
      Logger.error("the storage of #{tape.session_id} broke: #{text}")
      {:error, {kind, Crash.without_args(reason)}}
  end
end
