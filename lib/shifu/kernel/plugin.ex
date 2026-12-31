defmodule Shifu.Kernel.Plugin do
  @moduledoc """
  Runs the code of one plugin on one line of a Session, and knows how that is going.

  Every line has one for each of its plugins, also for one whose processes it shares with
  the line it was forked from. The line says what is to be done, and this process casts
  back what came of it, as `{:plugin, pid, id, news}`. Neither waits for the other. What
  the line does with it is in `Shifu.Kernel.LinePlugins`.

  ## Executions

  No code of the plugin runs in this process. Each time some has to, that is an execution:
  a task with a time limit, which may break or hang. `executions` has those that go on,
  each with what it is for. So far that is `init`.

  ## The processes of the plugin

  A child spec is code of the plugin, and so is what a process does as it starts. So they
  are started from a task as well, under a `Shifu.Kernel.PluginChildren`. That one answers
  nobody while one of its processes starts, not even who wants to close it. So this process
  kills it if it is to end then, or if all of that takes longer than the plugin has for its
  `init`.

  When this process ends, whatever it has going on ends with it. Only if it is killed, it
  can't see to that, and the line does.

  It outlives the process of the line, and so do the processes of the plugin. The next one
  has it handed over, and is told how things are.
  """

  use GenServer, restart: :temporary
  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginChildren
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginState
  alias Shifu.Kernel.Setup
  alias Shifu.Plugin
  alias Shifu.PluginCrash

  @typedoc """
    * `:id` - of the plugin
    * `:owner` - the process of the line, which hears from this one
    * `:hibernate_after` - milliseconds without a message
  """
  @type arg :: %{
          session_id: String.t(),
          line: Entry.line(),
          id: Plugin.id(),
          owner: pid(),
          hibernate_after: timeout()
        }

  @typedoc """
  What this process tells the line.

    * `{:here, brought, told, state}` - to a new process of the line: what `init` brought
      with each configuration it was asked for, what the line before has told this one with
      `set_up/4`, and how the processes are doing
    * `{:init, plugin, result}` - what `init` brought with that configuration
    * `{:started, keys}` - the processes run, and what those of the line are registered as
    * `{:failed, reason}` - one of them didn't start, so none runs
    * `:ended` - they crashed too often, and their supervisor gave up
  """
  @type news ::
          {:here, brought(), told() | nil, PluginState.t()}
          | {:init, PluginConfig.t(), {:ok, Setup.part()} | {:crash, PluginCrash.t()}}
          | {:started, [term()]}
          | {:failed, term()}
          | :ended

  @typedoc "What the line has told it with `set_up/4`."
  @type told :: {PluginConfig.t(), Setup.part(), children :: [term()]}

  @typedoc "What `init` brought with each configuration, `:asked` while it is still at it."
  @type brought :: %{optional(PluginConfig.t()) => Setup.part() | :asked}

  # A process as `init` names it, and as it was started.
  @typep child :: {term(), Supervisor.child_spec()}

  typed_structor do
    @typedoc """
      * `told` - how the plugin is configured now, what its `init` brought, and which
        processes it is to have here
      * `answer` - what `init` brought last, which may be with another configuration
      * `executions` - what goes on, and what each is for
      * `starting` - the task that starts processes, and the timer for all of it
      * `supervisor` - of the processes, and its monitor
      * `children` - that run
    """

    field :session_id, String.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :id, Plugin.id(), enforce: true
    field :owner, pid(), enforce: true
    field :told, told()
    field :answer, %{optional(PluginConfig.t()) => Setup.part()}, default: %{}
    field :executions, [{{:init, PluginConfig.t()}, EntryPipeline.t()}], default: []
    field :starting, {Task.t(), reference() | nil}
    field :supervisor, {pid(), reference()}
    field :children, [child()], default: []
  end

  @doc "Starts the process of a plugin. It does nothing until the line says so."
  @spec start_link(arg()) :: GenServer.on_start()
  def start_link(arg) do
    name = Names.via({:plugin, Names.line(arg.session_id, arg.line), arg.id})
    GenServer.start_link(__MODULE__, arg, name: name, hibernate_after: arg.hibernate_after)
  end

  @doc """
  Has it ask the plugin what it brings with a configuration, which need not be the one that
  counts now. It doesn't ask twice at a time.
  """
  @spec ask_init(pid(), PluginConfig.t()) :: :ok
  def ask_init(pid, %PluginConfig{} = plugin), do: GenServer.cast(pid, {:init, plugin})

  @doc """
  Says how the plugin is configured from now on, what its `init` brought, and which
  processes it is to have here. Those that aren't as before are ended first.
  """
  @spec set_up(pid(), PluginConfig.t(), Setup.part(), [term()]) :: :ok
  def set_up(pid, %PluginConfig{} = plugin, part, children),
    do: GenServer.cast(pid, {:set_up, plugin, part, children})

  @doc "Has it work for a new process of the line, which hears `{:here, ...}` first."
  @spec hand_over(pid(), owner :: pid()) :: :ok
  def hand_over(pid, owner), do: GenServer.cast(pid, {:hand_over, owner})

  @doc "Has it end, after the processes of the plugin."
  @spec stop(pid()) :: :ok
  def stop(pid), do: GenServer.cast(pid, :stop)

  @impl GenServer
  def init(arg) do
    # To end what it began before it ends itself, and to outlive the tasks.
    Process.flag(:trap_exit, true)
    {:ok, struct!(__MODULE__, Map.take(arg, [:session_id, :line, :id, :owner]))}
  end

  @impl GenServer
  def handle_cast({:init, plugin}, state) do
    if List.keymember?(state.executions, {:init, plugin}, 0),
      do: {:noreply, state},
      else: {:noreply, execute(state, {:init, plugin}, init_of(state, plugin))}
  end

  def handle_cast({:set_up, plugin, part, children}, state),
    do: {:noreply, start_children(%{state | told: {plugin, part, children}}, children)}

  def handle_cast({:hand_over, owner}, state) do
    state = %{state | owner: owner}

    asked = for {{:init, plugin}, _task} <- state.executions, into: %{}, do: {plugin, :asked}
    now = with {plugin, part, _children} <- state.told, do: %{plugin => part}
    brought = asked |> Map.merge(state.answer) |> Map.merge(now || %{})
    tell(state, {:here, brought, state.told, doing(state)})
    {:noreply, state}
  end

  def handle_cast(:stop, state), do: {:stop, :normal, state}

  # From an execution.
  def handle_cast({EntryPipeline, _id, _news} = message, state),
    do: {:noreply, news(state, message)}

  # Only the kernel casts to this or calls it, so that is a bug in it. Stopping this way
  # keeps the state out of the log.
  def handle_cast(_unknown, state), do: {:stop, {:bad_cast, __MODULE__}, state}

  @impl GenServer
  def handle_call(_unknown, _from, state), do: {:stop, {:bad_call, __MODULE__}, state}

  @impl GenServer
  def handle_info({ref, result}, %{starting: {%Task{ref: ref}, _timer}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, children_started(state, result)}
  end

  # The task broke, or somebody killed it. Then what it was at may still go on.
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{starting: {%Task{ref: ref}, _timer}} = state
      ) do
    kill_children(state)
    {:noreply, children_started(state, {:error, reason})}
  end

  def handle_info({:too_long, ref}, %{starting: {%Task{ref: ref}, _timer}} = state) do
    give_up_starting(state)
    {:noreply, children_started(state, {:error, :timeout})}
  end

  def handle_info(
        {:DOWN, monitor, :process, _gone, _reason},
        %{supervisor: {_pid, monitor}} = state
      ) do
    tell(state, :ended)
    {:noreply, %{state | supervisor: nil, children: []}}
  end

  # Among others the exits of tasks, which are linked.
  def handle_info(message, state), do: {:noreply, news(state, message)}

  @impl GenServer
  def terminate(_reason, state) do
    for {_what, task} <- state.executions, do: EntryPipeline.kill(task)

    # Whoever closes the Session doesn't wait for a process that is starting.
    if state.starting, do: give_up_starting(state)
    with {pid, _monitor} <- state.supervisor, do: PluginChildren.stop(pid)
  end

  # The options of the plugin are in the state, and in what comes from it.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, state} -> {:state, Map.take(state, [:session_id, :line, :id])}
      {:message, _message} -> {:message, :hidden}
      {:log, _events} -> {:log, []}
      {:reason, reason} -> {:reason, Crash.without_args(reason)}
    end)
  end

  defp tell(state, news),
    do: GenServer.cast(state.owner, {:plugin, self(), state.id, news})

  # How the processes are doing.
  defp doing(%{starting: {_task, _timer}}), do: :starting
  defp doing(%{supervisor: {_pid, _monitor}}), do: :running
  defp doing(%{told: {_plugin, _part, [_first | _rest]}}), do: :stopped
  defp doing(_without), do: :no_processes

  # Executions

  defp init_of(state, plugin) do
    thread = LineName.own(state.session_id, state.line)
    # It may fetch what it needs, and only who waits for that does.
    patient = %{plugin | timeout: plugin.init_timeout}
    fn -> PluginConfig.call(patient, :init, [thread, patient.opts]) end
  end

  defp execute(state, what, fun) do
    task = EntryPipeline.start(Names.via({:entry_pipelines, key(state)}), fun, %{})
    %{state | executions: [{what, task} | state.executions]}
  end

  # What a task says, or what has become of it.
  defp news(state, message) do
    Enum.find_value(state.executions, state, fn {what, task} = execution ->
      left = List.delete(state.executions, execution)

      case EntryPipeline.news(task, message) do
        :none ->
          nil

        {:goes_on, task} ->
          %{state | executions: [{what, task} | left]}

        {:done, answer, notices} ->
          warn(notices)
          executed(%{state | executions: left}, what, answer)

        {:crash, _crash} = crash ->
          executed(%{state | executions: left}, what, crash)
      end
    end)
  end

  defp executed(state, {:init, plugin}, answer) do
    result = Setup.part(plugin, answer)
    tell(state, {:init, plugin, result})

    case result do
      {:ok, part} -> %{state | answer: %{plugin => part}}
      {:crash, _crash} -> state
    end
  end

  # Nobody follows the Session yet.
  defp warn(notices) do
    for {:left_processes, plugin, _init} <- notices do
      Logger.warning(
        "#{inspect(plugin)}.init left linked processes, which were ended. " <>
          "Those that have to stay belong in :children"
      )
    end
  end

  # The processes of the plugin

  defp start_children(%{supervisor: nil} = state, []) do
    tell(state, {:started, []})
    state
  end

  defp start_children(%{told: {%{init_timeout: timeout}, _part, _children}} = state, children) do
    job = %{line: key(state), id: state.id, children: state.children}
    # The options of the plugin are not for a log.
    task = Task.async(fn -> Crash.private(fn -> start_all(job, children) end) end)

    timer =
      if timeout != :infinity, do: Process.send_after(self(), {:too_long, task.ref}, timeout)

    with {_pid, monitor} <- state.supervisor, do: Process.demonitor(monitor, [:flush])
    %{state | starting: {task, timer}, supervisor: nil, children: []}
  end

  # If that supervisor is gone by now, the monitor says so at once.
  defp children_started(state, {:ok, supervisor, children, keys}) do
    tell(state, {:started, keys})
    monitored = with pid when pid != nil <- supervisor, do: {pid, Process.monitor(pid)}
    %{started(state) | supervisor: monitored, children: children}
  end

  defp children_started(state, {:error, reason}) do
    tell(state, {:failed, Crash.without_args(reason)})
    started(state)
  end

  defp started(%{starting: {_task, timer}} = state) do
    if timer, do: Process.cancel_timer(timer)
    %{state | starting: nil}
  end

  defp give_up_starting(%{starting: {task, _timer}} = state) do
    _too_late = Task.shutdown(task, :brutal_kill)
    kill_children(state)
  end

  # By its name, as only the task knows it by then.
  defp kill_children(state) do
    with pid when pid != nil <- Names.whereis({:plugin_children, key(state), state.id}),
         do: PluginChildren.kill(pid)
  end

  defp key(state), do: Names.line(state.session_id, state.line)

  # In the task

  # None of them without the others.
  defp start_all(job, children) do
    with {:error, _reason} = error <- replace(job, children) do
      end_all(job)
      error
    end
  catch
    kind, reason ->
      end_all(job)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp end_all(%{line: line, id: id}) do
    with pid when pid != nil <- Names.whereis({:plugin_children, line, id}),
         do: PluginChildren.stop(pid)
  end

  defp replace(job, []) do
    end_all(job)
    {:ok, nil, [], []}
  end

  # What stays as it is goes on. The others are ended before anything of theirs is asked
  # or started again, in the reverse order, because their names may be taken again.
  defp replace(job, children) do
    {supervisor, running} = supervisor(job)
    {kept, others} = Enum.split_with(running, fn {child, _spec} -> child in children end)

    for {_child, spec} <- Enum.reverse(others) do
      _gone = Supervisor.terminate_child(supervisor, spec.id)
      _gone = Supervisor.delete_child(supervisor, spec.id)
    end

    all = for child <- children, do: {child, spec(child, kept)}
    specs = for {_child, spec} <- all, do: spec

    with :ok <- check(specs),
         :ok <- start(specs -- for({_child, spec} <- kept, do: spec), supervisor),
         do: {:ok, supervisor, all, Names.children(job.line)}
  end

  # One that gave up has nothing left that could go on.
  defp supervisor(%{line: line, id: id, children: running}) do
    case Names.whereis({:plugin_children, line, id}) do
      nil ->
        plugins = Names.via({:plugins, line})
        {:ok, supervisor} = DynamicSupervisor.start_child(plugins, {PluginChildren, {line, id}})
        {supervisor, []}

      supervisor ->
        {supervisor, running}
    end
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
