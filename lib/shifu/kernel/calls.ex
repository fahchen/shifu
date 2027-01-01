defmodule Shifu.Kernel.Calls do
  @moduledoc """
  The calls without an outcome, and who runs them.

  The `Shifu.Kernel.Plugin` of the plugin that brings a tool runs its calls. This module
  hands them over and says when one is to stop. What to do with a call is decided in
  `Shifu.Kernel.CallFlow`.

  All of this stays as it is while the Session is computed again: those who run a call go on,
  and what they say is kept here.

  What becomes of a call that is about a fork is for `Shifu.Kernel.ForkFlow`.
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.OpenCall
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.ToolCall
  alias Shifu.Session
  alias Shifu.Session.Call

  typed_structor do
    @typedoc """
      * `open` - every call without an outcome
      * `line` - the one the calls are of
      * `config` - has the tools
    """

    field :session_id, String.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :config, Config.t(), enforce: true
    field :open, %{optional(Entry.call_id()) => OpenCall.t()}, default: %{}
  end

  @doc "Changes an open call."
  @spec put(t(), OpenCall.t()) :: t()
  def put(%__MODULE__{} = calls, %OpenCall{} = open),
    do: %{calls | open: Map.put(calls.open, open.id, open)}

  @doc "Takes note that a call is tried once more. What the tries before show is too late."
  @spec retrying(t(), Entry.call_id(), pos_integer()) :: t()
  def retrying(%__MODULE__{open: open} = calls, id, try) when is_map_key(open, id),
    do: put_in(calls.open[id].try, try)

  # Its end is written already.
  def retrying(%__MODULE__{} = calls, _id, _try), do: calls

  @doc "Whether output of that try of a call is still to be shown."
  @spec shown?(t(), Entry.call_id(), pos_integer()) :: boolean()
  def shown?(%__MODULE__{open: open}, id, try) do
    case open do
      %{^id => %{status: :running, stop?: false, try: first}} -> try >= first
      _over -> false
    end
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

  defp close(calls, ids), do: %{calls | open: Map.drop(calls.open, ids)}

  # Of tools

  @doc """
  Has a call run by the plugin that brings its tool. It ends if `owner` does, the process of
  the Run that waits for it. It is `:unavailable` if the process of the plugin is
  gone, and nothing has happened then.
  """
  @spec run(t(), OpenCall.t(), Call.t(), Plugin.run_owner()) :: {:ok, t()} | :unavailable
  def run(%__MODULE__{config: config} = calls, %OpenCall{status: :requested} = open, call, owner) do
    plugin = Map.fetch!(config.brought_by, call.tool)

    case Names.whereis({:plugin, line(calls), plugin}) do
      nil ->
        :unavailable

      pid ->
        tool = Map.fetch!(config.tools, call.tool)
        failures = failures(config, call, open)
        job = ToolCall.job(tool, call.args, about(calls, open), failures)
        :ok = Plugin.run(pid, job, owner)
        request = if Config.again?(config, call), do: open.request
        open = %{open | status: :running, request: request, plugin: {pid, plugin}}
        {:ok, put(calls, %{open | try: failures + 1})}
    end
  end

  @doc """
  How often a call has failed. The process of the plugin knows of more failures than the Tape
  does, unless the thread broke in between.
  """
  @spec failures(Config.t(), Call.t(), OpenCall.t()) :: non_neg_integer()
  def failures(%Config{} = config, %Call{} = call, %OpenCall{failures: failures}),
    do: if(Config.resend?(config, call.tool), do: failures, else: max(failures, call.interrupted))

  @doc "Hands a running tool over to another Run."
  @spec transfer(t(), Entry.call_id(), Plugin.run_owner()) :: :ok
  def transfer(%__MODULE__{open: open}, id, owner) do
    {pid, _plugin} = open[id].plugin
    Plugin.transfer(pid, id, owner)
  end

  @doc "Takes note that a call has ended because the process of the Run is gone."
  @spec interrupted(t(), OpenCall.t()) :: t()
  def interrupted(%__MODULE__{} = calls, %OpenCall{} = open),
    do: put(calls, %{open | status: :interrupted})

  @doc "Has calls start again that were cut off, also those of a process before this one."
  @spec again(t(), [Entry.call_id()]) :: t()
  def again(%__MODULE__{open: open} = calls, ids) do
    for id <- ids, reduce: calls do
      calls ->
        call = Map.get(open, id, %OpenCall{id: id, status: :requested})
        put(calls, %{call | status: :requested, plugin: nil})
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

      _nothing_runs ->
        calls
    end
  end

  @doc "Keeps the result of a call until it is written."
  @spec finished(t(), OpenCall.t(), OpenCall.result()) :: t()
  def finished(%__MODULE__{} = calls, %OpenCall{} = open, {%Entry{}, _added} = result),
    do: put(calls, %{open | status: :finished, result: result})

  defp line(calls), do: Names.line(calls.session_id, calls.line)
end
