defmodule Shifu do
  @moduledoc """
  Event-sourced agent runtime.

  Every fact about a Session is an entry on its Tape, and the Session is what
  you get by applying those entries in order. Three layers build on that:

    * the kernel writes entries, runs calls and recovers them after a crash
    * a loop plugin decides when to ask the model and when a Run is over
    * the application adds pausing, approval and the like

  This module is what an application uses. Plugins and the tools they bring are
  written against `Shifu.Plugin` and `Shifu.Tool`, storage against `Shifu.Tape`.

      {:ok, agent} =
        Shifu.start_session(
          id: "s_1",
          tape: {Shifu.Tape.Memory, server: MyApp.Tapes},
          plugins: [MyApp.Approval, {MyApp.Files, root: "/srv/app"}, MyApp.Loop]
        )

      :ok = Shifu.subscribe(agent)
      :ok = Shifu.send_input(agent, "m_1", "Where is this function defined?")

  ## Answers

  Whatever writes to the Tape answers with a `t:reply/0`. `:ok` means that it is
  written. After an `{:error, reason}` it may or may not be: send the same thing
  under the same ID again, it is never written twice. `{:rejected, reason}` is
  final.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginTask
  alias Shifu.Kernel.SessionSupervisor
  alias Shifu.Tool.Context

  # Between two tries to reach a Session that restarts.
  @pause 50

  @typedoc """
  The registered name of the process that owns a Session.

  It is a name and not a pid, because the process may restart while the
  processes that talk to it live on.
  """
  @type agent :: GenServer.name()

  @type reply :: :ok | {:rejected, reason :: term()} | {:error, reason :: term()}

  @type option ::
          {:id, String.t()}
          | {:tape, Shifu.Tape.spec()}
          | {:plugins, [Shifu.Plugin.spec()]}
          | {:tools, %{optional(String.t()) => module()}}
          | {:snapshot_every, pos_integer()}
          | {:recover_timeout, timeout()}
          | {:cancel_timeout, timeout()}

  @doc """
  Starts a Session, or continues the one that is on the Tape.

  ## Options

    * `:id` - names the Session. Required.
    * `:tape` - where the entries are stored, see `Shifu.Tape`. Required.
    * `:plugins` - in the order they are asked, see `Shifu.Plugin` for the options
      each of them has
    * `:tools` - which plugin a tool is from if several bring one of that name, as
      `%{"search" => MyApp.Search}`. Without it such a Session doesn't start.
    * `:snapshot_every` - number of entries between two snapshots, 100 by default
    * `:recover_timeout`, `:cancel_timeout` - how long a tool may take for
      these functions, in milliseconds. 15 and 5 seconds by default. After that
      the answer counts as `:unknown`. For `run` the tool itself has a limit.

  The Session runs under a supervisor of Shifu and isn't linked to the caller.
  If it keeps crashing it is given up, and has to be started again. To have it
  under a supervisor of your own, add `{Shifu, options}` there instead.
  """
  @spec start_session([option()]) :: {:ok, agent()} | {:error, term()}
  def start_session(opts) do
    with {:ok, prepared} <- SessionSupervisor.prepare(opts),
         {:ok, _pid} <-
           DynamicSupervisor.start_child(Shifu.Sessions, {SessionSupervisor, prepared}),
         do: {:ok, agent(opts[:id])}
  end

  @doc "The child specification of a Session, for a supervisor of your own."
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts),
    do: Supervisor.child_spec({SessionSupervisor, opts}, id: {__MODULE__, opts[:id]})

  @doc """
  Ends the processes of a Session that `start_session/1` started.

  Its Tape stays. This is not a stop: a Run that is open goes on when the
  Session is started again.
  """
  @spec close_session(String.t()) :: :ok | {:error, :not_found}
  def close_session(id) do
    case Names.whereis({:session, id}) do
      nil -> {:error, :not_found}
      pid -> DynamicSupervisor.terminate_child(Shifu.Sessions, pid)
    end
  end

  @doc "The name to reach a Session by, whether it is running or not."
  @spec agent(String.t()) :: agent()
  def agent(id), do: Names.via({:agent, id})

  @doc "Sends an input. It opens a Run if there is none."
  @spec send_input(agent(), input_id :: term(), content :: term()) :: reply()
  def send_input(agent, input_id, content),
    do: call(agent, {:take, Entry.input_received(input_id, content)})

  @doc """
  Writes a custom entry, for the plugins to act on.

      Shifu.append(agent, "a_1", Shifu.Entry.custom("approved", %{source: {3, 1}}))
  """
  @spec append(agent(), entry_id :: term(), Entry.t()) :: reply()
  def append(agent, entry_id, %Entry{type: :custom} = entry),
    do: call(agent, {:take, put_in(entry.data.entry_id, entry_id)})

  @doc """
  Stops the open Run, or one call.

  Answers once the stop is on the Tape. From then on no new call starts, and the
  ones it covers are cancelled one by one. One that finishes first keeps its
  result, unless its tool gives it up, see
  `Shifu.Tool`. No plugin can prevent a stop. Stopping the
  Run leaves calls in the background alone. An input after the stop starts the
  next Run.
  """
  @spec stop(agent(), stop_id :: term(), Entry.target()) :: reply()
  def stop(agent, stop_id, target),
    do: call(agent, {:stop, Entry.stop_requested(target, stop_id)})

  @doc """
  Moves a foreground call to the background. The call itself just goes on.

  The metadata is merged with that of the call.

  A tool does the same for the call it runs with `background(context, meta, fun)`.
  The Run no longer waits for it then, and what the function returns is the result:

      run: fn args, context ->
        Shifu.background(context, %{note: "The tests are running."}, fn ->
          MyApp.Tests.run(args)
        end)
      end

  If the call has been stopped by then, the function doesn't run.
  """
  @spec background(agent(), Entry.call_id(), map()) :: reply()
  @spec background(Context.t(), map(), (-> result)) :: result | {:error, :stopped}
        when result: term()
  def background(agent, call_id, meta \\ %{})

  def background(%Context{} = context, meta, fun) when is_map(meta) and is_function(fun, 0) do
    case background(context.agent, context.call_id, meta) do
      {:rejected, reason} when reason in [:stopping, :not_open] ->
        {:error, :stopped}

      {:error, _nobody_knows} ->
        Process.sleep(@pause)
        background(context, meta, fun)

      _in_the_background_or_kept_in_the_foreground ->
        fun.()
    end
  end

  def background(agent, call_id, meta) when is_map(meta),
    do: call(agent, {:background, call_id, meta})

  @doc """
  Reports the outcome of a call.

  For work that goes on outside of this node, or when the application found out
  what became of a call whose outcome is unknown. The first outcome counts.
  """
  @spec finish(agent(), Entry.call_id(), outcome) :: reply()
        when outcome: {:ok, term()} | {:error, term()} | :cancelled | :unknown
  def finish(agent, call_id, outcome), do: call(agent, {:finish, call_id, outcome})

  @doc """
  Has a call run again whose outcome is unknown.

  Plugins are asked first and may hold it.
  """
  @spec retry(agent(), Entry.call_id()) :: reply()
  def retry(agent, call_id), do: call(agent, {:retry, call_id})

  @doc "Has the plugins asked again what to do next."
  @spec ask_again(agent()) :: :ok | {:error, term()}
  def ask_again(agent), do: call(agent, :ask_again)

  @doc """
  What the Session is doing.

    * `state` - `:ready`, or `:rebuilding` as long as the Tape can't be read. The
      other keys are only there when it is `:ready`.
    * `position` - of the last entry
    * `behind` - how many entries the plugins have not seen yet, for instance after
      a restart. Their `assigns` are older by that.
    * `run` - the open Run, or `nil`
    * `calls` - what is not finished, in the background too
    * `held` - calls that a plugin holds, with the reason
    * `unknown` - calls whose outcome nobody can tell, with what happened: they
      crashed, took too long, said so themselves or were cut off by a restart. The
      Run waits until `finish/3`, `retry/2` or `stop/3` settles them.
    * `retrying` - calls that would run again if a plugin didn't hold them, with
      the reason
    * `wait` - what the plugins wait for
    * `broken` - the plugin that broke last and holds everything up, and the ones
      that are skipped, as `t:Shifu.PluginCrash.t/0`
    * `assigns` - what the plugins share
  """
  @spec status(agent()) :: map() | {:error, term()}
  def status(agent), do: call(agent, :status)

  @doc """
  Sends what happens in the Session to the calling process.

    * `{:shifu, id, {:entry, entry}}` for each entry from position `from` on, once
      and in order
    * `{:shifu, id, {:notice, notice}}` for what is not on the Tape. A notice that
      is missed is gone, `status/1` shows what still matters.

  The process that owns the Session forgets its subscribers when it restarts.
  Monitor it, and subscribe again from the position after the last entry you
  got.

  ## Notices

    * `{:plugin_crashed, crash}` - see `Shifu.PluginCrash`
    * `{:unknown_outcome, call_id, reason}` - the application has to decide, see
      `status/1`
    * `{:invalid_result, call_id, result}` - a tool returned something it may
      not. What the call did is unknown.
    * `{:late_result, call_id, result}` - it came after the call had its outcome,
      and is not on the Tape
    * `{:unchecked_result, call_id, result}` - a plugin crashed on it, and then the
      call was stopped. The Tape says that there was a result, but not which.
    * `{:output, call_id, chunk}` - what a tool streams
    * `{:plugin_processes_stopped, plugin}` - they crashed too often
    * `{:too_many_steps, number}` - plugins keep proposing entries without
      anything else happening. They are asked again after the next message.
  """
  @spec subscribe(agent(), Entry.position()) :: :ok | {:error, term()}
  def subscribe(agent, from \\ 1) when is_integer(from) and from > 0,
    do: call(agent, {:subscribe, self(), from})

  # Without an answer nobody knows what happened, which is not the caller's crash.
  defp call(agent, request) do
    if PluginTask.inside?(),
      do: raise("a plugin can't call a Session from a callback: the Session waits for it")

    GenServer.call(agent, request)
  catch
    :exit, reason -> {:error, {:no_reply, reason}}
  end
end
