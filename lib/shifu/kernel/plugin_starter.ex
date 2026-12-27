defmodule Shifu.Kernel.PluginStarter do
  @moduledoc """
  Starts the processes of plugins, one plugin after the other, and tells the agent.

  They may take their time, and may call the agent while they start. So neither the
  agent nor a supervisor of the Session waits for them: only this process does, and the
  supervisor of the plugin.

  What has become of them stands beside the name of this process, where an agent finds
  it that restarts. If this process breaks, the next one goes on with what is missing.
  That includes `:temporary` children that have ended, which no supervisor remembers.
  """

  use GenServer

  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Names
  alias Shifu.Plugin

  @typedoc "With the supervisor of the processes, or `:failed` if one of them didn't start."
  @type outcome :: {:started, pid()} | :failed

  @doc """
  Starts the process.

    * `:session_id` - the Session
    * `:plugins` - each plugin that has processes, with their specifications
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    id = Keyword.fetch!(opts, :session_id)
    plugins = Keyword.fetch!(opts, :plugins)
    GenServer.start_link(__MODULE__, {id, plugins}, name: Names.via({:plugins, id}, %{}))
  end

  @doc "Those that are done, whether they run or not."
  @spec done(String.t()) :: %{optional(Plugin.id()) => outcome()}
  def done(session_id) do
    case Names.lookup({:plugins, session_id}) do
      {_pid, done} -> done
      nil -> %{}
    end
  end

  @impl GenServer
  def init({id, plugins}), do: {:ok, id, {:continue, {:all, plugins}}}

  @impl GenServer
  def handle_continue({:all, plugins}, id) do
    # News for the agent if they aren't those that it knows.
    for {plugin, _children} <- plugins,
        supervisor = Names.whereis({:plugin, id, plugin}),
        do: cast(id, {:plugin, plugin, :restarted, supervisor})

    {:noreply, id, {:continue, plugins}}
  end

  def handle_continue([], id), do: {:noreply, id, :hibernate}

  def handle_continue([{plugin, children} | later], id) do
    case start(Names.whereis({:plugin, id, plugin}), children) do
      {:ok, supervisor} ->
        tell(id, plugin, {:started, supervisor}, {:plugin, plugin, :started, supervisor})

      {:error, reason} ->
        tell(id, plugin, :failed, {:plugin, plugin, :failed, Crash.without_args(reason)})
    end

    {:noreply, id, {:continue, later}}
  end

  defp start(nil, _children), do: {:error, :noproc}

  defp start(supervisor, children) do
    # The process before this one may have started some.
    there = for {id, _pid, _type, _modules} <- Supervisor.which_children(supervisor), do: id
    children |> Enum.reject(&(&1.id in there)) |> start_all(supervisor)
  catch
    # Those that were there crashed too often.
    :exit, {reason, _call} -> {:error, reason}
  end

  defp start_all([], supervisor), do: {:ok, supervisor}

  defp start_all([child | later], supervisor) do
    case Supervisor.start_child(supervisor, child) do
      # That is what the child itself answered, for instance because its name is taken.
      {:error, {:already_started, _pid} = reason} -> give_up(supervisor, reason)
      {:error, {reason, _child}} -> give_up(supervisor, reason)
      _started -> start_all(later, supervisor)
    end
  end

  # None of them without the others.
  defp give_up(supervisor, reason) do
    Supervisor.stop(supervisor, :shutdown)
    {:error, reason}
  catch
    :exit, _gone -> {:error, reason}
  end

  # First beside the name, then the message: an agent that starts in between finds it.
  defp tell(id, plugin, outcome, message) do
    _values = Registry.update_value(Shifu.Registry, {:plugins, id}, &Map.put(&1, plugin, outcome))
    cast(id, message)
  end

  defp cast(id, message), do: GenServer.cast(Names.via({:agent, id}), message)
end
