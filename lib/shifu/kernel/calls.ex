defmodule Shifu.Kernel.Calls do
  @moduledoc """
  The calls without an outcome, and the processes that run them.

  This module starts, finds and ends processes. What to do with a call is
  decided in `Shifu.Kernel.CallFlow`.

  The worker of a call that opens a fork is the supervisor of the fork, see
  `Shifu.Kernel.Branches`. It isn't killed: the fork is asked to end, and writes
  what it has open first. Without an answer in time it is ended all the same.
  """

  use TypedStructor

  import Shifu.Entry, only: [is_from: 1]

  alias Shifu.Entry
  alias Shifu.Kernel.Branches
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Schema
  alias Shifu.Kernel.ToolRunner
  alias Shifu.Session
  alias Shifu.Session.Call
  alias Shifu.Tool
  alias Shifu.Tool.Context

  # In milliseconds, for a fork to write what it has open.
  @close_timeout 5_000

  typed_structor do
    @typedoc """
      * `open` - every call without an outcome
      * `kept` - results that are here, while the Session is computed again
      * `line` - the one the calls are of
      * `branch_opts` - for the processes of a fork that a call opens
    """

    field :session_id, String.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :branch_opts, keyword(), default: []
    field :tools, %{optional(String.t()) => Config.tool()}, enforce: true
    field :open, %{optional(Entry.call_id()) => OpenCall.t()}, default: %{}
    field :kept, %{optional(Entry.call_id()) => OpenCall.result()}, default: %{}
  end

  @doc "Changes an open call."
  @spec put(t(), OpenCall.t()) :: t()
  def put(%__MODULE__{} = calls, %OpenCall{} = open),
    do: %{calls | open: Map.put(calls.open, open.id, open)}

  @doc "The open call that a worker runs."
  @spec find(t(), pid()) :: OpenCall.t() | nil
  def find(%__MODULE__{open: open}, pid),
    do: Enum.find_value(open, fn {_id, call} -> if match?({^pid, _}, call.worker), do: call end)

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

  @doc """
  Runs a call in a worker. It is `:unavailable` while the supervisor of the workers
  is being restarted, and nothing has happened then.

  If the tool has a time limit, the branch gets `{:run_timeout, pid}` when it is
  over.
  """
  @spec run(t(), OpenCall.t(), Call.t()) :: {:ok, t()} | :unavailable
  def run(%__MODULE__{} = calls, %OpenCall{status: :requested} = open, %Call{} = call) do
    {%Tool{run: run, timeout: timeout}, _input, output} = Map.fetch!(calls.tools, call.tool)
    context = context(calls, open)
    args = call.args

    job = %{
      owner: Names.via({:branch, line(calls)}),
      name: name(calls, open.id),
      run: fn -> args |> run.(context) |> added(call.tool) |> result(output) end,
      deadline: deadline(timeout)
    }

    with {:ok, pid} <- start(calls, job) do
      calls = running(calls, open, pid, job.deadline)
      :ok = ToolRunner.begin(pid)
      {:ok, calls}
    end
  end

  defp start(calls, job) do
    DynamicSupervisor.start_child(supervisor(calls), {ToolRunner, job})
  catch
    :exit, _not_there -> :unavailable
  end

  # A rewind is a success of its own kind, see `Shifu.Kernel.ModelRewind`.
  defp added({:rewind, to, text}, _tool)
       when (is_from(to) or to == :last_input) and is_binary(text),
       do: {:ok, nil, {:rewind, to, text}}

  defp added(:ok, _tool), do: {:ok, nil, []}
  defp added({kind, value}, _tool), do: {kind, value, []}
  defp added({kind, value, assigns: assigns}, _tool) when assigns == %{}, do: {kind, value, []}

  defp added({kind, value, assigns: assigns}, tool) when is_map(assigns),
    do: {kind, value, [put_in(Entry.assigns_changed(assigns).data.by, tool)]}

  defp added(other, _tool), do: {:invalid, other}

  # In the worker, because it may take a while.
  defp result({:ok, _none, {:rewind, _to, _text}} = result, _output), do: result

  defp result({:ok, value, _added} = result, output) do
    case Schema.check_output(output, value) do
      :ok -> result
      {:error, errors} -> invalid_output(errors, value)
    end
  end

  defp result({kind, _reason, _added} = result, _output) when kind in [:error, :unknown],
    do: result

  defp result({:invalid, returned}, _output), do: none_of_these(returned)
  defp result({kind, value, _added}, _output), do: none_of_these({kind, value})

  defp none_of_these(returned) do
    message =
      "run has to return :ok, {:ok, value}, {:error, reason} or {:unknown, reason}, " <>
        "the last three maybe with assigns: %{...} as a third element"

    invalid_output([message], returned)
  end

  # The work is done, so what came of it must not be lost: a receipt, for instance.
  defp invalid_output(errors, returned), do: {:error, {:invalid_output, errors, returned}, []}

  defp running(calls, open, pid, deadline) do
    worker = {pid, Process.monitor(pid)}
    timer = timer(pid, deadline)
    put(calls, %{open | status: :running, request: nil, worker: worker, timer: timer})
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp timer(_pid, :infinity), do: nil

  # Right away if it is over already.
  defp timer(pid, deadline),
    do: Process.send_after(self(), {:run_timeout, pid}, deadline, abs: true)

  @doc """
  Starts the fork that a call opens, or takes the one that is there.
  """
  @spec fork(t(), OpenCall.t(), Call.t()) ::
          {:ok, t()} | {:error, term()} | {:killed, term()} | :unavailable
  def fork(%__MODULE__{} = calls, %OpenCall{} = open, %Call{args: args}) do
    name = Lines.child(open.id)
    args = told(args)
    fork = %{parent: line(calls), args: fn -> args end}
    opts = [id: calls.session_id, line: name, fork: fork] ++ calls.branch_opts

    with {:ok, pid} <- Branches.start(line(calls), opts) do
      {:ok, put(calls, run_by_fork(calls, %{open | line: name}, pid))}
    end
  end

  defp run_by_fork(calls, open, pid) do
    worker = {pid, Process.monitor(pid)}
    branches = Names.whereis({:branches, line(calls)})
    %{open | status: :running, request: nil, worker: worker, branches: branches}
  end

  @doc """
  Takes note that the fork of a call is gone. It is to be opened again if all forks of the
  line have gone at once: it isn't what broke then.
  """
  @spec fork_gone(t(), OpenCall.t()) :: {:again, t()} | :broke
  def fork_gone(%__MODULE__{} = calls, %OpenCall{branches: branches} = open) do
    if branches != nil and Process.alive?(branches),
      do: :broke,
      else: {:again, put(calls, %{open | status: :requested, worker: nil, branches: nil})}
  end

  # What the fork is opened with: the arguments of `Shifu.fork/3` as they are, and
  # those of a tool whose `run` is `:fork` turned into the same.
  defp told(%{"task" => task} = args) do
    from = if args["blank"] == true, do: {Lines.main(), 0}
    told = %{text: task, from: from}
    if args["config"], do: Map.put(told, :config, args["config"]), else: told
  end

  defp told(args), do: args

  @doc """
  Takes back the call of a fork from before a restart. A fork that is there goes
  on and is asked to report again, if it has done that. One that isn't is started
  when the turn of the call comes, unless it is being stopped.
  """
  @spec take_back_fork(t(), Entry.call_id(), boolean()) :: {:ok, t()} | :lost
  def take_back_fork(%__MODULE__{} = calls, id, stopping?) do
    name = Lines.child(id)
    line = Names.line(calls.session_id, name)

    case {calls.kept, Names.whereis({:branch_supervisor, line})} do
      {%{^id => result}, supervisor} ->
        worker = with pid when is_pid(pid) <- supervisor, do: {pid, Process.monitor(pid)}
        open = %OpenCall{id: id, status: :finished, result: result, worker: worker, line: name}
        {:ok, put(calls, open)}

      {_kept, nil} when stopping? ->
        :lost

      {_kept, nil} ->
        {:ok, put(calls, %OpenCall{id: id, status: :requested, line: name})}

      {_kept, pid} ->
        :ok = GenServer.cast(Names.via({:branch, line}), :report)
        open = %OpenCall{id: id, status: :running, line: name}
        {:ok, put(calls, run_by_fork(calls, open, pid))}
    end
  end

  @doc "Asks the fork of a call to end, and gives it a while."
  @spec close_branch(t(), OpenCall.t()) :: t()
  def close_branch(%__MODULE__{} = calls, %OpenCall{worker: {pid, _monitor}} = open) do
    :ok = tell_to_end(calls, open.line)
    timer = open.timer || Process.send_after(self(), {:close_timeout, pid}, @close_timeout)
    put(calls, %{open | timer: timer})
  end

  # Nobody hears it if there is no such fork.
  defp tell_to_end(calls, name) do
    line = Names.line(calls.session_id, name)
    GenServer.cast(Names.via({:branch, line}), {:close, {:cancelled, nil}})
  end

  @doc "Ends the fork of a call that didn't answer."
  @spec end_branch(t(), OpenCall.t()) :: t()
  def end_branch(%__MODULE__{} = calls, %OpenCall{worker: {pid, monitor}} = open) do
    Process.demonitor(monitor, [:flush])
    :ok = Branches.stop(pid)
    put(calls, %{open | worker: nil, timer: nil})
  end

  @doc """
  Ends the workers and forks of calls that turn out to have their outcome: the Tape had it,
  though writing it was answered with an error.
  """
  @spec sweep(t(), [Entry.call_id()], [Entry.call_id()]) :: :ok
  def sweep(%__MODULE__{} = calls, open_ids, forks) do
    forks = Enum.map(forks, &Lines.child/1)
    :ok = Branches.sweep(line(calls), calls.session_id, forks)

    names = Enum.map(open_ids, &name(calls, &1))

    for {_id, pid, _type, _modules} <- DynamicSupervisor.which_children(supervisor(calls)),
        not Enum.any?(Registry.keys(Shifu.Registry, pid), &(&1 in names)),
        do: Process.exit(pid, :kill)

    :ok
  end

  @doc """
  Takes back a call from before a restart, if a worker still runs it or keeps its
  result, or if this process has that.
  """
  @spec take_back(t(), Entry.call_id()) :: {:ok, t()} | :lost
  def take_back(%__MODULE__{} = calls, id) do
    case {calls.kept, ToolRunner.find(name(calls, id))} do
      {%{^id => result}, found} ->
        worker = with {pid, _stage} <- found, do: {pid, Process.monitor(pid)}
        open = %OpenCall{id: id, status: :finished, result: result, worker: worker}
        {:ok, put(calls, open)}

      {_kept, {pid, {deadline, stage}}} ->
        calls = running(calls, %OpenCall{id: id, status: :requested}, pid, deadline)
        :ok = ToolRunner.attach(pid, stage)
        {:ok, calls}

      {_kept, nil} ->
        :lost
    end
  end

  @doc """
  Ends a call that runs, unless its result was there first.

  With `:gone` its worker is, and nobody knows yet what became of the call: the
  last messages of that worker are still on their way to this process.
  """
  @spec halt(t(), OpenCall.t()) :: {{:ok, ToolRunner.result()} | :ended | :gone, t()}
  def halt(%__MODULE__{} = calls, %OpenCall{worker: {_pid, monitor}} = open) do
    case ToolRunner.halt(supervisor(calls), name(calls, open.id)) do
      :ended ->
        Process.demonitor(monitor, [:flush])
        stop_timer(open)
        {:ended, put(calls, %{open | worker: nil, timer: nil})}

      result_or_gone ->
        {result_or_gone, calls}
    end
  end

  @doc """
  Ends the worker of a call that a stop covers, before the stop is written. A result
  that was there first is kept. Nothing more is heard of the worker, so the call
  isn't taken for one that broke.
  """
  @spec cancel(t(), Entry.call_id()) :: t()
  def cancel(%__MODULE__{} = calls, id) do
    case calls.open do
      %{^id => %{status: :running, line: name} = open} when name != nil ->
        close_branch(calls, open)

      %{^id => %{status: :running} = open} ->
        case halt(calls, open) do
          # It waits for the stop, which ends it like one that never started.
          {:ended, calls} ->
            put(calls, %{calls.open[id] | status: :requested})

          {{:ok, {outcome, value, added}}, calls} ->
            finished(calls, open, {Entry.call_finished(id, outcome, value), added})

          {:gone, calls} ->
            calls
        end

      %{^id => _not_running} ->
        calls

      _not_taken_back ->
        kill(calls, id)
    end
  end

  @doc """
  Ends the worker of a call while the Session can't be computed. A result that was
  there first is kept. A fork that the call opened is asked to end, which it does
  the same way.
  """
  @spec kill(t(), Entry.call_id()) :: t()
  def kill(%__MODULE__{} = calls, id) do
    :ok = tell_to_end(calls, Lines.child(id))

    case ToolRunner.halt(supervisor(calls), name(calls, id)) do
      {:ok, {outcome, value, added}} ->
        result = {Entry.call_finished(id, outcome, value), added}
        %{calls | kept: Map.put_new(calls.kept, id, result)}

      _nothing ->
        calls
    end
  end

  @doc "Keeps the result of a call until it is written."
  @spec finished(t(), OpenCall.t(), OpenCall.result()) :: t()
  def finished(%__MODULE__{} = calls, %OpenCall{} = open, {%Entry{}, _added} = result) do
    stop_timer(open)
    put(calls, %{open | status: :finished, result: result, timer: nil})
  end

  @doc """
  Forgets every call, because the Session is computed again.

  Workers go on and are found again with `take_back/2`. Results stay here, because
  the worker of one may be gone without this process having heard of it.
  """
  @spec forget(t()) :: t()
  def forget(%__MODULE__{} = calls) do
    Enum.each(calls.open, fn {_id, open} ->
      with {_pid, monitor} <- open.worker, do: Process.demonitor(monitor, [:flush])
      stop_timer(open)
    end)

    kept =
      for {id, %{result: result}} when result != nil <- calls.open, into: %{}, do: {id, result}

    %{calls | open: %{}, kept: Map.merge(calls.kept, kept)}
  end

  defp close(calls, id) do
    case calls.open do
      %{^id => open} ->
        stop_timer(open)
        release(open)

        %{calls | open: Map.delete(calls.open, id), kept: Map.delete(calls.kept, id)}

      _denied_at_once ->
        calls
    end
  end

  defp release(%OpenCall{worker: nil}), do: :ok

  defp release(%OpenCall{worker: {pid, monitor}, line: name}) do
    Process.demonitor(monitor, [:flush])
    if name, do: Branches.stop(pid), else: ToolRunner.release(pid)
  end

  defp stop_timer(%OpenCall{timer: nil}), do: :ok
  defp stop_timer(%OpenCall{timer: timer}), do: Process.cancel_timer(timer)

  defp context(calls, %OpenCall{id: id, request: session}) do
    thread = LineName.thread(calls.session_id, calls.line)

    %Context{
      session_id: calls.session_id,
      call_id: id,
      line: session.line,
      thread: thread,
      session: %{session | private: %{}, configured: nil},
      emit: &emit(thread, id, &1)
    }
  end

  # A call and not a cast, so that a tool goes no faster than the agent. What piles up
  # there would keep a stop waiting, and take up memory without end.
  defp emit(agent, id, chunk) do
    GenServer.call(agent, {:output, id, chunk}, :infinity)
  catch
    # The agent is restarting, or even its names are gone, because Shifu has stopped.
    # Such a piece is lost, and what sends it goes on.
    _kind, _reason -> :ok
  end

  defp line(calls), do: Names.line(calls.session_id, calls.line)
  defp name(calls, id), do: {:call, calls.session_id, id}
  defp supervisor(calls), do: Names.via({:tool_runners, line(calls)})
end
