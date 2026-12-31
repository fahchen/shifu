defmodule Shifu.Kernel.Plugins do
  @moduledoc """
  Holds what belongs to the plugins of one line of a Session: a `Shifu.Kernel.Plugin` for
  each of them, and a `Shifu.Kernel.PluginChildren` for each that has processes.

  None of them is started again from here. The limit of a supervisor is for all it holds
  together, so one plugin that keeps breaking would take the others with it. The line
  watches each `Shifu.Kernel.Plugin` instead, see `Shifu.Kernel.LinePlugins`.

  A supervisor that is closing answers nobody, and the line must not wait for one that
  waits for a process of a plugin. So the line has a task ask this supervisor, and goes on.
  """

  use DynamicSupervisor

  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.PluginChildren

  # In milliseconds, for what somebody has left behind to end.
  @patience 5_000

  @doc "Starts the supervisor of a line."
  @spec start_link(Names.line()) :: Supervisor.on_start()
  def start_link(line),
    do: DynamicSupervisor.start_link(__MODULE__, line, name: name(line))

  @impl DynamicSupervisor
  def init(line) do
    # The line is there first, and waits for this one.
    :ok = GenServer.cast(Names.via({:branch, line}), :plugins_supervised)
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc """
  Ends what a `Shifu.Kernel.Plugin` that was killed has left running in tasks. Doesn't wait
  for that.
  """
  @spec end_tasks(Names.line()) :: :ok
  def end_tasks(line) do
    {:ok, _pid} = Task.start(fn -> answer(fn -> end_orphans(line) end) end)
    :ok
  end

  defp end_orphans(line) do
    for tasks <- [:workers, :entry_pipelines],
        do: :ok = EntryPipeline.end_orphans(Names.via({tasks, line}))
  end

  @doc """
  Starts the process of a plugin, once whatever one that was killed has left is gone.

  Doesn't wait for it: the caller gets what comes of the task, which is the answer of
  `DynamicSupervisor.start_child/2`, or `:unavailable` if there is no supervisor.
  """
  @spec start_plugin(Plugin.arg()) :: Task.t()
  def start_plugin(arg) do
    line = Names.line(arg.session_id, arg.line)

    apart(fn ->
      left = Names.whereis({:plugin_children, line, arg.id})
      if left, do: PluginChildren.stop(left, @patience)
      end_orphans(line)
      DynamicSupervisor.start_child(name(line), {Plugin, arg})
    end)
  end

  # Nothing in there breaks but the kernel itself, so it is linked to the line.
  defp apart(fun), do: Task.async(fn -> answer(fun) end)

  defp answer(fun) do
    fun.()
  catch
    :exit, _not_there -> :unavailable
  end

  defp name(line), do: Names.via({:plugins, line})
end
