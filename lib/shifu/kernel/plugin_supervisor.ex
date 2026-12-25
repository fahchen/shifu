defmodule Shifu.Kernel.PluginSupervisor do
  @moduledoc """
  The processes one plugin brings along.

  After too many crashes this supervisor gives up, and the application is told.
  """

  use Supervisor, restart: :temporary

  alias Shifu.Kernel.Names

  @doc "Starts the `:children` of `:plugin`."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    id = Keyword.fetch!(opts, :session_id)
    plugin = Keyword.fetch!(opts, :plugin)
    children = Keyword.fetch!(opts, :children)

    with {:ok, pid} <-
           Supervisor.start_link(__MODULE__, children, name: Names.via({:plugin, id, plugin})) do
      GenServer.cast(Names.via({:agent, id}), {:plugin_started, plugin})
      {:ok, pid}
    end
  end

  @impl Supervisor
  def init(children), do: Supervisor.init(children, strategy: :one_for_one)
end
