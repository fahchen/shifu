defmodule Shifu.Kernel.CallFlow do
  @moduledoc """
  What happens to a call between its request and its outcome.

  The rules it follows:

    * A call starts when its turn comes, not when it is written. A stop that has
      arrived by then keeps it from starting.
    * It runs once. If it fails, or nobody knows what became of it, that is its
      outcome. Whether there is another try is up to the plugins.
    * A stop ends its process. A result that was there first is written as it is.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Worker

  @doc """
  Takes up the calls that are open after the Tape was read.

  One that a worker on this node still runs goes on. Any other may have been
  running, and nobody can tell what it did. Whatever else an earlier agent left
  behind is ended.
  """
  @spec resume(Runtime.t()) :: Runtime.t()
  def resume(%Runtime{} = runtime) do
    ids = open_ids(runtime)
    :ok = Calls.sweep(runtime.calls, ids)

    {runtime, lost} =
      Enum.reduce(ids, {runtime, []}, fn id, {runtime, lost} ->
        case Calls.take_back(runtime.calls, id) do
          {:ok, calls} -> {%{runtime | calls: calls}, lost}
          :lost -> {runtime, [id | lost]}
        end
      end)

    runtime = lose(runtime, Enum.reverse(lost))
    if runtime.kernel, do: end_stopped(runtime), else: runtime
  end

  @doc """
  Does what is due: ends the calls that are stopped, starts others, and tries again
  to write results that a plugin held up.

  Stops if the state had to be given up in between.
  """
  @spec work(Runtime.t()) :: Runtime.t()
  def work(%Runtime{} = runtime) do
    runtime = end_stopped(runtime)
    runtime.calls.open |> Map.keys() |> Enum.sort() |> Enum.reduce(runtime, &work_on(&2, &1))
  end

  # What was done for the calls before may have ended this one.
  defp work_on(runtime, id) do
    case runtime.calls.open do
      %{^id => %{status: :requested} = open} ->
        %{runtime | calls: Calls.run(runtime.calls, open, call(runtime, id))}

      %{^id => %{status: :finished} = open} ->
        write_result(runtime, open)

      _running_or_gone ->
        runtime
    end
  end

  @doc """
  Ends the calls that a stop covers, which needs no plugin.

  One whose result was there first still has to go through them.
  """
  @spec end_stopped(Runtime.t()) :: Runtime.t()
  def end_stopped(%Runtime{} = runtime) do
    stopped =
      for {id, open} <- Enum.sort(runtime.calls.open),
          open.status != :finished and call(runtime, id).stopping,
          do: open

    {runtime, cancelled} =
      Enum.reduce(stopped, {runtime, []}, fn open, {runtime, cancelled} ->
        case halt(runtime, open) do
          {nil, runtime} -> {runtime, [Entry.call_finished(open.id, :cancelled, nil) | cancelled]}
          {result, runtime} -> {finished(runtime, open, result), cancelled}
        end
      end)

    # A result that is left waits for its turn.
    force(runtime, Enum.reverse(cancelled))
  end

  defp halt(runtime, %{status: :requested}), do: {nil, runtime}

  defp halt(runtime, open) do
    {result, calls} = Calls.halt(runtime.calls, open)
    {result, %{runtime | calls: calls}}
  end

  # Results

  @doc """
  Shows a piece of output to whoever follows the Session.

  Unless the call doesn't run any more: that has to be the last one hears of it.
  """
  @spec output(Runtime.t(), Entry.call_id(), term()) :: Runtime.t()
  def output(%Runtime{} = runtime, call_id, chunk) do
    case runtime.calls.open do
      %{^call_id => %{status: :running}} -> Runtime.notify(runtime, {:output, call_id, chunk})
      _over_or_unknown -> runtime
    end
  end

  @doc "Handles what a worker reports."
  @spec reported(Runtime.t(), pid(), Worker.result()) :: Runtime.t()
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

      # It was gone already when it was taken back.
      open when reason == :noproc ->
        lose(%{runtime | calls: Calls.put(runtime.calls, %{open | worker: nil})}, [open.id])

      open ->
        take_result(runtime, %{open | worker: nil}, Worker.crashed(reason))
    end
  end

  @doc "Handles that a worker has taken longer than its tool allows."
  @spec run_timeout(Runtime.t(), pid()) :: Runtime.t()
  def run_timeout(%Runtime{} = runtime, pid) do
    case Calls.find(runtime.calls, pid) do
      %{status: :running} = open ->
        {result, runtime} = halt(runtime, open)
        take_result(runtime, runtime.calls.open[open.id], result || {:error, :timeout, %{}})

      _known_or_written ->
        runtime
    end
  end

  defp take_result(runtime, open, result) do
    runtime = finished(runtime, open, result)
    write_result(runtime, runtime.calls.open[open.id])
  end

  defp finished(runtime, open, {outcome, value, assigns}) do
    open = Map.get(runtime.calls.open, open.id, open)
    entry = Entry.call_finished(open.id, outcome, value)
    result = {entry, assigned(assigns, call(runtime, open.id).tool)}
    %{runtime | calls: Calls.finished(runtime.calls, open, result)}
  end

  defp assigned(assigns, _tool) when assigns == %{}, do: []
  defp assigned(assigns, tool), do: [put_in(Entry.assigned(assigns).data.by, tool)]

  # A plugin that breaks on a result holds it up: it is a fact that the call was
  # made. A stop doesn't wait for that.
  defp write_result(runtime, %{result: {entry, added}} = open) do
    case Runtime.take(runtime, entry, added) do
      {{:error, crash}, %{kernel: %{}} = runtime} -> held_up(runtime, open, crash)
      {_reply, runtime} -> runtime
    end
  end

  # Nobody could check the content of a result, so only the application gets it.
  defp held_up(runtime, %{id: id, result: {%{data: data}, _added}}, crash) do
    %{outcome: outcome, value: value} = data

    if call(runtime, id).stopping do
      case Runtime.force(runtime, [unchecked(id, outcome, {:plugin_crashed, crash.plugin})]) do
        {:ok, runtime} -> Runtime.notify(runtime, {:unchecked_result, id, {outcome, value}})
        {_error, runtime} -> runtime
      end
    else
      runtime
    end
  end

  defp unchecked(id, :unknown, reason), do: Entry.call_finished(id, :unknown, reason)

  defp unchecked(id, outcome, reason),
    do: Entry.call_finished(id, :result_denied, %{was: outcome, reason: reason})

  # A stop only wanted that nothing goes on, and nothing does.
  defp lose(runtime, ids) do
    entries =
      for id <- ids do
        if call(runtime, id).stopping,
          do: Entry.call_finished(id, :cancelled, nil),
          else: Entry.call_finished(id, :unknown, :lost)
      end

    force(runtime, entries)
  end

  defp force(runtime, []), do: runtime

  defp force(runtime, entries) do
    {_reply, runtime} = Runtime.force(runtime, entries)
    runtime
  end

  # From the application

  @doc "Moves a call to the background."
  @spec background(Runtime.t(), Entry.call_id(), map()) :: {Shifu.reply(), Runtime.t()}
  def background(%Runtime{} = runtime, id, meta) do
    case Runtime.take(runtime, Entry.call_deferred(id, meta)) do
      {{:refused, :in_background}, runtime} -> {:ok, runtime}
      {{:refused, violation}, runtime} -> {{:rejected, violation}, runtime}
      result -> result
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
