defmodule Shifu.Kernel.Plugins do
  @moduledoc """
  Holds what belongs to the processes of plugins of one line of a Session.

  `Shifu.Kernel.PluginManager` comes first and adds a `Shifu.Kernel.PluginChildren`
  for each plugin that has processes. So they are ended before it, and in the
  reverse order of the plugins. Last comes the `Shifu.Kernel.PluginStarter` of the plugin
  whose processes are being started, so it is ended first.
  """

  use Supervisor

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginManager

  @doc """
  Starts the supervisor of a line, for a manager that takes the same argument.
  """
  @spec start_link(PluginManager.arg()) :: Supervisor.on_start()
  def start_link(arg),
    do:
      Supervisor.start_link(__MODULE__, arg,
        name: Names.via({:plugins, PluginManager.line_of(arg)})
      )

  @impl Supervisor
  def init(arg), do: Supervisor.init([{PluginManager, arg}], strategy: :one_for_one)
end
