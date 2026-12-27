defmodule Shifu.Kernel.SessionSupervisor do
  @moduledoc """
  The processes of one Session.

      SessionSupervisor        one_for_one
      ├─ Agent                 coordinates the Session
      ├─ TapeWriter            reads and writes the Tape
      ├─ EntryPipelines        ask plugins about entries, and `init`
      ├─ Plugins               the processes that plugins bring along
      └─ ToolRunners           run calls

  They start in that order and end in the reverse one, so what is ended first is
  never needed by what is left. A process that breaks is started again alone, so
  calls and the processes of plugins go on when the agent does.

  All of them start at once. What takes a while, asking plugins above all, comes
  after that. So nobody who starts another Session waits for it, only who started
  this one.
  """

  use Supervisor, restart: :temporary

  require Logger

  alias Shifu.Kernel.Agent
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugins
  alias Shifu.Kernel.TapeWriter
  alias Shifu.Tape

  @defaults [
    plugins: [],
    tools: %{},
    snapshot_every: 100,
    max_proposals: 100,
    storage_timeout: 5_000
  ]
  @required [:id, :tape]

  # In milliseconds. What a Session has handled stays in the memory of a process until
  # that collects its garbage, which one without messages never does.
  @hibernate_after 15_000

  @typep prepared :: {:prepared, Config.t(), keyword()}

  @doc """
  Checks the options, as far as that can be done without asking a plugin.
  """
  @spec prepare(keyword()) :: {:ok, prepared()} | {:error, term()}
  def prepare(opts) do
    opts = Keyword.validate!(opts, @required ++ @defaults)
    id = Keyword.fetch!(opts, :id)
    _tape = Keyword.fetch!(opts, :tape)

    with :ok <- max_proposals(opts[:max_proposals]),
         :ok <- storage_timeout(opts[:storage_timeout]),
         {:ok, config} <- Config.new(opts[:plugins]) do
      if config.pipeline.propose == [], do: warn(id)
      {:ok, {:prepared, config, opts}}
    end
  end

  defp max_proposals(max) when max == :infinity or (is_integer(max) and max > 0), do: :ok
  defp max_proposals(other), do: {:error, {:invalid_option, {:max_proposals, other}}}

  defp storage_timeout(ms) when ms == :infinity or (is_integer(ms) and ms > 0), do: :ok
  defp storage_timeout(other), do: {:error, {:invalid_option, {:storage_timeout, other}}}

  # That may be what somebody wants, but more likely a plugin is missing.
  defp warn(id) do
    Logger.warning(
      "no plugin of the shifu Session #{id} has a propose/1: " <>
        "it records what it is sent, and does nothing by itself"
    )
  end

  @doc """
  Starts a Session under `Shifu.Sessions`, and waits until its plugins have said what
  they bring. See `Shifu.start_session/1`.
  """
  @spec start(prepared()) :: {:ok, pid()} | {:error, term()}
  def start(prepared),
    do: start(prepared, &DynamicSupervisor.start_child(Shifu.Sessions, {__MODULE__, &1}))

  # Waits for a Session of the same ID that is closing, and then for init.
  defp start({:prepared, config, opts} = prepared, start_tree) do
    waiter = Process.alias()

    case start_tree.({:prepared, config, Keyword.put(opts, :waiter, waiter)}) do
      {:error, {:already_started, pid}} = error ->
        if running?(pid),
          do: await(error, waiter),
          else: start(prepared, start_tree)

      result ->
        await(result, waiter)
    end
  end

  # One that is closing answers nothing, and this returns once it is gone.
  defp running?(pid) do
    _children = Supervisor.count_children(pid)
    true
  catch
    :exit, _closed -> false
  end

  @doc """
  Ends a Session of `Shifu.Sessions`, in the process that asks for that, so no other
  Session waits for it.
  """
  @spec close(String.t()) :: :ok | {:error, :not_found}
  def close(id) do
    pid = Names.whereis({:session, id})

    if pid != nil and List.keymember?(DynamicSupervisor.which_children(Shifu.Sessions), pid, 1),
      do: stop(pid),
      else: {:error, :not_found}
  end

  defp stop(pid) do
    Supervisor.stop(pid, :shutdown)
  catch
    # Somebody else closed it at the same time.
    :exit, _gone -> :ok
  end

  @doc """
  Starts the processes of a Session.

  With the options of `Shifu.start_session/1`, for a supervisor of the application,
  it waits as `start/1` does, and that supervisor with it.
  """
  @spec start_link(prepared() | keyword()) :: Supervisor.on_start() | {:error, term()}
  def start_link({:prepared, _config, opts} = prepared),
    do: Supervisor.start_link(__MODULE__, prepared, name: Names.via({:session, opts[:id]}))

  def start_link(opts) do
    with {:ok, prepared} <- prepare(opts), do: start(prepared, &start_link/1)
  end

  # The agent answers through the alias, also one that started again. A Session that
  # can't start ends itself.
  defp await({:ok, pid}, waiter) do
    monitor = Process.monitor(pid)

    receive do
      {^waiter, :ok} ->
        Process.demonitor(monitor, [:flush])
        Process.unalias(waiter)
        {:ok, pid}

      {^waiter, {:error, reason}} ->
        Process.unalias(waiter)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _ended} -> {:error, reason}
        end

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        Process.unalias(waiter)
        {:error, reason}
    end
  end

  defp await(error, waiter) do
    Process.unalias(waiter)
    error
  end

  @impl Supervisor
  def init({:prepared, config, opts}) do
    id = opts[:id]

    agent = [
      id: id,
      config: config,
      tools: opts[:tools],
      storage_timeout: opts[:storage_timeout],
      snapshot_every: opts[:snapshot_every],
      max_proposals: opts[:max_proposals],
      waiter: opts[:waiter],
      hibernate_after: @hibernate_after
    ]

    writer = [id: id, tape: Tape.new(id, opts[:tape]), hibernate_after: @hibernate_after]
    tool_runners = [name: Names.via({:tool_runners, id}), hibernate_after: @hibernate_after]

    children = [
      {Agent, agent},
      {TapeWriter, writer},
      Supervisor.child_spec({Task.Supervisor, name: Names.via({:entry_pipelines, id})},
        id: :entry_pipelines
      ),
      {Plugins, id},
      # The function of each call goes through it, with the Session as of the request.
      Supervisor.child_spec({DynamicSupervisor, tool_runners}, id: :tool_runners)
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
