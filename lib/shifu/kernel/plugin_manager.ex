defmodule Shifu.Kernel.PluginManager do
  @moduledoc """
  Says which plugins a Session has, asks them what they bring, and starts their
  processes.

  The list comes from the Tape or from the application, see
  `Shifu.Kernel.PluginList`. So it first has the `Shifu.Kernel.TapeWriter` read the
  one on the Tape. It asks `init` one plugin after the other, each in a
  `Shifu.Kernel.EntryPipeline`, and keeps what came of it, for a branch or an agent
  that starts again. Then it starts the processes, plugin by plugin. They may take
  their time, and may call the agent while they start. So it, the agent and the
  branch only send messages to each other, and none waits for another.

  A branch uses the plugins of the main line, so what this says about them it says
  to every branch process of the Session. Changes and what comes of them concern the
  main line only.

  ## Changes

  One change of the list is made at a time, the others wait in line. This asks what
  the new list brings, while the Session goes on. The branch then writes it, between
  two rounds, and says whether it is there. Only then do processes start or stop:
  what is on the Tape is what counts, also after whatever broke in between.

  The agent knows who waits for the start, and the branch for a change. A manager that
  starts again ends what the one before it left, reads the Tape and asks anew.
  """

  use GenServer
  use TypedStructor

  require Logger

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginChildren
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Requests
  alias Shifu.Kernel.Setup
  alias Shifu.Plugin

  # Between two tries to ask again after a restart.
  @first_retry 200
  @last_retry 60_000

  @typedoc "What became of the processes of a plugin."
  @type outcome :: {:started, pid()} | {:failed, term()}

  # What the plugins are asked for: the start, or a change that somebody waits for.
  @typep job :: :load | {:change, reference()}

  typed_structor do
    @typedoc """
      * `given` - by the application, see `Shifu.Kernel.PluginList.given/1`
      * `asking` - the plugin that is asked now, those after it, what the ones before
        it brought, and the task
      * `setup` - what the Session has now
      * `result` - of the start, once that is there
      * `retrying?` - that failed, and it goes on to ask until it works
      * `change` - asked and on its way to the Tape
      * `queue` - the changes that wait
      * `outcomes` - of the processes that were started
      * `started` - the processes of each plugin that has some running
      * `left` - the plugins whose processes are still to be started
      * `awaited` - the monitor of processes that are still ending, whose names the
        next to be started takes
    """

    field :id, String.t(), enforce: true
    field :given, PluginList.given()
    field :requests, Requests.t(), enforce: true
    field :job, {job(), Config.t(), PluginList.t(), PluginList.t() | nil}
    field :asking, {PluginConfig.t(), [PluginConfig.t()], [Setup.part()], EntryPipeline.t()}
    field :setup, Setup.t()
    field :result, {:ok, Setup.t()} | {:error, term()}
    field :retrying?, boolean(), default: false
    field :delay, pos_integer(), default: @first_retry
    field :change, {reference(), Setup.t()}
    field :queue, :queue.queue({reference(), PluginList.change()}), default: :queue.new()
    field :outcomes, %{optional(Plugin.id()) => outcome()}, default: %{}
    field :started, %{optional(Plugin.id()) => [Supervisor.child_spec()]}, default: %{}
    field :left, [{Plugin.id(), [Supervisor.child_spec()]}], default: []
    field :awaited, reference()
  end

  @doc """
  Starts the manager of the Session with that ID. `given` returns what the
  application has given.
  """
  @spec start_link({String.t(), (-> PluginList.given() | nil)}) :: GenServer.on_start()
  def start_link({session_id, given}) do
    name = Names.via({:plugin_manager, session_id})
    GenServer.start_link(__MODULE__, {session_id, given}, name: name)
  end

  @impl GenServer
  def init({session_id, given}) do
    state = %__MODULE__{id: session_id, given: given.(), requests: Requests.new(session_id)}
    {:ok, state, {:continue, :hello}}
  end

  # The branch first, so it has stopped watching what is ended then.
  @impl GenServer
  def handle_continue(:hello, state) do
    tell_branches(state, {:plugin_manager, self()})
    tell_agent(state, {:plugin_manager, self()})

    for {id, _pid, _type, _modules} <- Supervisor.which_children(plugins(state)),
        id != __MODULE__,
        do: Supervisor.terminate_child(plugins(state), id)

    :ok = EntryPipeline.end_orphans(pipelines(state))
    {:noreply, read(state)}
  end

  # From an agent that started again.
  @impl GenServer
  def handle_cast(:tell_agent, %{result: result, retrying?: false} = state)
      when result != nil do
    tell_agent(state, {:setup, self(), current(state), false})
    {:noreply, state}
  end

  # The answer is on its way.
  def handle_cast(:tell_agent, state), do: {:noreply, state}

  # From a branch process that started.
  def handle_cast({:tell_branch, pid}, %{result: result, retrying?: false} = state)
      when result != nil do
    GenServer.cast(pid, {:setup, self(), current(state), false})

    for {plugin, outcome} <- state.outcomes,
        do: GenServer.cast(pid, {:plugin, plugin, outcome})

    # The one before may not have got to it.
    with {from, setup} <- state.change,
         true <- pid == Names.whereis({:branch, state.id}),
         do: GenServer.cast(pid, {:change, self(), from, setup})

    {:noreply, state}
  end

  def handle_cast({:tell_branch, pid}, state) do
    with %{job: {:load, config, _data, _base}} <- state,
         do: GenServer.cast(pid, which(config))

    {:noreply, state}
  end

  def handle_cast(:retry, state) do
    Process.send_after(self(), :retry, state.delay)
    delay = min(state.delay * 2, @last_retry)
    {:noreply, %{state | retrying?: true, delay: delay}}
  end

  def handle_cast({:change, from, change}, state),
    do: {:noreply, next_change(%{state | queue: :queue.in({from, change}, state.queue)})}

  # The branch has found the list of a change on the Tape.
  def handle_cast({:written, data}, %{change: {_from, %{data: data} = setup}} = state),
    do: {:noreply, state |> take_over(setup) |> next_change()}

  def handle_cast({:not_written, from}, %{change: {from, _setup}} = state),
    do: {:noreply, next_change(%{state | change: nil})}

  # The Tape has another list than the branch was told, such as one that was still
  # being written while this read it.
  def handle_cast({:tape_has, data}, %{change: {_from, %{data: data} = setup}} = state) do
    state = take_over(state, setup)
    tell_branches(state, {:setup, self(), current(state), false})
    {:noreply, next_change(state)}
  end

  # Anything else was written behind its back. It starts over, and reads the Tape.
  def handle_cast({:tape_has, _data}, state),
    do: {:stop, {:shutdown, :another_list_on_the_tape}, state}

  # The last call of a plugin that is gone has ended.
  def handle_cast({:drained, plugin}, %{setup: %{draining: draining} = setup} = state) do
    state = %{state | setup: %{setup | draining: Map.delete(draining, plugin)}}

    state = if is_map_key(draining, plugin), do: stop(state, plugin), else: state
    {:noreply, state}
  end

  def handle_cast(message, state), do: {:noreply, news(state, message)}

  @impl GenServer
  def handle_info(:retry, state), do: {:noreply, read(%{state | result: nil})}

  def handle_info(:start, %{left: [{plugin, children} | left]} = state) do
    case ending(state, plugin, children) do
      nil ->
        {outcome, state} = start(state, plugin, children)
        tell_branches(state, {:plugin, plugin, outcome})
        state = %{state | left: left, outcomes: Map.put(state.outcomes, plugin, outcome)}
        {:noreply, state |> start_next() |> next_change()}

      supervisor ->
        {:noreply, %{state | awaited: Process.monitor(supervisor)}}
    end
  end

  def handle_info({:DOWN, awaited, :process, _pid, _reason}, %{awaited: awaited} = state),
    do: {:noreply, start_next(%{state | awaited: nil})}

  def handle_info(message, state) do
    case Requests.answer(state.requests, message) do
      {:ok, :configured, answer, requests} ->
        {:noreply, on_tape(%{state | requests: requests}, answer)}

      :none ->
        {:noreply, news(state, message)}
    end
  end

  # The options of the plugins are in the state, and in what comes from them.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, state} -> {:state, state.id}
      {:message, _message} -> {:message, :hidden}
      {:log, _events} -> {:log, []}
      {:reason, reason} -> {:reason, Crash.without_args(reason)}
    end)
  end

  defp read(state),
    do: %{state | requests: Requests.ask(state.requests, :configured, :configured)}

  defp on_tape(state, {:ok, on_tape, position}) do
    case PluginList.decide(state.given, on_tape, position) do
      {:ok, data} -> prepare(state, :load, data, on_tape)
      {:error, reason} -> started(state, {:error, reason})
    end
  end

  # Only the agent kills the writer, and it does that when its time is over.
  defp on_tape(state, {:error, :killed}), do: started(state, {:error, :storage_timeout})
  defp on_tape(state, {:error, reason}), do: started(state, {:error, reason})

  # Asks what a list brings. `base` is what is on the Tape now.
  defp prepare(state, job, data, base) do
    case Config.new(data.plugins) do
      {:ok, config} ->
        if job == :load, do: tell_branches(state, which(config))
        ask(%{state | job: {job, config, data, base}}, config.pipeline.init, [])

      {:error, reason} ->
        prepared(state, job, {:error, reason})
    end
  end

  defp ask(%{job: {job, config, data, base}} = state, [], parts) do
    result =
      with {:ok, setup} <- Setup.finish(config, state.id, Enum.reverse(parts), data.tools),
           :ok <- PluginList.storable(data),
           do: {:ok, %{setup | data: data, base: base}}

    prepared(%{state | job: nil, asking: nil}, job, result)
  end

  # One that is as it was has nothing new to say.
  defp ask(state, [plugin | later], parts) do
    case known(state, plugin) do
      nil -> ask_init(state, plugin, later, parts)
      part -> ask(state, later, [part | parts])
    end
  end

  defp known(%{job: {{:change, _from}, _config, _data, _base}, setup: setup}, plugin) do
    if plugin in setup.state.config.plugins,
      do: List.keyfind(setup.parts, PluginConfig.id(plugin), 0)
  end

  defp known(_state, _plugin), do: nil

  defp ask_init(state, plugin, later, parts) do
    agent = Names.via({:agent, state.id})
    # It may fetch what it needs, and only who waits for that does.
    patient = %{plugin | timeout: plugin.init_timeout}
    fun = fn -> PluginConfig.call(patient, :init, [agent, patient.opts]) end
    task = EntryPipeline.start(pipelines(state), fun, %{})
    %{state | asking: {plugin, later, parts, task}}
  end

  # What a task says, or what has become of it.
  defp news(%{asking: {plugin, later, parts, task}} = state, message) do
    case EntryPipeline.news(task, message) do
      {:done, answer, notices} -> part(state, plugin, answer, notices, later, parts)
      {:crash, crash} -> failed(state, crash)
      {:goes_on, task} -> %{state | asking: {plugin, later, parts, task}}
      :none -> state
    end
  end

  defp news(state, _late), do: state

  defp part(state, plugin, answer, notices, later, parts) do
    warn(notices)

    case Setup.part(plugin, answer) do
      {:ok, part} -> ask(state, later, [part | parts])
      {:crash, crash} -> failed(state, crash)
    end
  end

  defp failed(%{job: {job, _config, _data, _base}} = state, crash),
    do: prepared(%{state | job: nil, asking: nil}, job, {:error, crash})

  defp prepared(state, :load, result), do: started(state, result)

  defp prepared(state, {:change, from}, {:ok, setup}) do
    before = state.setup
    kept = for plugin <- setup.state.config.plugins, do: PluginConfig.id(plugin)

    restart =
      for plugin <- kept, processes(setup, plugin) != processes(before, plugin), do: plugin

    draining =
      for {plugin, _children} <- before.children,
          plugin not in kept,
          into: Map.drop(before.draining, kept),
          do: {plugin, Setup.tool_names(before, plugin)}

    setup = %{setup | restart: restart, draining: draining}
    tell_branch(state, {:change, self(), from, setup})
    %{state | change: {from, setup}}
  end

  defp prepared(state, {:change, from}, {:error, reason}) do
    tell_branch(state, {:refused, from, reason})
    next_change(state)
  end

  defp started(state, result) do
    state = %{state | result: result}

    with {:ok, setup} <- result do
      if setup.state.config.pipeline.propose == [], do: warn_no_propose(state)
    end

    state =
      case result do
        {:ok, setup} -> %{state | setup: setup, retrying?: false}
        {:error, _reason} -> state
      end

    message = {:setup, self(), result, state.retrying?}
    # The branch first: whoever the agent answers may ask it at once.
    tell_branches(state, message)
    tell_agent(state, message)

    case result do
      {:ok, setup} -> state |> follow(setup, setup.children) |> next_change()
      {:error, _reason} -> state
    end
  end

  # What a branch or an agent that started again is told.
  defp current(state), do: if(state.setup, do: {:ok, state.setup}, else: state.result)

  # The Tape has the new list.
  defp take_over(state, setup) do
    setup = %{setup | base: setup.data}
    tell_agent(state, {:list, setup.state})

    children =
      for plugin <- setup.restart, do: {plugin, processes(setup, plugin)}

    follow(%{state | setup: setup, result: {:ok, setup}, change: nil}, setup, children)
  end

  # Starts the processes in `children`. Those of a plugin that is gone are stopped
  # once the branch says that its calls have ended.
  defp follow(state, setup, children) do
    wanted = for plugin <- setup.state.config.plugins, do: PluginConfig.id(plugin)
    start_next(%{state | left: children, outcomes: Map.take(state.outcomes, wanted)})
  end

  defp processes(setup, plugin) do
    case List.keyfind(setup.children, plugin, 0) do
      {_plugin, children} -> children
      nil -> []
    end
  end

  defp next_change(%{setup: %{}, job: nil, change: nil, left: []} = state) do
    case :queue.out(state.queue) do
      {{:value, {from, change}}, queue} -> make(%{state | queue: queue}, from, change)
      {:empty, _queue} -> state
    end
  end

  defp next_change(state), do: state

  defp make(state, from, change) do
    case PluginList.change(state.setup.data, change) do
      {:ok, data} ->
        prepare(state, {:change, from}, data, state.setup.data)

      {:error, reason} ->
        tell_branch(state, {:refused, from, reason})
        next_change(state)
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

  # That may be what somebody wants, but more likely a plugin is missing.
  defp warn_no_propose(state) do
    Logger.warning(
      "no plugin of the shifu Session #{state.id} has a propose/1: " <>
        "it records what it is sent, and does nothing by itself"
    )
  end

  # One per message, so that others get their turn in between.
  defp start_next(%{left: []} = state), do: state

  defp start_next(state) do
    send(self(), :start)
    state
  end

  # A `Shifu.Kernel.Plugins` that was killed leaves the processes it had ending, while
  # this manager of the new one is there already. Two sets of processes of a plugin
  # must not run together, so those of before are waited for.
  defp ending(_state, _plugin, []), do: nil

  defp ending(state, plugin, _children) do
    unless Map.has_key?(state.started, plugin),
      do: Names.whereis({:plugin, state.id, plugin})
  end

  # Processes that are as they were go on. The others are ended first, in the reverse
  # order, because their names may be taken again.
  defp start(state, plugin, []), do: {{:started, self()}, stop(state, plugin)}

  defp start(state, plugin, children) do
    # Only one that this manager started is used again: the name of one that is on its
    # way down may still be taken.
    running = Map.get(state.started, plugin, [])

    supervisor =
      case running != [] and Names.whereis({:plugin, state.id, plugin}) do
        supervisor when is_pid(supervisor) -> supervisor
        _none -> start_supervisor(state, plugin)
      end

    for child <- Enum.reverse(running -- children) do
      _gone = Supervisor.terminate_child(supervisor, child.id)
      _gone = Supervisor.delete_child(supervisor, child.id)
    end

    case start_all(children -- running, supervisor) do
      :ok ->
        {{:started, supervisor}, put_in(state.started[plugin], children)}

      {:error, reason} ->
        # None of them without the others.
        {{:failed, Crash.without_args(reason)}, stop(state, plugin)}
    end
  end

  defp start_supervisor(state, plugin) do
    spec = Supervisor.child_spec({PluginChildren, {state.id, plugin}}, id: plugin)
    {:ok, supervisor} = Supervisor.start_child(plugins(state), spec)
    supervisor
  end

  defp stop(state, plugin) do
    _gone = Supervisor.terminate_child(plugins(state), plugin)
    %{state | started: Map.delete(state.started, plugin)}
  end

  defp start_all([], _supervisor), do: :ok

  defp start_all([child | later], supervisor) do
    case Supervisor.start_child(supervisor, child) do
      # That is what the child itself answered, for instance because its name is taken.
      {:error, {:already_started, _pid} = reason} -> {:error, reason}
      {:error, {reason, _child}} -> {:error, reason}
      _started -> start_all(later, supervisor)
    end
  catch
    # Those that were there crashed too often.
    :exit, {reason, _call} -> {:error, reason}
  end

  # So the status says which plugins the Session waits for.
  defp which(config), do: {:plugins, Enum.map(config.plugins, &PluginConfig.id/1)}

  defp tell_branches(state, message) do
    tell_branch(state, message)
    Enum.each(Names.branches(state.id), &GenServer.cast(&1, message))
  end

  defp tell_agent(state, message), do: GenServer.cast(Names.via({:agent, state.id}), message)
  defp tell_branch(state, message), do: GenServer.cast(Names.via({:branch, state.id}), message)

  defp plugins(state), do: Names.via({:plugins, state.id})
  defp pipelines(state), do: Names.via({:entry_pipelines, state.id})
end
