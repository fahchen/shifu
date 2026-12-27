defmodule Shifu.Kernel.Plugins do
  @moduledoc """
  Holds what belongs to the processes of plugins in one Session.

  `Shifu.Kernel.PluginManager` comes first and adds a `Shifu.Kernel.PluginChildren`
  for each plugin that has processes. So they are ended before it, and in the
  reverse order of the plugins.
  """

  use Supervisor

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginManager

  @doc "Starts the supervisor of the Session with that ID."
  @spec start_link(String.t()) :: Supervisor.on_start()
  def start_link(session_id),
    do: Supervisor.start_link(__MODULE__, session_id, name: Names.via({:plugins, session_id}))

  @impl Supervisor
  def init(session_id),
    do: Supervisor.init([{PluginManager, session_id}], strategy: :one_for_one)
end
