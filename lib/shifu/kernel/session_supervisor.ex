defmodule Shifu.Kernel.SessionSupervisor do
  @moduledoc """
  The processes of one Session.

      SessionSupervisor        one_for_one
      ├─ CoreSupervisor        rest_for_one
      │   ├─ DynamicSupervisor     runs calls
      │   ├─ Task.Supervisor       runs rounds of plugins
      │   └─ Agent
      └─ PluginSupervisor      temporary, one for each plugin that has processes

  Workers come before the agent, so they go on when it restarts.

  Plugins stand beside the core and not behind it. A plugin whose processes
  keep crashing can't take the Session down, and they live on when the agent
  restarts.

  All Sessions of `Shifu.start_session/1` are under one supervisor, which does one
  thing at a time. So nothing that a plugin or a tool may draw out is left to it, see
  `start/1` and `close/1`.
  """

  use Supervisor, restart: :temporary

  require Logger

  alias Shifu.Kernel.Agent
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginSupervisor
  alias Shifu.Kernel.Setup
  alias Shifu.Tape

  @defaults [
    plugins: [],
    tools: %{},
    snapshot_every: 100,
    max_proposals: 100
  ]
  @required [:id, :tape]

  @typep prepared :: {:prepared, Setup.t(), keyword()}

  @doc """
  Checks the options and asks the plugins what they bring.

  Whoever starts the Session does that first, because plugins may take a while.
  """
  @spec prepare(keyword()) :: {:ok, prepared()} | {:error, term()}
  def prepare(opts) do
    opts = Keyword.validate!(opts, @required ++ @defaults)
    _tape = Keyword.fetch!(opts, :tape)

    with :ok <- max_proposals(opts[:max_proposals]),
         {:ok, setup} <- Setup.new(opts) do
      if setup.state.config.pipeline.propose == [], do: warn(setup.id)
      {:ok, {:prepared, setup, opts}}
    end
  end

  defp max_proposals(max) when max == :infinity or (is_integer(max) and max > 0), do: :ok
  defp max_proposals(other), do: {:error, {:invalid_option, {:max_proposals, other}}}

  # That may be what somebody wants, but more likely a plugin is missing.
  defp warn(id) do
    Logger.warning(
      "no plugin of the shifu Session #{id} has a propose/1: " <>
        "it records what it is sent, and does nothing by itself"
    )
  end

  @doc "Starts a Session. See `Shifu.start_session/1` for the options."
  @spec start_link(prepared() | keyword()) :: Supervisor.on_start() | {:error, term()}
  def start_link({:prepared, setup, _opts} = prepared),
    do: Supervisor.start_link(__MODULE__, prepared, name: Names.via({:session, setup.id}))

  def start_link(opts), do: with({:ok, prepared} <- prepare(opts), do: start_link(prepared))

  @doc """
  Starts a Session that has no supervisor of its own.

  The processes of plugins start last, under the supervisor of the Session. One that
  takes its time to start holds up nobody but the caller.
  """
  @spec start(prepared()) :: DynamicSupervisor.on_start_child()
  def start({:prepared, setup, opts}) do
    core = {:prepared, %{setup | children: []}, opts}

    # Not in the calling process, which may be killed when only some of them are there.
    task =
      Task.Supervisor.async_nolink(Shifu.Setups, fn ->
        with {:ok, session} <- DynamicSupervisor.start_child(Shifu.Sessions, {__MODULE__, core}),
             do: start_plugins(session, plugins(setup))
      end)

    Task.await(task, :infinity)
  end

  defp start_plugins(session, []), do: {:ok, session}

  defp start_plugins(session, [spec | specs]) do
    case Supervisor.start_child(session, spec) do
      {:ok, _pid} ->
        start_plugins(session, specs)

      {:error, {reason, _child}} ->
        close(session)
        # As from a supervisor that starts it with the others.
        {:error, {:shutdown, {:failed_to_start_child, spec.id, reason}}}
    end
  catch
    # Somebody has closed it meanwhile.
    :exit, {reason, _call} -> {:error, reason}
  end

  @doc """
  Ends a Session that `start/1` started, and waits until it is gone.

  A tool that traps exits may take a while to end.
  """
  @spec close(pid()) :: :ok | {:error, :not_found}
  def close(session) do
    if Process.info(session, :parent) == {:parent, Process.whereis(Shifu.Sessions)},
      do: Supervisor.stop(session, :shutdown),
      else: {:error, :not_found}
  catch
    # It ended by itself, or somebody else was faster.
    :exit, _reason -> {:error, :not_found}
  end

  @impl Supervisor
  def init({:prepared, %Setup{id: id} = setup, opts}) do
    agent = [
      state: setup.state,
      tape: Tape.new(id, opts[:tape]),
      snapshot_every: opts[:snapshot_every],
      max_proposals: opts[:max_proposals]
    ]

    children = [
      {DynamicSupervisor, name: Names.via({:workers, id})},
      {Task.Supervisor, name: Names.via({:rounds, id})},
      {Agent, agent}
    ]

    core = %{
      id: :core,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }

    Supervisor.init([core | plugins(setup)], strategy: :one_for_one)
  end

  defp plugins(%Setup{id: id, children: all}) do
    for {plugin, children} <- all do
      spec = {PluginSupervisor, session_id: id, plugin: plugin, children: children}
      Supervisor.child_spec(spec, id: plugin)
    end
  end
end
