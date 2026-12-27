defmodule Shifu.Kernel.Plugins do
  @moduledoc """
  Holds what belongs to the processes of plugins in one Session.

  `Shifu.Kernel.PluginManager` comes first and adds a `Shifu.Kernel.PluginChildren`
  for each plugin that has processes. So they are ended before it, and in the
  reverse order of the plugins.
  """

  use Supervisor

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.PluginManager

  @doc """
  Starts the supervisor of the Session with that ID, for a manager that takes the same
  argument.
  """
  @spec start_link({String.t(), (-> PluginList.given() | nil)}) :: Supervisor.on_start()
  def start_link({session_id, _given} = arg),
    do: Supervisor.start_link(__MODULE__, arg, name: Names.via({:plugins, session_id}))

  @impl Supervisor
  def init(arg), do: Supervisor.init([{PluginManager, arg}], strategy: :one_for_one)
end
