defmodule Shifu do
  @moduledoc """
  Event-sourced agent runtime.

  Every fact about a Session is an entry on its Tape, and the Session is what
  you get by applying those entries in order. Three layers build on that:

    * the kernel writes entries, runs calls and recovers them after a crash
    * a loop plugin decides when to ask the model and when a Run is over
    * the application adds pausing, approval and the like

  This module is what an application uses. Plugins and executors are written
  against `Shifu.Plugin` and `Shifu.Executor`, storage against `Shifu.Tape`.

      {:ok, agent} =
        Shifu.start_session(
          id: "s_1",
          tape: {Shifu.Tape.Memory, server: MyApp.Tapes},
          plugins: [MyApp.Approval, MyApp.Loop],
          executors: %{"search" => MyApp.Search}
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
  alias Shifu.Kernel.SessionSupervisor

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
          | {:executors, %{optional(String.t()) => Shifu.Executor.spec()}}
          | {:snapshot_every, pos_integer()}

  @doc """
  Starts a Session, or continues the one that is on the Tape.

  ## Options

    * `:id` - names the Session. Required.
    * `:tape` - where the entries are stored, see `Shifu.Tape`. Required.
    * `:plugins` - in the order they are asked. With `on_crash: :skip` among the
      options of a plugin, the Session goes on without it once it breaks. That
      is refused for a plugin that checks entries.
    * `:executors` - by the name that calls use. They win over the ones that
      plugins bring.
    * `:snapshot_every` - number of entries between two snapshots, 100 by default

  The Session runs under a supervisor of Shifu and isn't linked to the caller.
  If it keeps crashing it is given up, and has to be started again. To have it
  under a supervisor of your own, add `{Shifu, options}` there instead.
  """
  @spec start_session([option()]) :: {:ok, agent()} | {:error, term()}
  def start_session(opts) do
    with {:ok, _pid} <- DynamicSupervisor.start_child(Shifu.Sessions, child_spec(opts)),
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

  @doc "Has the plugins asked again what to do next."
  @spec ask_again(agent()) :: :ok | {:error, term()}
  def ask_again(agent), do: call(agent, :ask_again)

  @doc """
  What the Session is doing.

    * `state` - `:ready`, or `:rebuilding` as long as the Tape can't be read. The
      other keys are only there when it is `:ready`.
    * `position` - of the last entry
    * `run` - the open Run, or `nil`
    * `calls` - what is not finished, in the background too
    * `held` - calls that a plugin holds, with the reason
    * `wait` - what the plugins wait for
    * `broken` - plugins that broke, as `t:Shifu.PluginCrash.t/0`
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
    * `{:plugin_processes_stopped, plugin}` - they crashed too often
    * `{:too_many_steps, number}` - plugins keep proposing entries without
      anything else happening. They are asked again after the next message.
  """
  @spec subscribe(agent(), Entry.position()) :: :ok | {:error, term()}
  def subscribe(agent, from \\ 1) when is_integer(from) and from > 0,
    do: call(agent, {:subscribe, self(), from})

  # Without an answer nobody knows what happened, which is not the caller's crash.
  defp call(agent, request) do
    GenServer.call(agent, request)
  catch
    :exit, reason -> {:error, {:no_reply, reason}}
  end
end
