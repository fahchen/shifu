defmodule Shifu.Kernel.SessionSupervisor do
  @moduledoc """
  The processes of one Session.

      SessionSupervisor        one_for_one
      ├─ CoreSupervisor        rest_for_one
      │   ├─ DynamicSupervisor     runs calls
      │   ├─ Task.Supervisor       runs rounds of plugins
      │   └─ Agent
      ├─ PluginSupervisor      temporary, one for each plugin that has processes
      └─ PluginStarter         starts the processes of plugins

  Workers come before the agent, so they go on when it restarts.

  Plugins stand beside the core and not behind it. A plugin whose processes
  keep crashing can't take the Session down, and they live on when the agent
  restarts.

  Their supervisors start empty, and the starter adds the processes once the Session is
  there. So starting a Session never waits for them. Until all of them have started, or
  failed to, the agent only takes what it is sent and ends what is stopped: no plugin is
  asked what to do next, and no tool runs that may need one of them.

  All Sessions of `Shifu.start_session/1` are under one supervisor, which does one
  thing at a time. Ending a Session may take a while, so that is not left to it, see
  `close/1`.
  """

  use Supervisor, restart: :temporary

  require Logger

  alias Shifu.Kernel.Agent
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginStarter
  alias Shifu.Kernel.PluginSupervisor
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.Turns
  alias Shifu.Tape

  @defaults [
    plugins: [],
    tools: %{},
    snapshot_every: 100,
    max_proposals: 100
  ]
  @required [:id, :tape]

  # In milliseconds. What a Session has handled stays in the memory of a process until
  # that collects its garbage, which one without messages never does.
  @hibernate_after 15_000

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

  If one of that ID is just being closed, this waits until it is gone.
  """
  @spec start(prepared()) :: DynamicSupervisor.on_start_child()
  def start({:prepared, setup, _opts} = prepared) do
    Turns.run(setup.id, fn ->
      DynamicSupervisor.start_child(Shifu.Sessions, {__MODULE__, prepared})
    end)
  end

  @doc """
  Ends the Session of that ID if `start/1` started it, and waits until it is gone.

  A tool that traps exits may take a while to end.
  """
  @spec close(String.t()) :: :ok | {:error, :not_found}
  def close(id) do
    Turns.run(id, fn ->
      session = Names.whereis({:session, id})
      if session && ours?(session), do: stop(session), else: {:error, :not_found}
    end)
  end

  defp ours?(session),
    do: Process.info(session, :parent) == {:parent, Process.whereis(Shifu.Sessions)}

  defp stop(session) do
    Supervisor.stop(session, :shutdown)
  catch
    # It broke meanwhile, so it is gone as well.
    :exit, _reason -> :ok
  end

  @impl Supervisor
  def init({:prepared, %Setup{id: id} = setup, opts}) do
    agent = [
      state: setup.state,
      tape: Tape.new(id, opts[:tape]),
      with_processes: Enum.map(setup.children, &elem(&1, 0)),
      snapshot_every: opts[:snapshot_every],
      max_proposals: opts[:max_proposals],
      hibernate_after: @hibernate_after
    ]

    children = [
      # The function of each call goes through it, with the Session as of the request.
      {DynamicSupervisor, name: Names.via({:workers, id}), hibernate_after: @hibernate_after},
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

  defp plugins(%Setup{children: []}), do: []

  defp plugins(%Setup{id: id, children: plugins}) do
    supervisors =
      for {plugin, _children} <- plugins do
        spec = {PluginSupervisor, session_id: id, plugin: plugin}
        Supervisor.child_spec(spec, id: plugin)
      end

    Enum.concat(supervisors, [{PluginStarter, session_id: id, plugins: plugins}])
  end
end
