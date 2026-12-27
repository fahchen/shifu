defmodule Shifu.Kernel.PluginSupervisor do
  @moduledoc """
  The processes one plugin brings along.

  It starts without them, `Shifu.Kernel.PluginStarter` adds them. After too many
  crashes this supervisor gives up, and the application is told.
  """

  use Supervisor, restart: :temporary

  alias Shifu.Kernel.Names

  @doc "Starts the supervisor for `:plugin` of the Session `:session_id`."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    name = {:plugin, Keyword.fetch!(opts, :session_id), Keyword.fetch!(opts, :plugin)}
    Supervisor.start_link(__MODULE__, nil, name: Names.via(name))
  end

  @impl Supervisor
  def init(_opts), do: Supervisor.init([], strategy: :one_for_one)
end
