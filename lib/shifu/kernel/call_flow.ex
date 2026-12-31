defmodule Shifu.Kernel.CallFlow do
  @moduledoc """
  What happens to a call between its request and its outcome.

  The rules it follows:

    * A call starts when its turn comes, not when it is written. A stop that has
      arrived by then keeps it from starting.
    * Its plugin runs it, and says how that ended once there is no other try. If the process
      of the plugin breaks, the call has failed.
    * If nobody knows what became of it, that is its outcome, unless its tool has it run
      again then.
    * A stop ends it. A result that was there first is written as it is.
    * A call that opens a fork is run by the fork. A restart doesn't lose it: the
      fork is on the Tape and goes on.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Execution
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Runtime
  alias Shifu.Session

  # How often a fork that was killed as it started is started again.
  @kills 5

  @doc """
  Takes up the calls that are open after the Tape was read.

  Those that this process knows of go on. Any other was requested by a process of the line
  before this one, with which it has ended, and nobody can tell what it did. The same goes
  for one whose request is on the Tape, though writing it was answered with an error. A
  fork is opened again, and what its tool has sent again is.
  """
  @spec resume(Runtime.t(), (Runtime.t() -> Runtime.t())) :: Runtime.t()
  def resume(%Runtime{} = runtime, then) do
    ids = open_ids(runtime)
    runtime = close_outputs(%{runtime | calls: Calls.keep(runtime.calls, ids)})

    {again, lost} =
      ids
      |> Enum.reject(&is_map_key(runtime.calls.open, &1))
      |> Enum.split_with(&again?(runtime, call(runtime, &1)))

    put = &Calls.put(&2, %OpenCall{id: &1, status: :requested})
    runtime = %{runtime | calls: Enum.reduce(again, runtime.calls, put)}

    lose(runtime, lost, fn
      %{kernel: nil} = runtime -> then.(runtime)
      runtime -> end_stopped(runtime, then)
    end)
  end

  defp again?(_runtime, %{stopping: true}), do: false
  defp again?(_runtime, %{fork: true}), do: true
  defp again?(%{calls: %{config: config}}, %{tool: tool}), do: Config.resend?(config, tool)

  # One with its result streams nothing more, which the agent has to hear again.
  defp close_outputs(runtime) do
    done = for {id, %{status: :finished}} <- runtime.calls.open, do: id
    Enum.reduce(done, runtime, &Runtime.close_output(&2, &1))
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
  defp work_on(_later, %{kernel: nil} = runtime, then), do: then.(runtime)

  # What was done for the calls before may have ended this one.
  defp work_on([id | later], runtime, then) do
    case runtime.calls.open do
      %{^id => %{status: :requested} = open} ->
        start(runtime, open, call(runtime, id), later, then)

      %{^id => %{status: :finished} = open} ->
        # It is written with the others that the stop covers, see `end_stopped/2`.
        if OpenCall.cancelled?(open) and call(runtime, id).stopping,
          do: work_on(later, runtime, then),
          else: write_result(runtime, open, &work_on(later, &1, then))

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
        runtime = finished(runtime, open, Execution.crashed(reason))
        write_result(runtime, runtime.calls.open[open.id], &work_on(later, &1, then))

      :unavailable ->
        Runtime.try_again(runtime)
    end
  end

  # The plugins that keep something on the Session of its request have yet to catch up.
  defp start(%{behind: behind} = runtime, %{request: nil}, _call, later, then)
       when behind != nil,
       do: work_on(later, runtime, then)

  # That was requested before its tool said so, and the Tape wasn't read that far back.
  defp start(runtime, %{id: id, request: nil}, _call, later, then),
    do: lose(runtime, [id], &work_on(later, &1, then))

  # The plugin of the tool may be gone since the call was requested.
  defp start(runtime, open, %{tool: tool} = call, later, then)
       when is_map_key(runtime.calls.config.tools, tool) do
    case Calls.run(runtime.calls, open, call) do
      {:ok, calls} -> work_on(later, %{runtime | calls: calls}, then)
      # One that needs no `init` on this line may not be there yet.
      :unavailable -> Runtime.try_again(runtime)
    end
  end

  defp start(runtime, %{id: id}, _call, later, then) do
    entry = Entry.call_finished(id, :denied, :not_registered)
    force(runtime, [entry], &work_on(later, &1, then))
  end

  @doc """
  Ends the calls that a stop covers, which needs no plugin.

  Their outcomes are written together, once those that ran have ended, which takes a moment.
  One whose result was there first still has to go through the plugins. A fork reports once it
  has written what it had open.
  """
  @spec end_stopped(Runtime.t(), (Runtime.t() -> Runtime.t())) :: Runtime.t()
  def end_stopped(%Runtime{} = runtime, then) do
    stopped =
      for {id, open} <- Enum.sort(runtime.calls.open), call(runtime, id).stopping, do: open

    running = for %{status: :running} = open <- stopped, do: open
    told = for %{stop?: false, id: id} <- running, do: id
    runtime = %{runtime | calls: Enum.reduce(told, runtime.calls, &Calls.stop(&2, &1))}

    if Enum.any?(running, &(&1.plugin != nil)) do
      then.(runtime)
    else
      over = Enum.filter(stopped, &(&1.status == :requested or OpenCall.cancelled?(&1)))
      force(runtime, for(open <- over, do: Entry.call_finished(open.id, :cancelled, nil)), then)
    end
  end

  # Results

  @doc "Handles how a call ended that a plugin has run, which says so once."
  @spec result(Runtime.t(), Entry.call_id(), Execution.outcome()) :: Runtime.t()
  def result(%Runtime{} = runtime, id, outcome),
    do: take_result(runtime, Map.fetch!(runtime.calls.open, id), outcome)

  @doc "Handles that the process of a plugin broke, which has ended whatever it ran."
  @spec plugin_gone(Runtime.t(), pid(), Shifu.Plugin.id()) :: Runtime.t()
  def plugin_gone(%Runtime{} = runtime, pid, plugin) do
    had =
      for {_id, %{status: :running, plugin: {^pid, _plugin}} = open} <- runtime.calls.open,
          do: open

    had
    |> Enum.sort_by(& &1.id)
    |> Enum.reduce(runtime, fn
      %{stop?: true} = open, runtime -> take_result(runtime, open, {:cancelled, nil, []})
      open, runtime -> take_result(runtime, open, {:error, {:plugin_crashed, plugin}, []})
    end)
  end

  @doc "Handles what a fork reports."
  @spec reported(Runtime.t(), pid(), Execution.outcome()) :: Runtime.t()
  def reported(%Runtime{} = runtime, pid, result) do
    case Calls.find(runtime.calls, pid) do
      %{status: :running} = open -> take_result(runtime, open, result)
      _known_or_written -> runtime
    end
  end

  @doc "Handles that the processes of a fork are gone, which may have reported before."
  @spec fork_gone(Runtime.t(), pid(), term()) :: Runtime.t()
  def fork_gone(%Runtime{} = runtime, pid, reason) do
    case Calls.find(runtime.calls, pid) do
      %{status: :running} = open ->
        case Calls.fork_gone(runtime.calls, open) do
          {:again, calls} -> Runtime.advance(%{runtime | calls: calls})
          :broke -> take_result(runtime, %{open | worker: nil}, Execution.crashed(reason))
        end

      _known_or_written ->
        runtime
    end
  end

  @doc "Handles that a fork that was asked to end has not answered in time."
  @spec close_timeout(Runtime.t(), pid()) :: Runtime.t()
  def close_timeout(%Runtime{} = runtime, pid) do
    case Calls.find(runtime.calls, pid) do
      %{status: :running} = open ->
        runtime = %{runtime | calls: Calls.end_fork(runtime.calls, open)}
        take_result(runtime, runtime.calls.open[open.id], {:cancelled, nil, []})

      _known_or_written ->
        runtime
    end
  end

  # While the Session isn't ready, or something else is being done, it stays
  # finished and is written when its turn comes. So does one that a stop has ended.
  defp take_result(runtime, open, {outcome, _value, _added} = result) do
    runtime = finished(runtime, open, result)

    if outcome != :cancelled and Runtime.free?(runtime),
      do: write_result(runtime, runtime.calls.open[open.id], & &1),
      else: Runtime.advance(runtime)
  end

  defp finished(runtime, open, {outcome, value, added}) do
    result = {Entry.call_finished(open.id, outcome, value), added}
    runtime = %{runtime | calls: Calls.finished(runtime.calls, open, result)}
    Runtime.close_output(runtime, open.id)
  end

  # A plugin that breaks on a result holds it up: it is a fact that the call was
  # made. A stop doesn't wait for that.
  defp write_result(runtime, %{result: {_entry, {:rewind, _to, _text}}} = open, then),
    do: ModelRewind.due(runtime, open, then)

  defp write_result(runtime, %{result: {entry, added}} = open, then) do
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

  # A fork is written with a list of plugins, never with the name of one. What was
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

  # The position that a new fork is to go on from, if it isn't on the path of the line.
  defp from_elsewhere(%{kernel: kernel} = runtime, %{data: data} = entry) do
    with %{fork: true, args: %{from: from}} when from != nil <- data,
         %{lines: lines, session: session} <- kernel,
         nil <- Session.find_duplicate(session, entry),
         false <- Lines.on_path?(lines, Lines.tip(lines, runtime.line), from) do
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

  @doc "Changes the time limit of a call that runs, also while the Tape can't be read."
  @spec set_timeout(Runtime.t(), Entry.call_id(), timeout()) :: Shifu.reply()
  def set_timeout(%Runtime{calls: calls} = runtime, id, timeout) do
    case calls.open do
      %{^id => %{status: :running, plugin: {pid, _plugin}}} ->
        Plugin.set_timeout(pid, id, timeout)

      %{^id => %{status: :running}} ->
        {:rejected, :fork}

      %{^id => %{status: :requested}} ->
        {:error, :not_running}

      _over_or_unknown when runtime.kernel == nil ->
        {:error, :rebuilding}

      _over ->
        {:rejected, :not_open}
    end
  end

  defp open_ids(runtime) do
    runtime.kernel.session.calls
    |> Enum.filter(fn {_id, call} -> call.outcome == nil end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp call(runtime, id), do: Map.fetch!(runtime.kernel.session.calls, id)
end
