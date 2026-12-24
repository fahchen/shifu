defmodule Shifu.Kernel.CallFlow do
  @moduledoc """
  What happens to a call between its request and its outcome.

  The rules it follows:

    * A call starts when its turn comes, not when it is written. A stop that has
      arrived by then keeps it from starting.
    * It is never run twice on the kernel's own account. If its result is
      missing, the tool is asked, and if that can't tell, the application
      decides.
    * It gets one outcome. What arrives after that goes to the subscribers and
      not to the Tape.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Gate
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Storage
  alias Shifu.Tool

  @doc """
  Takes up the calls that are open after the Tape was read.

  One that a worker on this node still runs goes on. Any other may have been
  running, so it is not started again. Whatever else an earlier agent left behind
  is ended.
  """
  @spec resume(Runtime.t()) :: Runtime.t()
  def resume(%Runtime{} = runtime) do
    ids = open_ids(runtime)
    :ok = Calls.sweep(runtime.calls, ids)

    Enum.reduce(ids, runtime, fn id, runtime ->
      call = call(runtime, id)
      open = %OpenCall{id: id, status: :lost, ref: call.ref, reason: :restarted}

      case Calls.take_back(runtime.calls, open, call) do
        nil -> put(runtime, open)
        calls -> %{runtime | calls: calls}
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
      [] -> runtime |> open_ids() |> Enum.reduce(runtime, &work_on(&2, &1))
      ids -> not_started(runtime, ids)
    end
  end

  @doc """
  Ends the calls that a stop covers, as far as that needs no plugin.

  One whose result is here already waits for the plugins.
  """
  @spec end_stopped(Runtime.t()) :: Runtime.t()
  def end_stopped(%Runtime{} = runtime) do
    runtime =
      case never_started(runtime) do
        [] -> runtime
        ids -> not_started(runtime, ids)
      end

    Enum.reduce(Map.keys(runtime.calls.open), runtime, fn id, runtime ->
      open = runtime.calls.open[id]

      if open != nil and open.status not in [:cancelling, :blocked] and call(runtime, id).stopping,
        do: cancel(runtime, open, call(runtime, id)),
        else: runtime
    end)
  end

  defp never_started(runtime) do
    for id <- open_ids(runtime),
        call(runtime, id).stopping and runtime.calls.open[id].status == :requested,
        do: id
  end

  defp not_started(runtime, ids) do
    entries = Enum.map(ids, &Entry.call_finished(&1, :cancelled, nil))
    {_reply, runtime} = Runtime.force(runtime, entries)
    runtime
  end

  # What was done for the calls before may have ended this one.
  defp work_on(runtime, id) do
    open = runtime.calls.open[id]
    if runtime.kernel && open, do: work(runtime, open, call(runtime, id)), else: runtime
  end

  defp work(runtime, %{status: :cancelling}, _call), do: runtime

  defp work(runtime, %{status: :blocked} = open, _call),
    do: take_result(runtime, open, open.result)

  defp work(runtime, open, %{stopping: true} = call), do: cancel(runtime, open, call)

  defp work(runtime, %{status: :requested} = open, call),
    do: update(runtime, &Calls.run(&1, open, call, open.request))

  defp work(runtime, %{status: :lost} = open, _call), do: recover(runtime, open)

  defp work(runtime, %{status: :retrying} = open, _call) do
    {_reply, runtime} = try_again(runtime, open)
    runtime
  end

  defp work(runtime, _open, _call), do: runtime

  # Results

  @doc "Handles what a worker reports."
  @spec reported(Runtime.t(), Entry.call_id(), pid(), term()) :: Runtime.t()
  def reported(%Runtime{} = runtime, id, pid, result) do
    case Calls.find(runtime.calls, pid) do
      {:worker, open} ->
        case entry(id, result) do
          nil -> cannot_tell(runtime, open, result)
          entry -> take_result(runtime, %{open | reported?: true}, entry)
        end

      nil ->
        if Calls.leaving?(runtime.calls, pid),
          do: runtime,
          else: Runtime.notify(runtime, {:late_result, id, result})
    end
  end

  defp entry(id, {:ok, value}), do: Entry.call_finished(id, :ok, value)
  defp entry(id, {:error, reason}), do: Entry.call_finished(id, :error, reason)

  defp entry(id, {:background, ref, meta}) when is_map(meta),
    do: Entry.call_deferred(id, ref, meta)

  defp entry(_id, _other), do: nil

  # The call ran and nobody knows what it did. The same goes for a result that is
  # none: calling it an error would say that it failed.
  defp cannot_tell(runtime, open, result) do
    runtime =
      if result == :unknown,
        do: runtime,
        else: Runtime.notify(runtime, {:invalid_result, open.id, result})

    runtime = update(runtime, &Calls.release_worker(&1, open))
    reason = if result == :unknown, do: :unknown, else: {:invalid_result, result}
    recover(runtime, %{runtime.calls.open[open.id] | unsure?: true, reason: reason})
  end

  # It says where the work is, and the stop goes on.
  defp take_result(runtime, %{status: :cancelling} = open, %Entry{type: :call_deferred} = entry),
    do: update(runtime, &Calls.release_worker(&1, %{open | ref: entry.data.ref}))

  # A plugin that breaks on a result holds it up: it is a fact that the call was
  # made, so an error would be wrong. A stop doesn't wait for that.
  defp take_result(runtime, open, entry) do
    open = %{open | status: :blocked, result: entry}
    runtime = update(runtime, &Calls.end_helper(&1, open))

    case {Runtime.take(runtime, entry), entry.type} do
      {{{:error, crash}, %{kernel: %{}} = runtime}, _type} ->
        held_up(runtime, runtime.calls.open[open.id], crash)

      {{_reply, %{kernel: nil} = runtime}, _type} ->
        runtime

      {{:ok, runtime}, :call_finished} ->
        runtime

      # A stop came first, and ended the call.
      {{{:refused, :not_open}, runtime}, _type} ->
        Runtime.notify(runtime, {:late_result, open.id, result(entry)})

      # Written, or it stays in the foreground: because it is in the background
      # already, is being stopped or because a plugin wants it there.
      {{_reply, runtime}, :call_deferred} ->
        goes_on(runtime, runtime.calls.open[open.id], entry.data.ref)
    end
  end

  defp result(%Entry{type: :call_finished, data: data}), do: {data.outcome, data.value}
  defp result(%Entry{type: :call_deferred, data: data}), do: {:background, data.ref, data.meta}

  # Nobody could check the content of a result, so only the application gets it.
  defp held_up(runtime, %{result: %Entry{type: :call_finished}} = open, crash) do
    if call(runtime, open.id).stopping do
      {outcome, _value} = result = result(open.result)
      value = %{was: outcome, reason: {:plugin_crashed, crash.plugin}}
      entry = Entry.call_finished(open.id, :result_denied, value)

      case Runtime.force(runtime, [entry]) do
        {:ok, runtime} -> Runtime.notify(runtime, {:unchecked_result, open.id, result})
        {_error, runtime} -> runtime
      end
    else
      runtime
    end
  end

  defp held_up(runtime, _open, _crash), do: runtime

  # Something outside of this node has the work now, maybe for days. The Session
  # as of the request can be computed again if it is ever needed.
  defp goes_on(runtime, open, ref) do
    open = %{open | status: :elsewhere, ref: ref, result: nil, request: nil}

    runtime =
      if open.worker,
        do: update(runtime, &Calls.release_worker(&1, open)),
        else: put(runtime, open)

    # A stop came in between.
    if call(runtime, open.id).stopping, do: Runtime.advance(runtime), else: runtime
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
        failed(runtime, %{open | worker: nil}, lost(reason))
    end
  end

  # It was gone already when it was taken back. A name may outlive its process for
  # a moment.
  defp lost(:noproc), do: :restarted
  defp lost(reason), do: {:crashed, Exception.format_exit(reason)}

  @doc "Handles that a worker has taken longer than its tool allows."
  @spec run_timeout(Runtime.t(), pid()) :: Runtime.t()
  def run_timeout(%Runtime{} = runtime, pid) do
    case Calls.find(runtime.calls, pid) do
      {:worker, %{status: status} = open} when status != :blocked ->
        runtime = update(runtime, &Calls.kill_worker(&1, open))
        failed(runtime, runtime.calls.open[open.id], :timeout)

      _done ->
        runtime
    end
  end

  # The stop decides what becomes of it, or the result is already here.
  defp failed(runtime, %{status: status} = open, _reason) when status in [:cancelling, :blocked],
    do: put(runtime, open)

  # The tool said that it does no harm to run it again. Once is enough.
  defp failed(runtime, %{safe?: true} = open, reason),
    do: take_result(runtime, open, Entry.call_finished(open.id, :error, reason))

  defp failed(runtime, open, reason),
    do: recover(runtime, %{open | unsure?: true, reason: reason})

  # The tool is asked once, or it could go back and forth for ever.
  defp recover(runtime, open) do
    call = call(runtime, open.id)
    tool = Calls.tool(runtime.calls, call)

    cond do
      open.status == :cancelling -> put(runtime, open)
      call.stopping -> put(runtime, %{open | status: :lost})
      open.asked? or tool == nil -> unknown(runtime, open)
      true -> recover(runtime, %{open | asked?: true}, call, tool.recover)
    end
  end

  defp recover(runtime, open, _call, :unknown), do: unknown(runtime, open)
  defp recover(runtime, open, _call, :retry), do: recovered(runtime, open, :retry)

  defp recover(runtime, open, call, fun),
    do: update(runtime, &Calls.ask(&1, open, call, {:recover, fun}))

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
    recovered(runtime, runtime.calls.open[open.id], answer)
  end

  defp recovered(runtime, open, answer) do
    case answer do
      {:ok, _value} ->
        take_result(runtime, open, entry(open.id, answer))

      {:error, _reason} ->
        take_result(runtime, open, entry(open.id, answer))

      {:running, ref} ->
        goes_on(runtime, open, ref)

      {:background, _ref, meta} when is_map(meta) ->
        take_result(runtime, open, entry(open.id, answer))

      :retry ->
        runtime |> try_again(%{open | safe?: true}) |> elem(1)

      _unknown ->
        unknown(runtime, open)
    end
  end

  defp unknown(runtime, open) do
    runtime
    |> put(%{open | status: :unknown, unsure?: true})
    |> Runtime.notify({:unknown_outcome, open.id, open.reason})
  end

  # Runs a call again, if the plugins still let it. Denied is as good as not
  # knowing, because it may have run before.
  defp try_again(runtime, open) do
    runtime = put(runtime, %{open | status: :retrying})
    call = call(runtime, open.id)
    request = Entry.call_requested(call.tool, call.args, source: call.source)
    request = %{request | position: open.id, data: %{request.data | meta: call.meta}}

    case Rounds.run(runtime, retry_round(runtime, request, open.request)) do
      {:stuck, :rebuilding, runtime} ->
        {{:error, :rebuilding}, runtime}

      {:stuck, crash, runtime} ->
        tried_again(runtime, runtime.calls.open[open.id], {:crash, crash})

      {answer, _draft, runtime} ->
        tried_again(runtime, runtime.calls.open[open.id], answer)
    end
  end

  defp retry_round(%{tape: tape, initial: initial}, request, session) do
    fn state, at ->
      case Gate.ask_retry(Draft.new(state, at), request) do
        {:ok, draft} -> request_session(draft, session, {tape, initial, request.position})
        {:crash, crash, draft} -> {{:crash, crash}, draft}
        verdict -> {verdict, Draft.new(state, at)}
      end
    end
  end

  # As of the request. After a restart it has to be computed again.
  defp request_session(draft, nil, {tape, initial, position}) do
    case Storage.session_at(tape, initial, position, draft.at) do
      {:crash, crash} -> {{:crash, crash}, Draft.crashed(draft, crash)}
      answer -> {answer, draft}
    end
  end

  defp request_session(draft, session, _tape), do: {{:ok, session}, draft}

  # Stopped meanwhile. The stop has taken care of it.
  defp tried_again(runtime, nil, _answer), do: {{:rejected, :not_open}, runtime}

  defp tried_again(runtime, %{status: :cancelling}, _answer),
    do: {{:rejected, :stopping}, runtime}

  defp tried_again(runtime, open, answer) do
    case answer do
      {:ok, session} ->
        call = call(runtime, open.id)
        {:ok, update(runtime, &Calls.run(&1, open, call, session))}

      {:hold, reason} ->
        {:ok, put(runtime, %{open | reason: reason})}

      {:crash, crash} ->
        {:ok, put(runtime, %{open | reason: {:plugin_crashed, crash}})}

      {:deny, reason} ->
        {{:rejected, reason}, unknown(runtime, %{open | reason: {:retry_denied, reason}})}

      {:error, reason} ->
        {{:error, reason}, Runtime.storage_failed(runtime, "read the Tape", reason)}
    end
  end

  # Stopping

  defp cancel(runtime, open, call) do
    # A retry that waits has a missing result, and a recovery is overtaken.
    runtime = update(runtime, &Calls.end_helper(&1, open))
    open = %{runtime.calls.open[open.id] | status: :cancelling}

    case Calls.tool(runtime.calls, call) do
      %Tool{cancel: cancel} when cancel != nil ->
        update(runtime, &Calls.ask(&1, open, call, {:cancel, cancel}))

      _nothing_to_ask ->
        end_call(runtime, open, :unknown)
    end
  end

  # Only the tool can say that nothing goes on. Killing the worker doesn't
  # show that it had no effect. If nobody knew before the stop, nobody does now.
  defp end_call(runtime, open, answer) do
    outcome = if answer == :cancelled and not open.unsure?, do: :cancelled, else: :unknown
    runtime = update(runtime, &Calls.kill_worker(&1, open))
    {_reply, runtime} = Runtime.force(runtime, [Entry.call_finished(open.id, outcome, nil)])
    runtime
  end

  # From the application

  @doc "Has a call run again whose outcome is unknown."
  @spec retry(Runtime.t(), Entry.call_id()) :: {Shifu.reply(), Runtime.t()}
  def retry(%Runtime{} = runtime, id) do
    case runtime.calls.open do
      %{^id => %OpenCall{status: :unknown} = open} ->
        if Calls.tool(runtime.calls, call(runtime, id)),
          do: try_again(runtime, %{open | asked?: false, safe?: false}),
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
      {:ok, value} -> finish_with(runtime, Entry.call_finished(id, :ok, value), outcome)
      {:error, reason} -> finish_with(runtime, Entry.call_finished(id, :error, reason), outcome)
      :cancelled -> finish_with(runtime, Entry.call_finished(id, :cancelled, nil), outcome)
      :unknown -> finish_with(runtime, Entry.call_finished(id, :unknown, nil), outcome)
      _only_the_kernel_or_none -> {{:rejected, :invalid_outcome}, runtime}
    end
  end

  defp finish_with(runtime, entry, outcome) do
    case Runtime.take(runtime, entry) do
      {{:refused, :not_open}, runtime} ->
        id = entry.data.call_id
        {{:rejected, :not_open}, Runtime.notify(runtime, {:late_result, id, outcome})}

      result ->
        result
    end
  end

  @doc "What the application should know, with the reasons."
  @spec status(Runtime.t()) :: %{
          unknown: %{optional(Entry.call_id()) => term()},
          retrying: %{optional(Entry.call_id()) => term()}
        }
  def status(%Runtime{} = runtime) do
    %{unknown: reasons(runtime, :unknown), retrying: reasons(runtime, :retrying)}
  end

  defp reasons(runtime, status) do
    for {id, %{status: ^status, reason: reason}} <- runtime.calls.open,
        into: %{},
        do: {id, reason}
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
