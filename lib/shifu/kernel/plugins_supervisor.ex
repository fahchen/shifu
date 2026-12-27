defmodule Shifu.Kernel.PluginsSupervisor do
  @moduledoc """
  All processes that the plugins of a Session bring along.

      PluginsSupervisor        one_for_one
      ├─ PluginSupervisor      temporary, one for each plugin that has processes
      └─ PluginStarter         starts the processes of plugins

  The supervisors of the plugins start empty, and the starter adds the processes once
  the Session is there. So starting a Session never waits for them.

  One plugin that is given up doesn't count here. If this supervisor breaks itself, the
  processes of all plugins start anew, also of those that were given up.
  """

  use Supervisor

  alias Shifu.Kernel.PluginStarter
  alias Shifu.Kernel.PluginSupervisor

  @doc "Starts it for the Session `:session_id`. `:plugins` has each with its children."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl Supervisor
  def init(opts) do
    id = Keyword.fetch!(opts, :session_id)

    supervisors =
      for {plugin, _children} <- Keyword.fetch!(opts, :plugins) do
        spec = {PluginSupervisor, session_id: id, plugin: plugin}
        Supervisor.child_spec(spec, id: plugin)
      end

    Supervisor.init(Enum.concat(supervisors, [{PluginStarter, opts}]), strategy: :one_for_one)
  end
end
