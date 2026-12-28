defmodule Shifu.Kernel.PluginStarter do
  @moduledoc """
  Starts the processes of one plugin.

  A child spec is code of the plugin, and so is what a process does as it starts. Either
  may break, or take its time. Here that concerns nobody else: the
  `Shifu.Kernel.PluginManager` hears what came of it.

  A `Shifu.Kernel.PluginChildren` answers nobody while one of its processes starts, not
  even who wants to close it. So this one, which `Shifu.Kernel.Plugins` ends first,
  kills it then. The same goes if it takes longer than the plugin has for its `init`.
  """

  use GenServer, restart: :temporary

  alias Shifu.Kernel.Crash

  @typedoc """
    * `manager` - gets `{:processes, pid, result}` as a cast, where a good result is
      `{:ok, supervisor, children}`
    * `supervisor` - of the processes
    * `timeout` - for all of it, in milliseconds
    * `running` - what is there, as `init` named it and as it was started
    * `children` - what is to be there, as `init` names it
  """
  @type job :: %{
          manager: pid(),
          supervisor: pid(),
          timeout: timeout(),
          running: [child()],
          children: [term()]
        }
  @type child :: {term(), Supervisor.child_spec()}

  # Another ID each time: the last one of a plugin may be on its way out still.
  @spec child_spec(job()) :: Supervisor.child_spec()
  def child_spec(job), do: %{super(job) | id: {__MODULE__, make_ref()}}

  @doc "Starts the starter, which begins right away."
  @spec start_link(job()) :: GenServer.on_start()
  def start_link(job), do: GenServer.start_link(__MODULE__, job)

  @impl GenServer
  def init(job) do
    # To end what it began before it ends itself.
    Process.flag(:trap_exit, true)
    if job.timeout != :infinity, do: Process.send_after(self(), :timeout, job.timeout)
    # The options of the plugin are not for a log.
    {:ok, {Task.async(fn -> Crash.private(fn -> run(job) end) end), job}}
  end

  @impl GenServer
  def handle_info({ref, result}, {%Task{ref: ref}, job}) do
    Process.demonitor(ref, [:flush])
    done(job, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, {%Task{ref: ref}, job}),
    do: done(job, {:error, reason})

  def handle_info(:timeout, {_task, job} = state) do
    give_up(state)
    done(job, {:error, :timeout})
  end

  # The exit of the task, which is linked, and what nobody here has asked for.
  def handle_info(_message, state), do: {:noreply, state}

  # Whoever closes the Session doesn't wait for this.
  @impl GenServer
  def terminate(_reason, nil), do: :ok
  def terminate(_reason, state), do: give_up(state)

  @impl GenServer
  def format_status(status),
    do: status |> Map.replace(:state, :hidden) |> Map.replace(:message, :hidden)

  defp done(job, result) do
    GenServer.cast(job.manager, {:processes, self(), result})
    {:stop, :normal, nil}
  end

  defp give_up({task, job}) do
    _too_late = Task.shutdown(task, :brutal_kill)
    Process.exit(job.supervisor, :kill)
  end

  # What stays as it is goes on. The others are ended before anything of theirs is asked
  # or started again, in the reverse order, because their names may be taken again.
  defp run(%{running: running, children: children, supervisor: supervisor}) do
    {kept, others} = Enum.split_with(running, fn {child, _spec} -> child in children end)

    for {_child, spec} <- Enum.reverse(others) do
      _gone = Supervisor.terminate_child(supervisor, spec.id)
      _gone = Supervisor.delete_child(supervisor, spec.id)
    end

    all = for child <- children, do: {child, spec(child, kept)}
    specs = for {_child, spec} <- all, do: spec

    with :ok <- check(specs),
         :ok <- start(specs -- for({_child, spec} <- kept, do: spec), supervisor),
         do: {:ok, supervisor, all}
  end

  defp spec(child, kept) do
    case List.keyfind(kept, child, 0) do
      {_child, spec} -> spec
      nil -> Supervisor.child_spec(child, [])
    end
  end

  defp check(specs) do
    with {:error, reason} <- :supervisor.check_childspecs(specs, :never),
         do: {:error, {:invalid_children, reason}}
  end

  defp start([], _supervisor), do: :ok

  defp start([spec | later], supervisor) do
    case Supervisor.start_child(supervisor, spec) do
      # That is what the child itself answered, for instance because its name is taken.
      {:error, {:already_started, _pid} = reason} -> {:error, reason}
      {:error, {reason, _child}} -> {:error, reason}
      _started -> start(later, supervisor)
    end
  catch
    # Those that were there crashed too often.
    :exit, {reason, _call} -> {:error, reason}
  end
end
