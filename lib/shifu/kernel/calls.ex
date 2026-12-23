defmodule Shifu.Kernel.Calls do
  @moduledoc """
  The calls without an outcome, and the processes that belong to them.

  This module starts, finds and ends processes. What to do with a call is
  decided in `Shifu.Kernel.CallFlow`.
  """

  alias Shifu.Entry
  alias Shifu.Executor.Context
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Worker
  alias Shifu.Session
  alias Shifu.Session.Call

  @enforce_keys [:session_id, :executors, :timeouts]
  defstruct [:session_id, :executors, :timeouts, open: %{}, leaving: %{}]

  @type timeouts :: %{recover: timeout(), cancel: timeout()}

  @typedoc """
    * `open` - every call without an outcome
    * `leaving` - workers whose result is written, until they are gone
  """
  @type t :: %__MODULE__{
          session_id: String.t(),
          executors: %{optional(String.t()) => {module(), keyword()}},
          timeouts: timeouts(),
          open: %{optional(Entry.call_id()) => OpenCall.t()},
          leaving: %{optional(pid()) => reference()}
        }

  @doc "Whether the executor of a call has the callback."
  @spec implements?(t(), Call.t(), atom(), arity()) :: boolean()
  def implements?(%__MODULE__{executors: executors}, %Call{executor: name}, callback, arity) do
    case executors do
      %{^name => {module, _opts}} -> function_exported?(module, callback, arity)
      _missing -> false
    end
  end

  @doc "Changes an open call."
  @spec put(t(), OpenCall.t()) :: t()
  def put(%__MODULE__{} = calls, %OpenCall{} = open),
    do: %{calls | open: Map.put(calls.open, open.id, open)}

  @doc "The open call that a worker or helper belongs to."
  @spec find(t(), pid()) :: {:worker | :helper, OpenCall.t()} | nil
  def find(%__MODULE__{open: open}, pid) do
    Enum.find_value(open, fn
      {_id, %OpenCall{worker: {^pid, _monitor}} = call} -> {:worker, call}
      {_id, %OpenCall{helper: {^pid, _monitor, _timer}} = call} -> {:helper, call}
      _other -> nil
    end)
  end

  @doc """
  Follows what was written: requests open a call, outcomes close it.
  """
  @spec written(t(), [Entry.t()], %{optional(Entry.call_id()) => Session.t()}) :: t()
  def written(%__MODULE__{} = calls, entries, requests) do
    calls =
      Enum.reduce(requests, calls, fn {id, session}, calls ->
        put(calls, %OpenCall{id: id, status: :requested, request: session})
      end)

    Enum.reduce(entries, calls, fn
      %Entry{type: :call_finished, data: %{call_id: id}}, calls -> close(calls, id)
      _entry, calls -> calls
    end)
  end

  @doc "Runs a call in a worker."
  @spec run(t(), OpenCall.t(), Call.t(), Session.t()) :: t()
  def run(%__MODULE__{} = calls, %OpenCall{} = open, %Call{} = call, %Session{} = session) do
    {module, opts} = Map.fetch!(calls.executors, call.executor)
    context = context(calls, open.id, opts, %{session | private: %{}})
    args = call.args

    worker =
      start(calls, %{
        tag: {:result, open.id},
        name: {:call, calls.session_id, open.id},
        run: fn -> module.run(args, context) end
      })

    put(calls, %{
      open
      | status: :running,
        request: session,
        reason: nil,
        worker: worker,
        reported?: false
    })
  end

  @doc """
  Asks the executor about a call, with a time limit.

  The agent gets `{:helper_timeout, pid}` when it is over.
  """
  @spec ask(t(), OpenCall.t(), Call.t(), :recover | :cancel) :: t()
  def ask(%__MODULE__{} = calls, %OpenCall{} = open, %Call{} = call, callback) do
    {module, opts} = Map.fetch!(calls.executors, call.executor)
    context = context(calls, open.id, opts, nil)
    args = if callback == :recover, do: [call.args, open.ref, context], else: [open.ref, context]

    {pid, monitor} =
      start(calls, %{
        tag: {callback, open.id},
        name: nil,
        run: fn -> apply(module, callback, args) end
      })

    timer = Process.send_after(self(), {:helper_timeout, pid}, calls.timeouts[callback])
    status = if callback == :recover, do: :recovering, else: :cancelling
    put(calls, %{open | status: status, helper: {pid, monitor, timer}})
  end

  @doc """
  Ends what an agent before this one left behind: helpers, and workers of calls
  that have their outcome by now.

  It also waits for whatever that agent may have asked the supervisor to start.
  """
  @spec sweep(t(), [Entry.call_id()]) :: :ok
  def sweep(%__MODULE__{} = calls, open_ids) do
    names = Enum.map(open_ids, &{:call, calls.session_id, &1})

    for {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(supervisor(calls)),
        not Enum.any?(Registry.keys(Shifu.Registry, pid), &(&1 in names)),
        do: Process.exit(pid, :kill)

    :ok
  end

  @doc """
  The worker that still runs a call or keeps its result, from before a restart.
  """
  @spec find_worker(t(), Entry.call_id()) :: OpenCall.process() | nil
  def find_worker(%__MODULE__{} = calls, id) do
    with pid when pid != nil <- Names.whereis({:call, calls.session_id, id}) do
      monitor = Process.monitor(pid)
      :ok = Worker.attach(pid)
      {pid, monitor}
    end
  end

  @doc "Lets the worker go, because its result is on the Tape or no longer matters."
  @spec release_worker(t(), OpenCall.t()) :: t()
  def release_worker(%__MODULE__{} = calls, %OpenCall{worker: {pid, monitor}} = open) do
    :ok = Worker.release(pid)

    put(%{calls | leaving: Map.put(calls.leaving, pid, monitor)}, %{
      open
      | worker: nil,
        reported?: false
    })
  end

  @doc "Kills the worker, if there is one."
  @spec kill_worker(t(), OpenCall.t()) :: t()
  def kill_worker(%__MODULE__{} = calls, %OpenCall{worker: nil} = open), do: put(calls, open)

  def kill_worker(%__MODULE__{} = calls, %OpenCall{worker: {pid, monitor}} = open) do
    kill(pid, monitor)
    put(calls, %{open | worker: nil})
  end

  @doc "Ends the helper, whether it answered or not."
  @spec end_helper(t(), OpenCall.t()) :: t()
  def end_helper(%__MODULE__{} = calls, %OpenCall{helper: nil} = open), do: put(calls, open)

  def end_helper(%__MODULE__{} = calls, %OpenCall{helper: {pid, monitor, timer}} = open) do
    Process.cancel_timer(timer)
    kill(pid, monitor)
    put(calls, %{open | helper: nil})
  end

  @doc "Whether a worker is gone or on its way out, with its result written."
  @spec leaving?(t(), pid()) :: boolean()
  def leaving?(%__MODULE__{leaving: leaving}, pid), do: is_map_key(leaving, pid)

  @doc "Forgets a worker that is gone."
  @spec left(t(), pid()) :: t()
  def left(%__MODULE__{} = calls, pid), do: %{calls | leaving: Map.delete(calls.leaving, pid)}

  @doc """
  Forgets every call. Workers go on and are found again with `find_worker/2`.
  """
  @spec forget(t()) :: t()
  def forget(%__MODULE__{} = calls) do
    Enum.each(calls.open, fn {_id, open} ->
      with {_pid, monitor} <- open.worker, do: Process.demonitor(monitor, [:flush])
      end_helper(calls, open)
    end)

    %{calls | open: %{}}
  end

  # The worker that reported the result gets to know that it is written. Any
  # other was overtaken, by a stop or by the application.
  defp close(calls, id) do
    case calls.open do
      %{^id => open} ->
        calls = end_helper(calls, open)
        open = calls.open[id]

        calls =
          if open.reported? and open.worker != nil,
            do: release_worker(calls, open),
            else: kill_worker(calls, open)

        %{calls | open: Map.delete(calls.open, id)}

      _finished_at_once ->
        calls
    end
  end

  defp start(calls, job) do
    job = Map.put(job, :agent, Names.via({:agent, calls.session_id}))
    {:ok, pid} = DynamicSupervisor.start_child(supervisor(calls), {Worker, job})
    monitor = Process.monitor(pid)
    :ok = Worker.begin(pid)
    {pid, monitor}
  end

  defp kill(pid, monitor) do
    Process.demonitor(monitor, [:flush])
    Process.exit(pid, :kill)
  end

  defp context(calls, id, opts, session) do
    agent = Names.via({:agent, calls.session_id})

    %Context{
      session_id: calls.session_id,
      call_id: id,
      agent: agent,
      session: session,
      opts: opts,
      emit: fn chunk -> GenServer.cast(agent, {:output, id, chunk}) end
    }
  end

  defp supervisor(calls), do: Names.via({:workers, calls.session_id})
end
