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

  @impl Supervisor
  def init({:prepared, %Setup{id: id} = setup, opts}) do
    agent = [
      state: setup.state,
      tape: Tape.new(id, opts[:tape]),
      snapshot_every: opts[:snapshot_every],
      max_proposals: opts[:max_proposals],
      hibernate_after: @hibernate_after
    ]

    children = [
      # The function of each call goes through it, with the Session as of the request.
      {DynamicSupervisor,
       name: Names.via({:tool_runners, id}), hibernate_after: @hibernate_after},
      {Task.Supervisor, name: Names.via({:entry_pipelines, id})},
      {Agent, agent}
    ]

    core = %{
      id: :core,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }

    plugins =
      for {plugin, children} <- setup.children do
        spec = {PluginSupervisor, session_id: id, plugin: plugin, children: children}
        Supervisor.child_spec(spec, id: plugin)
      end

    Supervisor.init([core | plugins], strategy: :one_for_one)
  end
end
