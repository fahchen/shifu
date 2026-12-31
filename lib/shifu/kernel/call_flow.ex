defmodule Shifu.Kernel.CallFlow do
  @moduledoc """
  What happens to a call between its request and its outcome.

  The rules it follows:

    * A call starts when its turn comes, not when it is written. A stop that has
      arrived by then keeps it from starting.
    * Its plugin runs it, and says how that ended once there is no other try. If the process
      of the plugin breaks, the call has failed.
    * If the Run that waits for it is cut off, it ends. If its tool has another try left, or
      doesn't count that, it runs again once the Run goes on. Otherwise nobody knows what
      became of it, and that is its outcome.
    * A stop ends it. A result that was there first is written as it is.
    * A call that opens a fork is run by the fork. A restart doesn't lose it: the
      fork is on the Tape and goes on.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Execution
  alias Shifu.Kernel.Job
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.Runtime
  alias Shifu.PluginCrash

  # How often a fork that was killed as it started is started again.
  @kills 5

  @doc """
  Takes up the calls that are open after the Tape was read.

  Those that this process knows of go on. Any other was requested by a process of the line
  before this one, with which it has ended. The same goes for the Run: that goes on, and the
  Tape says that it was cut off, which is how most of its calls end. Those in the background
  end for good, as nobody waits for them to run again. A fork is opened again.
  """
  @spec resume(Runtime.t()) :: Runtime.t()
  def resume(%Runtime{own_run: own, kernel: %{session: %{run: %{id: id} = run}}} = runtime)
      when id != own do
    entries =
      cond do
        run.stopping -> give_up(runtime, :cancelled, :stopped)
        exhausted?(runtime) -> give_up(runtime, :crashed, :max_run_restarts)
        runtime.kernel.closed? -> [Entry.run_restarted(id, :session_closed)]
        true -> [Entry.run_restarted(id, :thread_restarted)]
      end

    runtime |> force(entries) |> Runtime.if_current(&resume/1)
  end

  def resume(%Runtime{} = runtime) do
    ids = open_ids(runtime)
    runtime = %{runtime | calls: Calls.keep(runtime.calls, ids)}

    {again, lost} =
      ids
      |> Enum.reject(&is_map_key(runtime.calls.open, &1))
      |> Enum.split_with(&again?(runtime, call(runtime, &1)))

    put = fn id, calls ->
      failures = failures(runtime, call(runtime, id))
      Calls.put(calls, %OpenCall{id: id, status: :requested, failures: failures})
    end

    %{runtime | calls: Enum.reduce(again, runtime.calls, put)}
    |> lose(lost)
    |> Runtime.if_current(&end_stopped/1)
  end

  defp again?(_runtime, %{stopping: true}), do: false
  defp again?(_runtime, %{fork: true}), do: true
  defp again?(_runtime, %{mode: :background}), do: false
  defp again?(%{calls: %{config: config}}, call), do: Config.again?(config, call)

  defp failures(_runtime, %{fork: true}), do: 0

  defp failures(%{calls: %{config: config}}, %{tool: tool, interrupted: interrupted}),
    do: if(Config.resend?(config, tool), do: 0, else: interrupted)

  defp exhausted?(%{kernel: %{restarts: restarts}, max_run_restarts: max}), do: restarts >= max

  # The Run ends for good. Its calls end with it, but for the forks, which would go on.
  defp give_up(%{kernel: %{session: %{run: run, calls: calls}}}, status, reason) do
    forks =
      for {id, %{fork: true, mode: :foreground, outcome: nil}} <- Enum.sort(calls),
          do: Entry.call_finished(id, :cancelled, nil)

    forks ++ [Entry.run_finished(run.id, status, reason)]
  end

  @doc """
  Has the Run go on whose process broke, once the calls that ended with that have. A Run that
  is being stopped just ends, and so does one that has broken too often.

  What had ended before, or has yet to start, wasn't cut off.
  """
  @spec restart(Runtime.t()) :: Runtime.t()
  def restart(%Runtime{run: :broken, kernel: %{session: %{run: run}}} = runtime) do
    open =
      for {_id, %{worker: nil, line: nil} = open} <- Enum.sort(runtime.calls.open),
          %{mode: :foreground, fork: false} <- [call(runtime, open.id)],
          do: open

    cond do
      Enum.any?(open, &(&1.status == :running)) -> runtime
      run == nil or run.stopping -> %{runtime | run: nil}
      exhausted?(runtime) -> Runtime.fail_run(%{runtime | run: nil}, :max_run_restarts, :crashed)
      true -> go_on(runtime, run, open)
    end
  end

  defp go_on(runtime, run, open) do
    {interrupted, kept} = Enum.split_with(open, &(&1.status == :interrupted))
    lost = Enum.reject(interrupted, &tries_again?(runtime, &1))
    unknown = for %{id: id} <- lost, do: Entry.call_finished(id, :unknown, :lost)
    restarted = Entry.run_restarted(run.id, :run_crashed, for(%{id: id} <- kept, do: id))
    force(runtime, unknown ++ [restarted])
  end

  # The process of the plugin knows of more failures than the Tape does.
  defp tries_again?(%{calls: %{config: config}} = runtime, %{id: id, failures: failures}) do
    %{tool: tool} = call = call(runtime, id)
    failed = if Config.resend?(config, tool), do: 0, else: failures - 1
    Config.again?(config, %{call | interrupted: max(call.interrupted, failed)})
  end

  @doc """
  How the calls have ended that are cut off by closing the Session, and don't run again once
  that is started again.
  """
  @spec cut_off(Runtime.t()) :: [Entry.t()]
  def cut_off(%Runtime{} = runtime),
    do:
      for(id <- open_ids(runtime), not again?(runtime, call(runtime, id)), do: lost(runtime, id))

  @doc """
  Starts the calls that have been requested, but those that a stop covers by now. Stops if the
  Tape fails in between, or has to be read.
  """
  @spec start(Runtime.t()) :: Runtime.t()
  def start(%Runtime{} = runtime) do
    requested = for {id, %{status: :requested}} <- runtime.calls.open, do: id

    Enum.reduce(Enum.sort(requested), runtime, fn id, runtime ->
      Runtime.if_current(runtime, &start(&1, &1.calls.open[id], call(&1, id)))
    end)
  end

  defp start(runtime, _open, %{stopping: true}), do: runtime

  defp start(runtime, open, %{fork: true} = call) do
    case Calls.fork(runtime.calls, open, call) do
      {:ok, calls} ->
        %{runtime | calls: calls}

      {:killed, _reason} when open.kills < @kills ->
        open = %{open | kills: open.kills + 1}
        Runtime.try_again(%{runtime | calls: Calls.put(runtime.calls, open)})

      {_killed_or_error, reason} ->
        finished(runtime, open, Execution.crashed(reason))

      :unavailable ->
        Runtime.try_again(runtime)
    end
  end

  # The plugins that keep something on the Session of its request have yet to catch up.
  defp start(%{behind: behind} = runtime, %{request: nil}, _call) when behind != nil,
    do: runtime

  # That was requested before its tool said so, and the Tape wasn't read that far back.
  defp start(runtime, %{id: id, request: nil}, _call), do: lose(runtime, [id])

  # The plugin of the tool may be gone since the call was requested.
  defp start(runtime, open, %{tool: tool} = call)
       when is_map_key(runtime.calls.config.tools, tool) do
    {run, runtime} =
      if call.mode == :foreground, do: Runtime.with_run(runtime), else: {nil, runtime}

    case Calls.run(runtime.calls, open, call, run) do
      {:ok, calls} -> %{runtime | calls: calls}
      # One that needs no `init` on this line may not be there yet.
      :unavailable -> Runtime.try_again(runtime)
    end
  catch
    # Nor may the supervisor of the Run.
    :exit, _reason -> Runtime.try_again(runtime)
  end

  defp start(runtime, %{id: id}, _call),
    do: force(runtime, [Entry.call_finished(id, :denied, :not_registered)])

  @doc """
  Ends the calls that a stop covers, which needs no plugin.

  Their outcomes are written together, once those that ran have ended, which takes a moment.
  One whose result was there first still has to go through the plugins. A fork reports once it
  has written what it had open.
  """
  @spec end_stopped(Runtime.t()) :: Runtime.t()
  def end_stopped(%Runtime{} = runtime) do
    stopped =
      for {id, open} <- Enum.sort(runtime.calls.open), call(runtime, id).stopping, do: open

    running = for %{status: :running} = open <- stopped, do: open
    told = for %{stop?: false, id: id} <- running, do: id
    runtime = %{runtime | calls: Enum.reduce(told, runtime.calls, &Calls.stop(&2, &1))}

    if Enum.any?(running, &(&1.plugin != nil)) do
      runtime
    else
      over = Enum.filter(stopped, &(&1.status == :requested or OpenCall.cancelled?(&1)))
      force(runtime, for(open <- over, do: Entry.call_finished(open.id, :cancelled, nil)))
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

  # It is written when its turn comes, see `next_result/1`.
  defp take_result(runtime, open, result), do: Runtime.advance(finished(runtime, open, result))

  # It runs again once the Run goes on, if that isn't stopped.
  defp finished(runtime, open, {:interrupted, failures, []}) do
    case call(runtime, open.id) do
      %{mode: :foreground} ->
        %{runtime | calls: Calls.interrupted(runtime.calls, open, failures)}

      # It has moved to the background right then.
      _nobody_waits ->
        finished(runtime, open, {:unknown, :lost, []})
    end
  end

  defp finished(runtime, open, {outcome, value, added}) do
    result = {Entry.call_finished(open.id, outcome, value), added}
    %{runtime | calls: Calls.finished(runtime.calls, open, result)}
  end

  @doc """
  The job of writing how the next call has ended, `nil` if nothing is due. The runtime changes
  if a call wants to go back and can't, which is how it ends then.

  A result of a call that is being stopped doesn't wait for a plugin that breaks.
  """
  @spec next_result(Runtime.t()) :: {Job.t() | nil, Runtime.t()}
  def next_result(%Runtime{} = runtime) do
    finished = for {id, %{status: :finished}} <- runtime.calls.open, do: id

    Enum.reduce_while(Enum.sort(finished), {nil, runtime}, fn id, {nil, runtime} ->
      case job(runtime, runtime.calls.open[id], call(runtime, id)) do
        {nil, runtime} -> {:cont, {nil, runtime}}
        found -> {:halt, found}
      end
    end)
  end

  defp job(runtime, %{id: id, result: {entry, added}} = open, %{stopping: stopping?} = call) do
    wanted = ModelRewind.wanted(open)

    cond do
      # It is written with the others that the stop covers, see `end_stopped/1`.
      stopping? and OpenCall.cancelled?(open) -> {nil, runtime}
      wanted == nil -> {%Job{about: {:result, entry, added}, once?: stopping?}, runtime}
      true -> rewind(ModelRewind.due(runtime, open), runtime, id, wanted, call)
    end
  end

  defp rewind(:go, runtime, id, wanted, _call),
    do: {%Job{about: {:rewind, id, wanted}}, %{runtime | rewinding: id, new_input?: false}}

  defp rewind(:wait, runtime, _id, _wanted, _call), do: {nil, runtime}

  defp rewind({:error, reason}, runtime, id, _wanted, call) do
    runtime = ModelRewind.fail(runtime, id, reason)
    job(runtime, runtime.calls.open[id], call)
  end

  @doc """
  Writes how a call has ended whose result a plugin broke on.

  It is a fact that the call was made, but nobody could check the content of the result, so
  only the application gets that.
  """
  @spec unchecked(Runtime.t(), Entry.t(), PluginCrash.t()) :: Runtime.t()
  def unchecked(%Runtime{} = runtime, %{data: data}, crash) do
    %{call_id: id, outcome: outcome, value: value} = data

    case Runtime.force(runtime, [denied(id, outcome, {:plugin_crashed, crash.plugin})]) do
      {:ok, runtime} -> Runtime.notify(runtime, {:unchecked_result, id, {outcome, value}})
      {_error, runtime} -> runtime
    end
  end

  defp denied(id, :unknown, reason), do: Entry.call_finished(id, :unknown, reason)

  defp denied(id, outcome, reason),
    do: Entry.call_finished(id, :result_denied, %{was: outcome, reason: reason})

  defp lose(runtime, ids), do: force(runtime, for(id <- ids, do: lost(runtime, id)))

  # A stop only wanted that nothing goes on, and nothing does.
  defp lost(runtime, id) do
    case call(runtime, id) do
      %{stopping: true} -> Entry.call_finished(id, :cancelled, nil)
      %{mode: :background} -> Entry.call_finished(id, :unknown, :restarted)
      _foreground -> Entry.call_finished(id, :unknown, :lost)
    end
  end

  defp force(runtime, []), do: runtime
  defp force(runtime, entries), do: runtime |> Runtime.force(entries) |> elem(1)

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

      _nobody_knows when runtime.kernel == nil ->
        {:error, :not_running}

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
