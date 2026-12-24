defmodule Shifu.Kernel.CallFlow do
  @moduledoc """
  What happens to a call between its request and its outcome.

  The rules it follows:

    * A call starts when its turn comes, not when it is written. A stop that has
      arrived by then keeps it from starting.
    * It is never run twice on the kernel's own account. If its result is
      missing, the executor is asked, and if that can't tell, the application
      decides.
    * It gets one outcome. What arrives after that goes to the subscribers and
      not to the Tape.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Gate
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Storage

  @doc """
  Takes up the calls that are open after the state was computed from the Tape.

  One that a worker on this node still runs goes on. Any other may have been
  running, so it is not started again. Workers of calls that are over are ended.
  """
  @spec resume(Runtime.t(), %{optional(Entry.call_id()) => Shifu.Session.t()}) :: Runtime.t()
  def resume(%Runtime{} = runtime, requests) do
    ids = open_ids(runtime)
    :ok = Calls.sweep(runtime.calls, ids)

    Enum.reduce(ids, runtime, fn id, runtime ->
      open = %OpenCall{
        id: id,
        status: :elsewhere,
        ref: call(runtime, id).ref,
        request: requests[id]
      }

      case Calls.find_worker(runtime.calls, id) do
        nil -> recover(runtime, open)
        worker -> put(runtime, %{open | status: :running, worker: worker})
      end
    end)
  end

  @doc """
  Does what is due: starts calls, ends the ones that are stopped, and tries
  again what a plugin held up.

  Stops if the state had to be given up in between.
  """
  @spec work(Runtime.t()) :: Runtime.t()
  def work(%Runtime{} = runtime) do
    case never_started(runtime) do
      [] ->
        runtime |> open_ids() |> Enum.reduce(runtime, &work_on(&2, &1))

      ids ->
        {_reply, runtime} =
          Runtime.force(runtime, Enum.map(ids, &Entry.call_finished(&1, :cancelled, nil)))

        runtime
    end
  end

  defp never_started(runtime) do
    for id <- open_ids(runtime),
        call(runtime, id).stopping and runtime.calls.open[id].status == :requested,
        do: id
  end

  # What was done for the calls before may have ended this one.
  defp work_on(runtime, id) do
    open = runtime.calls.open[id]
    if runtime.kernel && open, do: work(runtime, open, call(runtime, id)), else: runtime
  end

  defp work(runtime, %{status: :cancelling}, _call), do: runtime
  defp work(runtime, open, %{stopping: true} = call), do: cancel(runtime, open, call)

  defp work(runtime, %{status: :requested} = open, call),
    do: update(runtime, &Calls.run(&1, open, call, open.request))

  defp work(runtime, %{status: :retrying} = open, _call) do
    {_reply, runtime} = try_again(runtime, open)
    runtime
  end

  defp work(runtime, %{status: :blocked} = open, _call),
    do: take_result(runtime, open, open.result)

  defp work(runtime, _open, _call), do: runtime

  # Results

  @doc "Handles what a worker reports."
  @spec reported(Runtime.t(), Entry.call_id(), pid(), term()) :: Runtime.t()
  def reported(%Runtime{} = runtime, id, pid, result) do
    case Calls.find(runtime.calls, pid) do
      {:worker, open} ->
        take_result(runtime, %{open | reported?: true}, entry(id, result))

      nil ->
        if Calls.leaving?(runtime.calls, pid),
          do: runtime,
          else: Runtime.notify(runtime, {:late_result, id, result})
    end
  end

  defp entry(id, {:ok, value}), do: Entry.call_finished(id, :ok, value)
  defp entry(id, {:error, reason}), do: Entry.call_finished(id, :error, reason)
  defp entry(id, {:running, ref, meta}) when is_map(meta), do: Entry.call_deferred(id, ref, meta)
  defp entry(id, other), do: Entry.call_finished(id, :error, {:invalid_result, other})

  # A plugin that breaks on a result holds it up: it is a fact that the call was
  # made, so an error would be wrong. A stop doesn't wait for that.
  defp take_result(runtime, open, entry) do
    runtime = put(runtime, open)

    case {Runtime.take(runtime, entry), entry.type} do
      {{:ok, runtime}, :call_finished} ->
        runtime

      {{{:error, _reason}, %{kernel: nil} = runtime}, _type} ->
        runtime

      {{{:error, _crash}, runtime}, _type} ->
        status = if open.status == :cancelling, do: :cancelling, else: :blocked
        put(runtime, %{open | status: status, result: entry})

      # Written, or it stays in the foreground: because it is in the background
      # already, is being stopped or because a plugin wants it there.
      {{_reply, runtime}, :call_deferred} ->
        goes_on(runtime, open, entry.data.ref)
    end
  end

  # Something outside of this node has the work now, maybe for days. The Session
  # as of the request can be computed again if it is ever needed.
  defp goes_on(runtime, open, ref) do
    status = if open.status == :cancelling, do: :cancelling, else: :elsewhere
    open = %{open | status: status, ref: ref, result: nil, request: nil}

    if open.worker,
      do: update(runtime, &Calls.release_worker(&1, open)),
      else: put(runtime, open)
  end

  # Recovery

  @doc "Handles that a process is gone. A worker or helper that is done left before."
  @spec down(Runtime.t(), pid(), term()) :: Runtime.t()
  def down(%Runtime{} = runtime, pid, reason) do
    case Calls.find(runtime.calls, pid) do
      nil ->
        update(runtime, &Calls.left(&1, pid))

      {:helper, open} ->
        resolve(runtime, open, :unknown)

      {:worker, open} ->
        crashed(runtime, %{open | worker: nil, crashes: open.crashes + 1}, reason)
    end
  end

  # The stop decides what becomes of it, or the result is already here.
  defp crashed(runtime, %{status: status} = open, _reason) when status in [:cancelling, :blocked],
    do: put(runtime, open)

  # One more try is all it gets, or a tool that always crashes would go on for
  # ever.
  defp crashed(runtime, %{crashes: 2} = open, reason) do
    message = Exception.format_exit(reason)
    take_result(runtime, open, Entry.call_finished(open.id, :error, {:crashed, message}))
  end

  defp crashed(runtime, open, _reason), do: recover(runtime, open)

  defp recover(runtime, open) do
    call = call(runtime, open.id)

    cond do
      call.stopping -> put(runtime, %{open | status: :elsewhere})
      not Calls.implements?(runtime.calls, call, :recover, 3) -> unknown(runtime, open)
      true -> update(runtime, &Calls.ask(&1, open, call, :recover))
    end
  end

  @doc "Handles the answer of a helper."
  @spec answered(Runtime.t(), pid(), term()) :: Runtime.t()
  def answered(%Runtime{} = runtime, pid, answer) do
    case Calls.find(runtime.calls, pid) do
      {:helper, open} -> resolve(runtime, open, answer)
      nil -> runtime
    end
  end

  defp resolve(runtime, %{status: :cancelling} = open, answer) do
    runtime = update(runtime, &Calls.end_helper(&1, open))
    end_call(runtime, runtime.calls.open[open.id], answer)
  end

  defp resolve(runtime, open, answer) do
    runtime = update(runtime, &Calls.end_helper(&1, open))
    open = runtime.calls.open[open.id]

    case answer do
      {:ok, _value} -> take_result(runtime, open, entry(open.id, answer))
      {:error, _reason} -> take_result(runtime, open, entry(open.id, answer))
      {:running, ref} -> goes_on(runtime, open, ref)
      :retry -> runtime |> try_again(open) |> elem(1)
      _unknown -> unknown(runtime, open)
    end
  end

  defp unknown(runtime, open) do
    runtime
    |> put(%{open | status: :unknown, reason: nil})
    |> Runtime.notify({:unknown_outcome, open.id})
  end

  # Runs a call again, if the plugins still let it. Denied is as good as not
  # knowing, because it may have run before.
  defp try_again(runtime, open) do
    call = call(runtime, open.id)
    request = Entry.call_requested(call.executor, call.args, source: call.source)
    request = %{request | position: open.id, data: %{request.data | meta: call.meta}}

    case Gate.ask_retry(Draft.new(runtime.kernel, Runtime.now()), request) do
      {:ok, _draft} -> run_again(runtime, open, call)
      {:hold, reason} -> {:ok, put(runtime, %{open | status: :retrying, reason: reason})}
      {:deny, reason} -> {{:rejected, reason}, unknown(runtime, open)}
      {:crash, crash, draft} -> {:ok, hold_retry(Runtime.keep(runtime, draft), open, crash)}
    end
  end

  defp hold_retry(runtime, open, crash),
    do: put(runtime, %{open | status: :retrying, reason: {:plugin_crashed, crash}})

  defp run_again(runtime, %{request: nil} = open, call) do
    case Storage.session_at(runtime.tape, runtime.initial, open.id, Runtime.now()) do
      {:ok, session} ->
        run_again(runtime, %{open | request: session}, call)

      {:error, reason} ->
        {{:error, reason}, Runtime.storage_failed(runtime, "read the Tape", reason)}
    end
  end

  defp run_again(runtime, open, call),
    do: {:ok, update(runtime, &Calls.run(&1, open, call, open.request))}

  # Stopping

  defp cancel(runtime, open, call) do
    # A retry that waits has a missing result, and a recovery is overtaken.
    runtime = update(runtime, &Calls.end_helper(&1, open))
    open = %{runtime.calls.open[open.id] | status: :cancelling}

    if Calls.implements?(runtime.calls, call, :cancel, 2),
      do: update(runtime, &Calls.ask(&1, open, call, :cancel)),
      else: end_call(runtime, open, :unknown)
  end

  # Only the executor can say that nothing goes on. Killing the worker doesn't
  # show that it had no effect.
  defp end_call(runtime, open, answer) do
    outcome = if answer == :cancelled, do: :cancelled, else: :unknown
    runtime = update(runtime, &Calls.kill_worker(&1, open))
    {_reply, runtime} = Runtime.force(runtime, [Entry.call_finished(open.id, outcome, nil)])
    runtime
  end

  # From the application

  @doc "Requests a stop. Nobody can prevent it, and asking twice does no harm."
  @spec stop(Runtime.t(), Entry.t()) :: {Shifu.reply(), Runtime.t()}
  def stop(%Runtime{} = runtime, entry) do
    case Rules.check(runtime.kernel.session, entry) do
      :ok -> Runtime.force(runtime, [entry])
      {:error, {:duplicate, _position}} -> {:ok, runtime}
      {:error, :stopping} -> {:ok, runtime}
      {:error, :not_open} -> {{:rejected, :not_open}, runtime}
    end
  end

  @doc "Has a call run again whose outcome is unknown."
  @spec retry(Runtime.t(), Entry.call_id()) :: {Shifu.reply(), Runtime.t()}
  def retry(%Runtime{} = runtime, id) do
    case runtime.calls.open do
      %{^id => %OpenCall{status: :unknown} = open} ->
        if is_map_key(runtime.calls.executors, call(runtime, id).executor),
          do: try_again(runtime, open),
          else: {{:rejected, :not_registered}, runtime}

      %{^id => _open} ->
        {{:rejected, :not_unknown}, runtime}

      _finished ->
        {{:rejected, :not_open}, runtime}
    end
  end

  @doc "Moves a call to the background, together with the reference it has by now."
  @spec background(Runtime.t(), Entry.call_id(), map()) :: {Shifu.reply(), Runtime.t()}
  def background(%Runtime{} = runtime, id, meta) do
    ref = with %OpenCall{ref: ref} <- runtime.calls.open[id], do: ref

    case Runtime.take(runtime, Entry.call_deferred(id, ref, meta)) do
      {{:refused, :in_background}, runtime} -> {:ok, runtime}
      {{:refused, violation}, runtime} -> {{:rejected, violation}, runtime}
      result -> result
    end
  end

  @doc "Takes the outcome of a call from outside. A worker that still runs it is killed."
  @spec finish(Runtime.t(), Entry.call_id(), term()) :: {Shifu.reply(), Runtime.t()}
  def finish(%Runtime{} = runtime, id, outcome) do
    case outcome do
      {:ok, value} -> finish(runtime, id, outcome, Entry.call_finished(id, :ok, value))
      {:error, reason} -> finish(runtime, id, outcome, Entry.call_finished(id, :error, reason))
      :cancelled -> finish(runtime, id, outcome, Entry.call_finished(id, :cancelled, nil))
      :unknown -> finish(runtime, id, outcome, Entry.call_finished(id, :unknown, nil))
      _other -> {{:rejected, :invalid_outcome}, runtime}
    end
  end

  defp finish(runtime, id, outcome, entry) do
    case Runtime.take(runtime, entry) do
      {{:refused, :not_open}, runtime} ->
        {{:rejected, :not_open}, Runtime.notify(runtime, {:late_result, id, outcome})}

      result ->
        result
    end
  end

  @doc "What the application should know: unknown outcomes, and retries that wait."
  @spec status(Runtime.t()) :: %{
          unknown: [Entry.call_id()],
          retrying: %{optional(Entry.call_id()) => term()}
        }
  def status(%Runtime{} = runtime) do
    open = Map.values(runtime.calls.open)

    %{
      unknown: for(%{status: :unknown, id: id} <- open, do: id),
      retrying: for(%{status: :retrying} = call <- open, into: %{}, do: {call.id, call.reason})
    }
  end

  defp open_ids(runtime) do
    runtime.kernel.session.calls
    |> Enum.filter(fn {_id, call} -> call.outcome == nil end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp call(runtime, id), do: Map.fetch!(runtime.kernel.session.calls, id)
  defp put(runtime, open), do: update(runtime, &Calls.put(&1, open))
  defp update(runtime, fun), do: %{runtime | calls: fun.(runtime.calls)}
end
