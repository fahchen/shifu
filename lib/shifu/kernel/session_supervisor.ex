defmodule Shifu.Kernel.SessionSupervisor do
  @moduledoc """
  The processes of one Session.

      SessionSupervisor        one_for_one
      ├─ CoreSupervisor        rest_for_one
      │   ├─ DynamicSupervisor     the workers that run calls
      │   └─ Agent
      └─ PluginSupervisor      temporary, one for each plugin that has processes

  Workers come before the agent, so they go on when it restarts.

  Plugins stand beside the core and not behind it. A plugin whose processes
  keep crashing can't take the Session down, and they live on when the agent
  restarts.
  """

  use Supervisor, restart: :temporary

  alias Shifu.Kernel.Agent
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginSupervisor
  alias Shifu.Kernel.State
  alias Shifu.Tape

  @defaults [
    plugins: [],
    executors: %{},
    snapshot_every: 100,
    recover_timeout: 15_000,
    cancel_timeout: 5_000
  ]
  @required [:id, :tape]

  @doc "Starts a Session. See `Shifu.start_session/1` for the options."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    opts = Keyword.validate!(opts, @required ++ @defaults)
    id = Keyword.fetch!(opts, :id)

    with {:ok, config} <- Config.new(opts[:plugins], opts[:executors]),
         {:ok, state} <- State.new(config, id),
         {:ok, plugins} <- plugin_children(config, id) do
      agent = [
        state: state,
        tape: Tape.new(id, Keyword.fetch!(opts, :tape)),
        snapshot_every: opts[:snapshot_every],
        timeouts: %{recover: opts[:recover_timeout], cancel: opts[:cancel_timeout]}
      ]

      Supervisor.start_link(__MODULE__, {agent, plugins}, name: Names.via({:session, id}))
    end
  end

  @impl Supervisor
  def init({agent, plugins}) do
    workers = {DynamicSupervisor, name: Names.via({:workers, agent[:state].session.id})}

    core = %{
      id: :core,
      type: :supervisor,
      start: {Supervisor, :start_link, [[workers, {Agent, agent}], [strategy: :rest_for_one]]}
    }

    Supervisor.init([core | plugins], strategy: :one_for_one)
  end

  defp plugin_children(config, id) do
    children =
      config.plugins
      |> Enum.filter(&function_exported?(&1.module, :child_specs, 2))
      |> Enum.map(&plugin_child(&1, id))

    case Enum.find(children, &match?({:error, _crash}, &1)) do
      nil -> {:ok, children}
      error -> error
    end
  end

  defp plugin_child(plugin, id) do
    case PluginConfig.call(plugin, :child_specs, [Names.via({:agent, id}), plugin.opts]) do
      {:ok, children} ->
        spec = {PluginSupervisor, session_id: id, plugin: plugin.module, children: children}
        Supervisor.child_spec(spec, id: plugin.module)

      {:crash, crash} ->
        {:error, crash}
    end
  end
end
