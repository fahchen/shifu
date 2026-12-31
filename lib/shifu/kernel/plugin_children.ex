defmodule Shifu.Kernel.PluginChildren do
  @moduledoc """
  The processes one plugin brings along.

  It starts without any, its `Shifu.Kernel.Plugin` has them added one by one. After too
  many crashes it gives up, and nobody starts it again.

  While one of its processes starts, it answers nobody, not even who wants to end it. Then
  only `kill/1` helps.
  """

  use Supervisor, restart: :temporary

  alias Shifu.Kernel.Names
  alias Shifu.Plugin

  @doc "Starts the supervisor of the processes of a plugin."
  @spec start_link({Names.line(), Plugin.id()}) :: Supervisor.on_start()
  def start_link({line, plugin}),
    do: Supervisor.start_link(__MODULE__, [], name: Names.via({:plugin_children, line, plugin}))

  @impl Supervisor
  def init([]), do: Supervisor.init([], strategy: :one_for_one)

  @doc """
  Ends the processes in the reverse order, and returns once they are gone. Each may take as
  long as its child spec says. All of them together get `patience` milliseconds.
  """
  @spec stop(pid(), timeout()) :: :ok
  def stop(supervisor, patience \\ :infinity) do
    Supervisor.stop(supervisor, :shutdown, patience)
  catch
    :exit, {:timeout, _call} -> kill(supervisor)
    # It was gone already.
    :exit, _gone -> :ok
  end

  @doc "Ends the supervisor at once, whatever it is doing. Its processes end with it."
  @spec kill(pid()) :: :ok
  def kill(supervisor) do
    monitor = Process.monitor(supervisor)
    Process.exit(supervisor, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^supervisor, _reason} -> :ok
    end
  end
end
