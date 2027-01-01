defmodule Shifu.Kernel.Plugin do
  @moduledoc """
  Runs the code of one plugin on one line of a Session, and knows how that is going.

  Every line has one for each of its plugins, also for one whose processes it shares with
  the line it was forked from. The line says what is to be done, and this process casts
  back what came of it, as `{:plugin, pid, id, news}`. Neither waits for the other. What
  the line does with it is in `Shifu.Kernel.LinePlugins`.

  ## Executions

  No code of the plugin runs in this process. Each time some has to, that is a task with a
  time limit, which may break or hang. Each call of a tool of the plugin is a
  `Shifu.Kernel.Execution`, which has the time limit and the tries of it. The line says which
  to run, which to end and which may take longer, and hears how each has ended. It writes
  that, so nothing is kept here. Nobody but this process waits for a call, so while one
  tool waits for another one of the same plugin, that one runs.

  Subscribers hear from here that a call is tried again, before the next try may show any
  output.

  A callback is an execution as well, see `ask/2`. It belongs to the process that asks and
  waits for the answer: if that is gone, the callback is ended, and nobody hears of it. The
  line gets to know of each try that fails right away, not only of the last one.

  Each call belongs to either the foreground or the background Run. If its Run is gone, the
  call ends, and the line hears that it was interrupted. A move only changes the monitor.

  Only `init` belongs to nobody but the line, which has it asked and hears of the answer as
  of anything else. It has one try, because the line decides whether there is another.

  ## The processes of the plugin

  A child spec is code of the plugin, and so is what a process does as it starts. So they
  are started from a task as well, under a `Shifu.Kernel.PluginChildren`. That one answers
  nobody while one of its processes starts, not even who wants to close it. So this process
  kills it if it is to end then, or if all of that takes longer than the plugin has for its
  `init`.

  When this process ends, whatever it has going on ends with it, also a call in the
  background. Only if it is killed, it can't see to that, and the line does.
  """

  use GenServer, restart: :temporary
  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Callback
  alias Shifu.Kernel.Closing
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Execution
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginChildren
  alias Shifu.Kernel.PluginConfig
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

    * `{:result, id, outcome}` - how a call ended
    * `{:crashed, crash}` - a try of a callback has failed, whether or not there is another
    * `{:notice, notice}` - what a callback did that it shouldn't
    * `{:init, plugin, result}` - what `init` brought with that configuration
    * `{:started, keys}` - the processes run, and what those of the line are registered as
    * `{:failed, reason}` - one of them didn't start, so none runs
    * `:ended` - they crashed too often, and their supervisor gave up
  """
  @type news ::
          {:result, Entry.call_id(), Execution.outcome()}
          | {:retrying, Entry.call_id(), pos_integer(), term()}
          | {:crashed, PluginCrash.t()}
          | {:notice, term()}
          | {:init, PluginConfig.t(), {:ok, Setup.part()} | {:crash, PluginCrash.t()}}
          | {:started, [term()]}
          | {:failed, term()}
          | :ended

  # A callback that somebody has asked for.
  @typep callback :: {:callback, reference()}

  # By what an execution is known here: a call, a callback, or `init` with a configuration.
  @typep id :: Entry.call_id() | callback() | {:init, PluginConfig.t()}

  @type run_owner :: {pid(), :foreground | :background}

  # A process as `init` names it, and as it was started.
  @typep child :: {term(), Supervisor.child_spec()}

  typed_structor do
    @typedoc """
      * `executions` - the calls and callbacks that go on, `init` among them
      * `owners` - the monitor and kind of the Run each call belongs to
      * `askers` - who waits for each callback, and a monitor of that process
      * `asked` - about those whose task is gone
      * `starting` - the task that starts processes, and the timer for all of it
      * `supervisor` - of the processes, and its monitor
      * `children` - that run
    """

    field :session_id, String.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :id, Plugin.id(), enforce: true
    field :owner, pid(), enforce: true
    field :executions, %{optional(id()) => Execution.t()}, default: %{}

    field :owners, %{optional(Entry.call_id()) => {reference(), :foreground | :background}},
      default: %{}

    field :askers, %{optional(callback()) => {GenServer.from(), reference()}}, default: %{}
    field :asked, Closing.t(), enforce: true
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
  Says how the plugin is configured from now on, and which processes it is to have here.
  Those that aren't as before are ended first.
  """
  @spec set_up(pid(), PluginConfig.t(), [term()]) :: :ok
  def set_up(pid, %PluginConfig{init_timeout: timeout}, children),
    do: GenServer.cast(pid, {:set_up, children, timeout})

  @doc "Has it run a call of a tool of the plugin, which ends if `owner` does."
  @spec run(pid(), Execution.job(), run_owner()) :: :ok
  def run(pid, job, owner), do: GenServer.cast(pid, {:run, job, owner})

  @doc "Has a call go on under another Run."
  @spec transfer(pid(), Entry.call_id(), run_owner()) :: :ok
  def transfer(pid, id, owner), do: GenServer.cast(pid, {:transfer, id, owner})

  @doc """
  Has it run a callback, a `Shifu.Kernel.Callback.job/4`, and waits for the answer or the crash
  of the last try. Exits if this process ends before that. It is `:gone` if the line needs no
  answer any more, see `leave/2`.
  """
  @spec ask(GenServer.server(), Execution.job()) ::
          {:ok, term()} | {:crash, PluginCrash.t()} | :gone
  def ask(server, %{id: {:callback, _ref}} = job),
    do: GenServer.call(server, {:ask, job}, :infinity)

  @doc "Has the callbacks that wait for their next try begin with it now."
  @spec retry_now(GenServer.server()) :: :ok
  def retry_now(server), do: GenServer.cast(server, :retry_now)

  @doc "Has it end the callback that a process waits for, which goes on without an answer."
  @spec leave(GenServer.server(), pid()) :: :ok
  def leave(server, asker), do: GenServer.cast(server, {:leave, asker})

  @doc """
  Has it end a call at once. The line still hears how that ended: as `:cancelled`, or with
  what was there first.
  """
  @spec cancel(pid(), Entry.call_id()) :: :ok
  def cancel(pid, id), do: GenServer.cast(pid, {:cancel, id})

  @doc "Changes the time limit of a call, see `Shifu.Kernel.Execution.set_timeout/2`."
  @spec set_timeout(pid(), Entry.call_id(), timeout()) :: :ok
  def set_timeout(pid, id, timeout), do: GenServer.cast(pid, {:set_timeout, id, timeout})

  @doc "Has it end, after the processes of the plugin."
  @spec stop(pid()) :: :ok
  def stop(pid), do: GenServer.cast(pid, :stop)

  @impl GenServer
  def init(arg) do
    # To end what it began before it ends itself, and to outlive the tasks.
    Process.flag(:trap_exit, true)
    known = Map.take(arg, [:session_id, :line, :id, :owner])
    {:ok, struct!(__MODULE__, Map.put(known, :asked, Closing.new()))}
  end

  @impl GenServer
  def handle_cast({:init, plugin}, state) do
    if is_map_key(state.executions, {:init, plugin}),
      do: {:noreply, state},
      else: {:noreply, execute(state, init_job(state, plugin))}
  end

  def handle_cast({:run, job, owner}, state),
    do: {:noreply, execute(owned(state, job.id, owner), job)}

  def handle_cast({:transfer, id, owner}, state) do
    case state.executions do
      %{^id => %{interrupted?: false}} -> {:noreply, owned(state, id, owner)}
      _over -> {:noreply, state}
    end
  end

  # Calls that wait go on waiting: their tools have said for how long.
  def handle_cast(:retry_now, state) do
    executions =
      Map.new(state.executions, fn
        {{:callback, _ref} = id, execution} -> {id, Execution.retry_now(execution)}
        call -> call
      end)

    {:noreply, %{state | executions: executions}}
  end

  def handle_cast({:leave, pid}, state) do
    case Enum.find(state.askers, fn {_id, {{asker, _tag}, _monitor}} -> asker == pid end) do
      nil ->
        {:noreply, state}

      {id, {from, _monitor}} ->
        GenServer.reply(from, :gone)
        {:noreply, end_callback(state, id)}
    end
  end

  # What became of one that isn't there any more is on its way to the line.
  def handle_cast({:cancel, id}, state) do
    case state.executions do
      %{^id => execution} -> {:noreply, went(state, id, Execution.stop(execution))}
      _over -> {:noreply, state}
    end
  end

  def handle_cast({:set_timeout, id, timeout}, state) do
    case state.executions do
      %{^id => execution} ->
        {:noreply, put_in(state.executions[id], Execution.set_timeout(execution, timeout))}

      _over ->
        {:noreply, state}
    end
  end

  def handle_cast({:set_up, children, timeout}, state),
    do: {:noreply, start_children(state, children, timeout)}

  def handle_cast(:stop, state), do: {:stop, :normal, state}

  # Only the kernel casts to this or calls it, so that is a bug in it. Stopping this way
  # keeps the state out of the log.
  def handle_cast(_unknown, state), do: {:stop, {:bad_cast, __MODULE__}, state}

  @impl GenServer
  def handle_call({:ask, job}, {pid, _tag} = from, state) do
    asker = {from, Process.monitor(pid)}
    {:noreply, execute(put_in(state.askers[job.id], asker), job)}
  end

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

  # Among others the exits of tasks that are linked.
  def handle_info(message, state) do
    with :none <- asker_gone(state, message),
         :none <- owner_gone(state, message),
         :none <- execution_news(state, message),
         :none <- Closing.answer(state.asked, message) do
      {:noreply, state}
    else
      {:broke, {id, reason}, asked} ->
        {:noreply, broke(%{state | asked: asked}, id, reason)}

      {:closing, asked} ->
        {:noreply, %{state | asked: asked}}

      state ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    for {_id, execution} <- state.executions, do: Execution.kill(execution)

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

  # Calls and callbacks

  defp execute(state, job) do
    execution = Execution.start(Names.via({:workers, key(state)}), job)
    put_in(state.executions[job.id], execution)
  end

  defp execution_news(state, message) do
    Enum.find_value(state.executions, :none, fn {id, execution} ->
      case Execution.news(execution, message) do
        :none -> nil
        news -> went(state, id, news)
      end
    end)
  end

  defp broke(state, {:owner, id, monitor}, _reason) do
    case state.owners do
      %{^id => {^monitor, _mode}} -> went(state, id, Execution.interrupt(state.executions[id]))
      _moved_or_over -> state
    end
  end

  defp broke(state, id, reason) do
    case state.executions do
      %{^id => execution} -> went(state, id, Execution.broke(execution, reason))
      # Whoever asked for it went meanwhile, and nobody is to blame for that.
      _forgotten -> state
    end
  end

  defp went(state, {:callback, _ref} = id, {:done, {_kind, _result, notices} = outcome}) do
    for notice <- notices, do: tell(state, {:notice, notice})
    answer = answer(outcome)
    with {:crash, crash} <- answer, do: tell(state, {:crashed, crash})
    {from, _monitor} = state.askers[id]
    GenServer.reply(from, answer)
    forget(state, id)
  end

  defp went(state, {:init, plugin} = id, {:done, {_kind, _result, notices} = outcome}) do
    warn(notices)
    tell(state, {:init, plugin, Setup.part(plugin, answer(outcome))})
    over(state, id)
  end

  defp went(state, id, {:done, outcome}) do
    tell(state, {:result, id, outcome})
    state |> disowned(id) |> over(id)
  end

  defp went(state, id, {:goes_on, execution}), do: put_in(state.executions[id], execution)

  defp went(state, {:callback, _ref} = id, {:retrying, crash, execution}) do
    tell(state, {:crashed, crash})
    put_in(state.executions[id], execution)
  end

  # Nobody could check the reason, so only the subscribers get it.
  defp went(state, id, {:retrying, reason, execution}) do
    Logger.warning("the call #{inspect(id)} of #{state.session_id} is tried again")
    tell(state, {:retrying, id, execution.try, reason})
    put_in(state.executions[id], execution)
  end

  # If the supervisor of the tasks is what ended a callback, whoever asked for that ends with
  # it, maybe a moment later. A call has nobody like that, so it is over unless all ends.
  defp went(state, id, {:gone, reason, execution}) do
    part = if match?({:callback, _ref}, id), do: :workers, else: :session
    state = %{state | asked: Closing.ask(state.asked, {part, key(state)}, {id, reason})}
    put_in(state.executions[id], execution)
  end

  defp answer({:ok, answer, _notices}), do: {:ok, answer}
  defp answer({:error, crash, _notices}), do: {:crash, crash}

  defp over(state, id), do: %{state | executions: Map.delete(state.executions, id)}

  defp asker_gone(state, {:DOWN, monitor, :process, _pid, _reason}) do
    Enum.find_value(state.askers, :none, fn {id, {_from, asked}} ->
      if asked == monitor, do: end_callback(state, id)
    end)
  end

  defp asker_gone(_state, _message), do: :none

  # Shutdown may come from the supervisor closing or from a Run that has broken.
  defp owner_gone(state, {:DOWN, monitor, :process, _pid, reason}) do
    case Enum.find(state.owners, fn {_id, {ref, _mode}} -> ref == monitor end) do
      nil ->
        :none

      {id, _owner} when reason == :shutdown ->
        asked = Closing.ask(state.asked, {:session, key(state)}, {{:owner, id, monitor}, reason})
        %{state | asked: asked}

      {id, _owner} ->
        went(state, id, Execution.interrupt(state.executions[id]))
    end
  end

  defp owner_gone(_state, _message), do: :none

  defp owned(state, id, {pid, mode}) do
    monitor = Process.monitor(pid)
    state = disowned(state, id)
    put_in(state.owners[id], {monitor, mode})
  end

  defp disowned(state, id) do
    {owner, owners} = Map.pop(state.owners, id)
    with {monitor, _mode} <- owner, do: Process.demonitor(monitor, [:flush])
    %{state | owners: owners}
  end

  defp end_callback(state, id) do
    :ok = Execution.kill(state.executions[id])
    forget(state, id)
  end

  defp forget(state, id) do
    {{_from, monitor}, askers} = Map.pop!(state.askers, id)
    Process.demonitor(monitor, [:flush])
    over(%{state | askers: askers}, id)
  end

  # `init`

  # It may fetch what it needs, and only who waits for that does.
  defp init_job(state, plugin) do
    args = [LineName.own(state.session_id, state.line), plugin.opts]
    job = Callback.job(plugin, :init, args, &Setup.check/1)
    %{job | id: {:init, plugin}, timeout: plugin.init_timeout, max_retries: 0}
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

  defp start_children(%{supervisor: nil} = state, [], _timeout) do
    tell(state, {:started, []})
    state
  end

  defp start_children(state, children, timeout) do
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
         do: {:error, {:invalid_children, kind(reason)}}
  end

  # The rest is a part of the child specification, which has the options of the process.
  defp kind(reason) when is_tuple(reason), do: elem(reason, 0)
  defp kind(reason), do: reason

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
