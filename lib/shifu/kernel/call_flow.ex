defmodule Shifu.Kernel.CallFlow do
  @moduledoc """
  What happens to a call between its request and its outcome.

  The rules it follows:

    * A call starts when its turn comes, not when it is written. A stop that has
      arrived by then keeps it from starting.
    * It runs once. If it fails, or nobody knows what became of it, that is its
      outcome. Whether there is another try is up to the plugins.
    * A stop ends its process. A result that was there first is written as it is.
    * A call that opens a branch is run by the branch. A restart doesn't lose it: the
      branch is on the Tape and goes on.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.ToolRunner
  alias Shifu.Session

  # How often a branch that was killed as it started is started again.
  @kills 5

  @doc """
  Takes up the calls that are open after the Tape was read.

  One that a worker on this node still runs goes on. Any other may have been
  running, and nobody can tell what it did. Whatever else an earlier branch left
  behind is ended.
  """
  @spec resume(Runtime.t(), (Runtime.t() -> Runtime.t())) :: Runtime.t()
  def resume(%Runtime{} = runtime, then) do
    ids = open_ids(runtime)
    forks = Enum.filter(ids, &call(runtime, &1).fork)
    :ok = Calls.sweep(runtime.calls, ids, forks)
    # Those it still has, it needn't find again: the list of plugins has changed.
    ids = ids -- Map.keys(runtime.calls.open)

    {runtime, lost} =
      Enum.reduce(ids, {runtime, []}, fn id, {runtime, lost} ->
        case take_back(runtime, id) do
          {:ok, calls} -> {taken_back(%{runtime | calls: calls}, id), lost}
          :lost -> {runtime, [id | lost]}
        end
      end)

    lose(runtime, Enum.reverse(lost), fn
      %{kernel: nil} = runtime -> then.(runtime)
      runtime -> end_stopped(runtime, then)
    end)
  end

  defp take_back(runtime, id) do
    case call(runtime, id) do
      %{fork: true, stopping: stopping?} ->
        Calls.take_back_fork(runtime.calls, id, stopping?)

      _of_a_tool ->
        Calls.take_back(runtime.calls, id)
    end
  end

  # One with its result streams nothing more, which the agent has to hear again.
  defp taken_back(runtime, id) do
    case runtime.calls.open[id] do
      %{status: :finished} -> Runtime.close_output(runtime, id)
      _running -> runtime
    end
  end

  @doc """
  Does what is due, and `then` what comes after it: ends the calls that are stopped,
  starts others, and tries again to write results that a plugin held up.

  Stops if the state had to be given up in between.
  """
  @spec work(Runtime.t(), (Runtime.t() -> Runtime.t())) :: Runtime.t()
  def work(%Runtime{} = runtime, then) do
    end_stopped(runtime, fn runtime ->
      runtime.calls.open |> Map.keys() |> Enum.sort() |> work_on(runtime, then)
    end)
  end

  defp work_on([], runtime, then), do: then.(runtime)

  # What was done for the calls before may have ended this one.
  defp work_on([id | later], runtime, then) do
    case runtime.calls.open do
      %{^id => %{status: :requested} = open} ->
        start(runtime, open, call(runtime, id), later, then)

      %{^id => %{status: :finished} = open} ->
        write_result(runtime, open, &work_on(later, &1, then))

      _running_or_gone ->
        work_on(later, runtime, then)
    end
  end

  # A stop that was written since this began covers it. It is ended with the next look
  # at what is due.
  defp start(runtime, _open, %{stopping: true}, later, then), do: work_on(later, runtime, then)

  defp start(runtime, open, %{fork: true} = call, later, then) do
    case Calls.fork(runtime.calls, open, call) do
      {:ok, calls} ->
        work_on(later, %{runtime | calls: calls}, then)

      {:killed, _reason} when open.kills < @kills ->
        open = %{open | kills: open.kills + 1}
        Runtime.try_again(%{runtime | calls: Calls.put(runtime.calls, open)})

      {_killed_or_error, reason} ->
        runtime = finished(runtime, open, ToolRunner.crashed(reason))
        write_result(runtime, runtime.calls.open[open.id], &work_on(later, &1, then))

      :unavailable ->
        Runtime.try_again(runtime)
    end
  end

  # The plugin of the tool may be gone since the call was requested.
  defp start(runtime, open, %{tool: tool} = call, later, then)
       when is_map_key(runtime.calls.tools, tool) do
    case Calls.run(runtime.calls, open, call) do
      {:ok, calls} -> work_on(later, %{runtime | calls: calls}, then)
      # Nothing comes after a call that has yet to start.
      :unavailable -> Runtime.try_again(runtime)
    end
  end

  defp start(runtime, %{id: id}, _call, later, then) do
    entry = Entry.call_finished(id, :denied, :not_registered)
    force(runtime, [entry], &work_on(later, &1, then))
  end

  @doc """
  Ends the calls that a stop covers, which needs no plugin.

  One whose result was there first still has to go through them. One whose worker is
  gone stays open until this process hears how that ended.
  """
  @spec end_stopped(Runtime.t(), (Runtime.t() -> Runtime.t())) :: Runtime.t()
  def end_stopped(%Runtime{} = runtime, then) do
    stopped =
      for {id, open} <- Enum.sort(runtime.calls.open),
          open.status != :finished and call(runtime, id).stopping,
          do: open

    {runtime, cancelled} =
      Enum.reduce(stopped, {runtime, []}, fn open, {runtime, cancelled} ->
        case halt(runtime, open) do
          {:ended, runtime} ->
            {runtime, [Entry.call_finished(open.id, :cancelled, nil) | cancelled]}

          {{:ok, result}, runtime} ->
            {finished(runtime, open, result), cancelled}

          {:gone, runtime} ->
            {runtime, cancelled}
        end
      end)

    # A result that is left waits for its turn.
    force(runtime, Enum.reverse(cancelled), then)
  end

  defp halt(runtime, %{status: :requested}), do: {:ended, runtime}

  # It reports once it has written what it had open.
  defp halt(runtime, %{branch: name} = open) when name != nil,
    do: {:gone, %{runtime | calls: Calls.close_branch(runtime.calls, open)}}

  defp halt(runtime, open) do
    {result, calls} = Calls.halt(runtime.calls, open)
    {result, %{runtime | calls: calls}}
  end

  # Results

  @doc "Handles what a worker reports."
  @spec reported(Runtime.t(), pid(), ToolRunner.result()) :: Runtime.t()
  def reported(%Runtime{} = runtime, pid, result) do
    case Calls.find(runtime.calls, pid) do
      %{status: :running} = open -> take_result(runtime, open, result)
      _known_or_written -> runtime
    end
  end

  @doc "Handles that a worker is gone without a result, or with one that isn't written yet."
  @spec down(Runtime.t(), pid(), term()) :: Runtime.t()
  def down(%Runtime{} = runtime, pid, reason) do
    case Calls.find(runtime.calls, pid) do
      nil ->
        runtime

      %{status: :finished} = open ->
        %{runtime | calls: Calls.put(runtime.calls, %{open | worker: nil})}

      # A branch that was gone already when it was taken back is started again.
      %{branch: name} = open when name != nil and reason == :noproc ->
        open = %{open | status: :requested, worker: nil}
        Runtime.advance(%{runtime | calls: Calls.put(runtime.calls, open)})

      # It was gone already when it was taken back.
      open when reason == :noproc ->
        calls = Calls.put(runtime.calls, %{open | worker: nil})
        lose(%{runtime | calls: calls}, [open.id], & &1)

      open ->
        take_result(runtime, %{open | worker: nil}, ToolRunner.crashed(reason))
    end
  end

  @doc """
  Handles that a worker has taken longer than its tool allows. It is ended at once,
  also while the outcome has to wait for plugins or the storage.
  """
  @spec run_timeout(Runtime.t(), pid()) :: Runtime.t()
  def run_timeout(%Runtime{} = runtime, pid) do
    case Calls.find(runtime.calls, pid) do
      %{status: :running} = open ->
        case halt(runtime, open) do
          {:ended, runtime} ->
            take_result(runtime, runtime.calls.open[open.id], {:error, :timeout, []})

          {{:ok, result}, runtime} ->
            take_result(runtime, open, result)

          {:gone, runtime} ->
            runtime
        end

      _known_or_written ->
        runtime
    end
  end

  @doc "Handles that a branch that was asked to end has not answered in time."
  @spec close_timeout(Runtime.t(), pid()) :: Runtime.t()
  def close_timeout(%Runtime{} = runtime, pid) do
    case Calls.find(runtime.calls, pid) do
      %{status: :running} = open ->
        runtime = %{runtime | calls: Calls.end_branch(runtime.calls, open)}
        take_result(runtime, runtime.calls.open[open.id], {:cancelled, nil, []})

      _known_or_written ->
        runtime
    end
  end

  # While the Session isn't ready, or something else is being done, it stays
  # finished and is written when its turn comes.
  defp take_result(runtime, open, result) do
    runtime = finished(runtime, open, result)

    cond do
      runtime.starting? -> runtime
      Runtime.busy?(runtime) -> Runtime.advance(runtime)
      true -> write_result(runtime, runtime.calls.open[open.id], & &1)
    end
  end

  defp finished(runtime, open, {outcome, value, added}) do
    open = Map.get(runtime.calls.open, open.id, open)
    result = {Entry.call_finished(open.id, outcome, value), added}
    runtime = %{runtime | calls: Calls.finished(runtime.calls, open, result)}
    Runtime.close_output(runtime, open.id)
  end

  # A plugin that breaks on a result holds it up: it is a fact that the call was
  # made. A stop doesn't wait for that. Nobody is asked about a branch that was
  # stopped, as about any other call that was.
  defp write_result(runtime, %{result: {_entry, {:rewind, _to, _text}}} = open, then),
    do: ModelRewind.due(runtime, open, then)

  defp write_result(runtime, %{result: {entry, added}} = open, then) do
    if open.branch != nil and entry.data.outcome == :cancelled and
         call(runtime, open.id).stopping,
       do: force(runtime, [entry], then),
       else: ask_about(runtime, open, entry, added, then)
  end

  defp ask_about(runtime, open, entry, added, then) do
    Runtime.take(runtime, entry, added, fn
      {{:error, crash}, %{kernel: %{}} = runtime} -> held_up(runtime, open, crash, then)
      {_reply, runtime} -> then.(runtime)
    end)
  end

  # Nobody could check the content of a result, so only the application gets it.
  defp held_up(runtime, %{id: id, result: {%{data: data}, _added}}, crash, then) do
    %{outcome: outcome, value: value} = data

    if call(runtime, id).stopping do
      entry = unchecked(id, outcome, {:plugin_crashed, crash.plugin})

      Runtime.force(runtime, [entry], fn
        {:ok, runtime} ->
          then.(Runtime.notify(runtime, {:unchecked_result, id, {outcome, value}}))

        {_error, runtime} ->
          then.(runtime)
      end)
    else
      calls = runtime.calls
      then.(%{runtime | calls: Calls.put(calls, %{calls.open[id] | crash: crash})})
    end
  end

  defp unchecked(id, :unknown, reason), do: Entry.call_finished(id, :unknown, reason)

  defp unchecked(id, outcome, reason),
    do: Entry.call_finished(id, :result_denied, %{was: outcome, reason: reason})

  # A stop only wanted that nothing goes on, and nothing does.
  defp lose(runtime, ids, then) do
    entries =
      for id <- ids do
        if call(runtime, id).stopping,
          do: Entry.call_finished(id, :cancelled, nil),
          else: Entry.call_finished(id, :unknown, :lost)
      end

    force(runtime, entries, then)
  end

  defp force(runtime, [], then), do: then.(runtime)

  defp force(runtime, entries, then),
    do: Runtime.force(runtime, entries, fn {_reply, runtime} -> then.(runtime) end)

  # From the application

  @doc """
  Takes a call that the application starts, and `then` answers whoever sent it.

  It runs when its turn comes, as every other.
  """
  @spec request(Runtime.t(), Entry.t(), ({Shifu.reply(), Runtime.t()} -> Runtime.t())) ::
          Runtime.t()
  def request(%Runtime{} = runtime, %Entry{type: :call_requested} = entry, then) do
    case from_elsewhere(runtime, entry) do
      nil -> with_plugins(runtime, entry, then)
      from -> then.({{:error, {:no_such_position, from}}, runtime})
    end
  end

  # A branch is written with a list of plugins, never with the name of one. What was
  # sent before is taken as it is: the name may be gone by now.
  defp with_plugins(%{list: {list, _base}} = runtime, %{data: %{fork: true}} = entry, then) do
    with nil <- Session.find_duplicate(runtime.kernel.session, entry),
         {:ok, args} <- PluginList.for_fork(list, entry.data.args) do
      take_request(runtime, put_in(entry.data.args, args), then)
    else
      {:error, reason} -> then.({{:error, reason}, runtime})
      _duplicate -> take_request(runtime, entry, then)
    end
  end

  defp with_plugins(runtime, entry, then), do: take_request(runtime, entry, then)

  # The position that a new branch is to go on from, if the line has never been there.
  defp from_elsewhere(%{kernel: kernel} = runtime, %{data: data} = entry) do
    with %{fork: true, args: %{from: from}} when is_integer(from) and from > 0 <- data,
         %{lines: lines, session: session} <- kernel,
         nil <- Session.find_duplicate(session, entry),
         tip = Lines.tip(lines, runtime.branch),
         true <- Lines.last_on_path(lines, tip, from) != from do
      from
    else
      _fine -> nil
    end
  end

  defp take_request(runtime, entry, then) do
    Runtime.take(runtime, entry, fn
      # The next Run can have it.
      {{:refused, :stopping}, runtime} -> then.({{:error, :stopping}, runtime})
      result -> then.(result)
    end)
  end

  @doc "Moves a call to the background, and `then` answers whoever asked for that."
  @spec background(
          Runtime.t(),
          Entry.call_id(),
          map(),
          ({Shifu.reply(), Runtime.t()} -> Runtime.t())
        ) :: Runtime.t()
  def background(%Runtime{} = runtime, id, meta, then) do
    Runtime.take(runtime, Entry.call_deferred(id, meta), fn
      {{:refused, :in_background}, runtime} -> then.({:ok, runtime})
      {{:refused, violation}, runtime} -> then.({{:rejected, violation}, runtime})
      result -> then.(result)
    end)
  end

  defp open_ids(runtime) do
    runtime.kernel.session.calls
    |> Enum.filter(fn {_id, call} -> call.outcome == nil end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp call(runtime, id), do: Map.fetch!(runtime.kernel.session.calls, id)
end
