defmodule Shifu.Kernel.Storage do
  @moduledoc """
  What the kernel does with a Tape. A line writes in its own process, and has a task read.

  An adapter that crashes is the same as one that answers with an error, such as that it
  took too long: whether something was written is unknown. The log has the stacktrace,
  because the error alone doesn't say where the adapter broke.

  An adapter gives back the entries line by line. The kernel goes through all of them in
  one order, see `Shifu.Kernel.Lines`.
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

  @main Lines.main()

  @doc """
  Reads what the state of a line is computed from: where to start, the steps after
  that, and the last number of the line. The line is that of `initial`, and the steps go
  to `to`, or to its last entry.

  A snapshot only saves time. It is used if it was made with this configuration, the
  Tape has the last entry it covers, and it is on the path, see `from_snapshot/5`.
  Without any the Tape is read from the start.
  """
  @spec load(Tape.t(), State.t(), Entry.from() | nil) ::
          {:ok, State.t(), [State.step()], non_neg_integer()} | {:error, term()}
  def load(%Tape{} = tape, %State{session: %{line: line}} = initial, to \\ nil) do
    open = fn snapshot ->
      with {:ok, state} <- Snapshot.unpack(initial, snapshot), do: {:ok, state, state.lines}
    end

    case from_snapshot(tape, open, line, to, at_most(line, to)) do
      {:ok, state, steps, lines} ->
        {:ok, state, steps, Lines.last(lines, line)}

      {:none, reason} ->
        if reason, do: warn_unusable(tape, reason)
        from_start(tape, initial, to)

      error ->
        error
    end
  end

  defp from_start(tape, %{session: %{line: line}} = initial, to) do
    with {:ok, entries, lines} <- read_on(tape, %Lines{}, %{}) do
      steps = steps(lines, to || Lines.tip(lines, line), entries)
      {:ok, initial, steps, Lines.last(lines, line)}
    end
  end

  defp warn_unusable(tape, reason),
    do: Logger.warning("shifu can't use the snapshot of #{tape.session_id}: #{inspect(reason)}")

  # Up to which number of the main line the first snapshot to look at may go. A fork has
  # nothing of the main line after the call that it is from.
  defp at_most(@main, nil), do: nil
  defp at_most(_line, {@main, number}), do: number
  defp at_most(@main, {fork, _number}), do: Lines.opened_at(fork)
  defp at_most(fork, _to), do: Lines.opened_at(fork)

  # Marks the entries that are not on the path which ends at `tip`.
  defp steps(lines, tip, entries) do
    path = lines |> Lines.path(tip) |> Enum.group_by(&elem(&1, 0))

    Enum.map(entries, fn entry ->
      if path |> Map.get(entry.line, []) |> Lines.in_path?(Entry.position(entry)),
        do: entry,
        else: {:off, entry}
    end)
  end

  # The steps after a snapshot that is on the path, with what `open` makes of it, and the
  # lines as of the last of them. `{:none, reason}` without one, `{:error, reason}` if the
  # entries can't be read. It is looked for at or before the number `at_most` of the main
  # line, `nil` for anywhere. At 0 there is none to ask for.
  defp from_snapshot(_tape, _open, _line, _to, 0), do: {:none, nil}

  defp from_snapshot(tape, open, line, to, at_most) do
    with {:ok, snapshot} when snapshot != nil <- latest(tape, at_most),
         {:ok, opened, earlier} <- open.(snapshot),
         {:ok, entries, lines} <- read_from(tape, earlier) do
      tip = to || Lines.tip(lines, line)

      case fits(Lines.path(lines, tip), earlier, line) do
        :ok -> {:ok, opened, steps(lines, tip, entries), lines}
        {:not_after, number} -> from_snapshot(tape, open, line, to, number)
      end
    else
      {:ok, nil} -> {:none, nil}
      :error -> {:none, nil}
      :gone -> {:none, nil}
      other -> other
    end
  end

  # Reading from the last entry a snapshot covers also shows that it is there.
  defp read_from(tape, %{last: last} = earlier) do
    with {:ok, lines} <- lines(tape, Map.update!(last, @main, &(&1 - 1))) do
      case lines do
        %{@main => [_last | later]} -> merge(earlier, %{lines | @main => later})
        _not_there -> :gone
      end
    end
  end

  # What the main line had applied up to a snapshot has to be on the path, and nothing
  # that is on the path after that may have been passed over. If it isn't, the next one
  # to look at has to be from before that: everything between doesn't fit either. So there
  # are no more tries than rewinds in between, however many snapshots there are.
  defp fits(path, earlier, line) do
    {@main, number} = tip = Lines.tip(earlier, @main)
    own = Lines.path(earlier, tip)

    case Enum.drop_while(path, &(not Lines.in_path?([&1], tip))) do
      [] ->
        {:not_after, Lines.common(own, path, @main)}

      [_with_the_tip | later] ->
        # Of a fork itself all counts, also what it has left, and a snapshot has none of it.
        later = if line == @main, do: later, else: [{line, 1, 1} | later]

        known =
          for {of, first, _last} <- later,
              first <= Lines.last(earlier, of),
              do: min(Lines.opened_at(of), number - 1)

        if known == [], do: :ok, else: {:not_after, Enum.min(known)}
    end
  end

  # Without the snapshot the Tape can still be read from the start.
  defp latest(tape, at_most) do
    with {:error, reason} <- guard(tape, fn -> Tape.load_snapshot(tape, @main, at_most) end),
         do: {:none, reason}
  end

  @doc """
  What a rewind that a call of a line asks for needs to know of its inputs, without the
  texts that rewinds have left: the position of the last one, `nil` if there is none, and
  whether one has come that whoever asked for the call hasn't seen.

  That is one after the request of the call, or, if the call comes from the answer
  of another one, such as of a model, after the request of that one.
  """
  @spec inputs(Tape.t(), Entry.call_id()) ::
          {:ok, Entry.position() | nil, boolean()} | {:error, term()}
  def inputs(%Tape{} = tape, {line, _number} = call_id) do
    with {:ok, entries, lines} <- read_on(tape, %Lines{}, %{}) do
      path =
        for %Entry{} = entry <- steps(lines, Lines.tip(lines, line), entries), do: entry

      asked_at = asked_at(path, call_id)
      {before, later} = Enum.split_while(path, &(Entry.position(&1) != asked_at))
      new = last_input(later)
      {:ok, new || last_input(before), new != nil}
    end
  end

  defp last_input(entries) do
    with %Entry{} = last <- entries |> Enum.filter(&ModelRewind.from_outside?/1) |> List.last(),
         do: Entry.position(last)
  end

  # A source of `{position, index}` names the outcome that asked for the call.
  defp asked_at(path, call_id) do
    with %{data: %{source: {answer, _index}}} <- find(path, call_id),
         %{type: :call_finished, data: data} <- find(path, answer) do
      data.call_id
    else
      _not_from_an_answer -> call_id
    end
  end

  defp find(path, position), do: Enum.find(path, &(Entry.position(&1) == position))

  @doc """
  The list of plugins on the path of a line, `nil` if there is none there, or the line
  isn't opened. And whether the Tape is empty.
  """
  @spec plugin_list(Tape.t(), Entry.line()) ::
          {:ok, PluginList.t() | nil, empty? :: boolean()} | {:error, term()}
  def plugin_list(%Tape{} = tape, line) do
    open = fn snapshot ->
      with {:ok, session, lines} <- Snapshot.peek(snapshot, tape.session_id),
           do: {:ok, session.configured, lines}
    end

    case from_snapshot(tape, open, line, nil, at_most(line, nil)) do
      {:ok, list, steps, lines} ->
        {:ok, list_of(lines, line, steps, list), false}

      # `load/3` says so when it comes to it.
      {:none, _reason} ->
        with {:ok, entries, lines} <- read_on(tape, %Lines{}, %{}) do
          steps = steps(lines, Lines.tip(lines, line), entries)
          {:ok, list_of(lines, line, steps, nil), entries == []}
        end

      error ->
        error
    end
  end

  defp list_of(%Lines{last: last}, line, _steps, _list)
       when line != @main and not is_map_key(last, line),
       do: nil

  defp list_of(_lines, _line, steps, list) do
    Enum.reduce(steps, list, fn
      %Entry{type: :plugins_changed, data: data}, _earlier -> Map.delete(data, :meta)
      _other, list -> list
    end)
  end

  @doc """
  What a rewind to a position, or a fork from there, needs to know of the line of `initial`
  there: the ID of the open Run, which calls are, and the list of plugins.
  """
  @spec target(Tape.t(), State.t(), Entry.from()) :: {:ok, map()} | {:error, term()}
  def target(%Tape{} = tape, %State{} = initial, from) do
    with {:ok, state, steps, _last} <- load(tape, initial, from) do
      %{session: session} = Enum.reduce(steps, state, &State.record(&2, &1))
      calls = for {id, %{outcome: nil}} <- session.calls, do: id
      list = session.configured

      {:ok,
       %{from: from, run: session.run && session.run.id, calls: Enum.sort(calls), list: list}}
    end
  end

  @doc """
  How a call is that has any line: `:running`, also if it has yet to start, or its outcome.
  `:none` if there is no such call.

  One that was cut off may have no entry for that, so this goes through the whole Tape.
  """
  @spec call_state(Tape.t(), State.t(), Entry.call_id()) ::
          {:ok, :running | {Entry.outcome(), term()} | :none} | {:error, term()}
  def call_state(%Tape{} = tape, %State{} = initial, {line, _number} = id) do
    initial = put_in(initial.session.line, line)

    with {:ok, state, steps, _last} <- from_start(tape, initial, nil),
         do: {:ok, Enum.reduce(steps, {:none, state}, &follow(&1, &2, id)) |> elem(0)}
  end

  defp follow({:off, entry} = step, {found, state}, id),
    do: {found(entry, nil, found, id), State.record(state, step)}

  defp follow(entry, {found, state}, id) do
    session = State.record_in_session(state, entry)
    {found(entry, session.calls[id], found, id), State.record(state, entry)}
  end

  defp found(%{type: :call_finished, data: %{call_id: id} = data}, _call, _found, id),
    do: {data.outcome, data.value}

  defp found(%{type: :call_requested} = entry, _call, found, id),
    do: if(Entry.position(entry) == id, do: :running, else: found)

  defp found(entry, %{outcome: outcome, lost_at: at}, :running, _id) when at != nil,
    do:
      if(Entry.position(entry) == at,
        do: {outcome, if(outcome == :unknown, do: :lost)},
        else: :running
      )

  defp found(_entry, _call, found, _id), do: found

  @doc "What a line has after the entries in `last`."
  @spec after_last(Tape.t(), Entry.line(), Tape.seen()) :: {:ok, [Entry.t()]} | {:error, term()}
  def after_last(%Tape{} = tape, line, last) do
    with {:ok, lines} <- lines(tape, last), do: {:ok, Map.get(lines, line, [])}
  end

  @doc "Writes a group."
  @spec append(Tape.t(), Entry.line(), non_neg_integer(), [Entry.t(), ...]) ::
          :ok | {:error, term()}
  def append(%Tape{} = tape, line, expected, entries),
    do: guard(tape, fn -> Tape.append(tape, line, expected, entries) end)

  @doc "Reads the entries that aren't in `seen`, see `Shifu.Kernel.Lines.merge/2` for their order."
  @spec read(Tape.t(), Tape.seen()) :: {:ok, [Entry.t()]} | {:error, term()}
  def read(%Tape{} = tape, seen) do
    with {:ok, lines} <- lines(tape, seen), do: Lines.merge(%Lines{last: seen}, lines)
  end

  # The entries after those in `seen`, which `earlier` has.
  defp read_on(tape, earlier, seen) do
    with {:ok, lines} <- lines(tape, seen), do: merge(earlier, lines)
  end

  defp merge(earlier, lines) do
    with {:ok, entries} <- Lines.merge(earlier, lines),
         do: {:ok, entries, Lines.add_all(earlier, entries)}
  end

  defp lines(tape, seen), do: guard(tape, fn -> Tape.read(tape, seen) end)

  @doc "Stores a snapshot, unless the state isn't fit for one."
  @spec save_snapshot(Tape.t(), State.t()) :: :ok | {:error, term()}
  def save_snapshot(%Tape{} = tape, %State{} = state) do
    case Snapshot.pack(state) do
      {:ok, snapshot} -> guard(tape, fn -> Tape.save_snapshot(tape, @main, snapshot) end)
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
