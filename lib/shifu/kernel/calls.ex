defmodule Shifu.Kernel.Calls do
  @moduledoc """
  The calls without an outcome, and who runs them.

  The `Shifu.Kernel.Plugin` of the plugin that brings a tool runs its calls. This module
  hands them over and says when one is to stop. What to do with a call is decided in
  `Shifu.Kernel.CallFlow`.

  All of this stays as it is while the Session is computed again: those who run a call go on,
  and what they say is kept here.

  A call that opens a fork is run by the fork, under a supervisor of its own, see
  `Shifu.Kernel.Branches`. That isn't killed: the fork is asked to end, and writes
  what it has open first. Without an answer in time it is ended all the same.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Branches
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.ToolCall
  alias Shifu.Session
  alias Shifu.Session.Call

  # In milliseconds, for a fork to write what it has open.
  @close_timeout 5_000

  typed_structor do
    @typedoc """
      * `open` - every call without an outcome
      * `line` - the one the calls are of
      * `config` - has the tools
      * `branch_opts` - for the processes of a fork that a call opens
    """

    field :session_id, String.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :branch_opts, keyword(), default: []
    field :config, Config.t(), enforce: true
    field :open, %{optional(Entry.call_id()) => OpenCall.t()}, default: %{}
  end

  @doc "Changes an open call."
  @spec put(t(), OpenCall.t()) :: t()
  def put(%__MODULE__{} = calls, %OpenCall{} = open),
    do: %{calls | open: Map.put(calls.open, open.id, open)}

  @doc "The open call of a fork, by the supervisor of its processes."
  @spec find(t(), pid()) :: OpenCall.t() | nil
  def find(%__MODULE__{open: open}, pid),
    do:
      Enum.find_value(open, fn {_id, call} ->
        if match?({^pid, _monitor}, call.worker), do: call
      end)

  @doc """
  Follows what was written: requests open a call, outcomes close it.
  """
  @spec written(t(), [Entry.t()], %{optional(Entry.call_id()) => Session.t()}) :: t()
  def written(%__MODULE__{} = calls, entries, requests) do
    calls =
      Enum.reduce(requests, calls, fn {id, session}, calls ->
        put(calls, %OpenCall{id: id, status: :requested, request: session})
      end)

    done = for %Entry{type: :call_finished, data: %{call_id: id}} <- entries, do: id
    close(calls, done)
  end

  @doc """
  Takes over the Sessions that calls are to see which run again after a restart, or `:none`
  if nobody waits for one of them.
  """
  @spec sessions(t(), %{optional(Entry.call_id()) => Session.t()}) :: {:ok, t()} | :none
  def sessions(%__MODULE__{open: open} = calls, sessions) do
    wait = for {id, %{status: :requested, request: nil} = call} <- open, do: {id, call}

    case for {id, call} <- wait, session = sessions[id], do: %{call | request: session} do
      [] -> :none
      found -> {:ok, Enum.reduce(found, calls, &put(&2, &1))}
    end
  end

  @doc """
  Forgets all calls but those of `ids`, which are open on the Tape: it may have the outcome
  of another one, though writing that was answered with an error.
  """
  @spec keep(t(), [Entry.call_id()]) :: t()
  def keep(%__MODULE__{} = calls, ids), do: close(calls, Map.keys(calls.open) -- ids)

  defp close(calls, ids) do
    {closed, open} = Map.split(calls.open, ids)
    for {_id, open} <- closed, do: release(open)
    %{calls | open: open}
  end

  defp release(%OpenCall{worker: {pid, monitor}} = open) do
    Process.demonitor(monitor, [:flush])
    stop_timer(open)
    Branches.stop(pid)
  end

  defp release(open), do: stop_timer(open)

  # Of tools

  @doc """
  Has a call run by the plugin that brings its tool. It is `:unavailable` if the process of
  that is gone, and nothing has happened then.
  """
  @spec run(t(), OpenCall.t(), Call.t()) :: {:ok, t()} | :unavailable
  def run(%__MODULE__{config: config} = calls, %OpenCall{status: :requested} = open, call) do
    plugin = Map.fetch!(config.brought_by, call.tool)

    case Names.whereis({:plugin, line(calls), plugin}) do
      nil ->
        :unavailable

      pid ->
        tool = Map.fetch!(config.tools, call.tool)
        :ok = Plugin.run(pid, ToolCall.job(tool, call.args, about(calls, open)))
        {:ok, put(calls, %{open | status: :running, request: nil, plugin: {pid, plugin}})}
    end
  end

  defp about(calls, %OpenCall{id: id, request: session}) do
    %{
      session_id: calls.session_id,
      call_id: id,
      line: session.line,
      thread: LineName.thread(calls.session_id, calls.line),
      session: %{session | private: %{}, configured: nil}
    }
  end

  @doc "The plugins whose tools have a call that runs, or ended and isn't written yet."
  @spec plugins(t()) :: [Shifu.Plugin.id()]
  def plugins(%__MODULE__{open: open}),
    do: for({_id, %{plugin: {_pid, plugin}}} <- open, do: plugin)

  @doc """
  Has a call end, without waiting for it. A result that was there first still arrives. One
  that didn't start stays as it is.
  """
  @spec stop(t(), Entry.call_id()) :: t()
  def stop(%__MODULE__{} = calls, id) do
    case calls.open do
      %{^id => %{status: :running, plugin: {pid, _plugin}} = open} ->
        :ok = Plugin.cancel(pid, id)
        put(calls, %{open | stop?: true})

      %{^id => %{status: :running} = open} ->
        close_fork(calls, open)

      _nothing_runs ->
        calls
    end
  end

  @doc "Keeps the result of a call until it is written."
  @spec finished(t(), OpenCall.t(), OpenCall.result()) :: t()
  def finished(%__MODULE__{} = calls, %OpenCall{} = open, {%Entry{}, _added} = result) do
    stop_timer(open)
    put(calls, %{open | status: :finished, result: result, timer: nil})
  end

  defp stop_timer(%OpenCall{timer: nil}), do: :ok
  defp stop_timer(%OpenCall{timer: timer}), do: Process.cancel_timer(timer)

  # Of forks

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
      worker = {pid, Process.monitor(pid)}
      branches = Names.whereis({:branches, line(calls)})
      open = %{open | status: :running, request: nil, line: name}
      {:ok, put(calls, %{open | worker: worker, branches: branches})}
    end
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
  Takes note that the fork of a call is gone. It is to be opened again if all forks of the
  line have gone at once: it isn't what broke then.
  """
  @spec fork_gone(t(), OpenCall.t()) :: {:again, t()} | :broke
  def fork_gone(%__MODULE__{} = calls, %OpenCall{branches: branches} = open) do
    if branches != nil and Process.alive?(branches),
      do: :broke,
      else: {:again, put(calls, %{open | status: :requested, worker: nil, branches: nil})}
  end

  # Asks it to end, and gives it a while.
  defp close_fork(calls, %{worker: {pid, _monitor}} = open) do
    fork = Names.via({:branch, Names.line(calls.session_id, open.line)})
    :ok = GenServer.cast(fork, {:close, {:cancelled, nil}})
    timer = open.timer || Process.send_after(self(), {:close_timeout, pid}, @close_timeout)
    put(calls, %{open | timer: timer, stop?: true})
  end

  @doc "Ends the fork of a call that didn't answer."
  @spec end_fork(t(), OpenCall.t()) :: t()
  def end_fork(%__MODULE__{} = calls, %OpenCall{worker: {pid, monitor}} = open) do
    Process.demonitor(monitor, [:flush])
    :ok = Branches.stop(pid)
    put(calls, %{open | worker: nil, timer: nil})
  end

  defp line(calls), do: Names.line(calls.session_id, calls.line)
end
