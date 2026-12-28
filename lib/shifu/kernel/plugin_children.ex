defmodule Shifu.Kernel.PluginChildren do
  @moduledoc """
  The processes one plugin brings along.

  It starts without any, `Shifu.Kernel.PluginStarter` adds them one by one. After too
  many crashes it gives up, and nobody starts it again.
  """

  use Supervisor, restart: :temporary

  alias Shifu.Kernel.Names
  alias Shifu.Plugin

  @doc "Starts the supervisor of the processes of a plugin."
  @spec start_link({Names.line(), Plugin.id()}) :: Supervisor.on_start()
  def start_link({line, plugin}),
    do: Supervisor.start_link(__MODULE__, [], name: Names.via({:plugin, line, plugin}))

  @impl Supervisor
  def init([]), do: Supervisor.init([], strategy: :one_for_one)
end
