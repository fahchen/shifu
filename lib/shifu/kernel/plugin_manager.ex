defmodule Shifu.Kernel.PluginManager do
  @moduledoc """
  Says which plugins a Session has, asks them what they bring, and has their processes
  started.

  The list comes from the Tape or from the application, see
  `Shifu.Kernel.PluginList`. So it first has the `Shifu.Kernel.TapeWriter` read the
  one on the Tape. It asks `init` one plugin after the other, each in a
  `Shifu.Kernel.EntryPipeline`, and keeps what came of it, for a branch or an agent
  that starts again. Then each plugin has its processes started, one plugin after the
  other, by a `Shifu.Kernel.PluginStarter` of its own. They may take their time, and may
  call the agent while they start. So it, the agent and the branch only send messages to
  each other, and none waits for another.

  ## Branches

  Every line has a manager of its own, for the list on its path. That of a branch
  that isn't opened yet is the list of the line it is from, or the plugins the fork
  names. A plugin that is as the parent's manager has it, module, alias and options,
  is not asked again: the branch takes over what it brought and shares its processes.
  Only for the others it asks `init`, with the agent as the branch sees it, and
  starts processes.

  The parent's manager notes what each branch shares, and refuses a change that would
  end or restart such processes while that branch isn't done.

  ## Changes

  One change of the list is made at a time, the others wait in line. This asks what
  the new list brings, while the Session goes on. The branch then writes it, between
  two rounds, and says whether it is there. Only then do processes start or stop:
  what is on the Tape is what counts, also after whatever broke in between.

  The agent knows who waits for the start, and the branch for a change. A manager that
  starts again ends what the one before it left and reads the Tape. The branch still
  has what the plugins brought, so they aren't asked again.

  ## Trying again

  If the branch is new too, every plugin is asked anew. There is no start to fail any
  more, so one that breaks then is asked again, 5 times in all, and the application
  hears of each. After that `:on_crash` of the plugin counts: the line goes on without
  it, or is given up. For the main line that is the Session, see `Shifu.Kernel.Agent`,
  and for a branch the call that opened it. A Tape that can't be read doesn't count for
  that: the agent knows how long that goes on.
  """

  use GenServer
  use TypedStructor

  require Logger

  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.LineName
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginChildren
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.PluginStarter
  alias Shifu.Kernel.Requests
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Plugin
  alias Shifu.PluginCrash

  # Until a plugin whose `init` broke is asked again, twice as long each time.
  @first_retry 200
  @tries 5
  # Until the Tape is read again, at most.
  @last_retry 5_000

  @typedoc "What became of the processes of a plugin."
  @type outcome :: {:started, pid()} | {:failed, term()}

  # In milliseconds, between two tries to ask the manager of the parent line.
  @parent_retry 20

  @typedoc """
  The ID of the Session, and for the main line what returns what the application has
  given, for a branch its name and what returns the arguments of its fork.
  """
  @type arg ::
          {String.t(), (-> PluginList.given() | nil) | {:branch, String.t(), (-> map())}}

  # What the plugins are asked for: the start, or a change that somebody waits for.
  @typep job :: :load | {:change, reference()}

  typed_structor do
    @typedoc """
      * `branch` - the name of the line, `nil` for the main one
      * `args` - of the fork that opens the branch
      * `parent` - the monitor of the manager of the line it is from
      * `inherited` - the plugins of that line and what they brought
      * `shared` - the plugins whose processes are those of that line
      * `sharers` - what the branches of this line share of it
      * `keys` - that processes started here have registered, see
        `Shifu.Kernel.LineName`
      * `given` - by the application, see `Shifu.Kernel.PluginList.given/1`
      * `asking` - the plugin that is asked now, those after it, what the ones before
        it brought, and the task
      * `setup` - what the Session has now
      * `result` - of the start, once that is there
      * `retrying?` - that failed, though the line has worked before
      * `brought` - the plugins and parts that the branch still has, `:unknown` until it
        has said so
      * `read` - what was on the Tape, while this waits for that
      * `unread?` - the Tape couldn't be read the last time
      * `tries` - how often what went wrong did: the `init` of each plugin, `:setup` for
        what they bring together, `:tape` for the Tape
      * `broke` - the plugin whose `init` broke last
      * `given_up` - why, once the last try has failed: `{:gone, reason}`
      * `without` - the crash of each plugin that the line goes on without
      * `change` - asked and on its way to the Tape
      * `queue` - the changes that wait
      * `outcomes` - of the processes that were started
      * `started` - the processes of each plugin that has some running
      * `left` - the plugins whose processes are still to be started, first the one that
        is at it
      * `starter` - who does that, and its monitor
      * `awaited` - the monitor of processes that are still ending, whose names the
        next to be started takes
    """

    field :id, String.t(), enforce: true
    field :branch, String.t()
    field :args, (-> map())
    field :parent, reference()
    field :inherited, {[PluginConfig.t()], [Setup.part()]}, default: {[], []}
    field :shared, [Plugin.id()], default: []
    field :sharers, %{optional(pid()) => [Plugin.id()]}, default: %{}
    field :keys, MapSet.t(), default: MapSet.new()
    field :given, PluginList.given()
    field :requests, Requests.t(), enforce: true
    field :job, {job(), Config.t(), PluginList.t(), PluginList.t() | nil}
    field :asking, {PluginConfig.t(), [PluginConfig.t()], [Setup.part()], EntryPipeline.t()}
    field :setup, Setup.t()
    field :base, PluginList.t()
    field :result, {:ok, Setup.t()} | {:error, term()}
    field :retrying?, boolean(), default: false
    field :brought, {[PluginConfig.t()], [Setup.part()]} | :unknown, default: :unknown
    field :read, {:ok, PluginList.t() | nil, non_neg_integer()} | {:error, term()}
    field :unread?, boolean(), default: false
    field :tries, %{optional(Plugin.id() | :setup | :tape) => pos_integer()}, default: %{}
    field :broke, PluginConfig.t()
    field :given_up, {:gone, term()}
    field :without, %{optional(PluginConfig.t()) => PluginCrash.t()}, default: %{}
    field :change, {reference(), Setup.t()}
    field :queue, :queue.queue({reference(), PluginList.change()}), default: :queue.new()
    field :outcomes, %{optional(Plugin.id()) => outcome()}, default: %{}
    field :started, %{optional(Plugin.id()) => [PluginStarter.child()]}, default: %{}
    field :left, [{Plugin.id(), [term()]}], default: []
    field :starter, {pid(), reference()}
    field :awaited, reference()
  end

  @doc """
  Starts the manager of a line.
  """
  @spec start_link(arg()) :: GenServer.on_start()
  def start_link(arg) do
    name = Names.via({:plugin_manager, line_of(arg)})
    GenServer.start_link(__MODULE__, arg, name: name)
  end

  @doc "The line that a manager started with `arg` is of."
  @spec line_of(arg()) :: Names.line()
  def line_of({session_id, {:branch, branch, _args}}), do: Names.line(session_id, branch)
  def line_of({session_id, _given}), do: session_id

  @impl GenServer
  def init({session_id, source}) do
    state = %__MODULE__{id: session_id, requests: Requests.new(session_id)}

    state =
      case source do
        {:branch, branch, args} -> %{state | branch: branch, args: args}
        given -> %{state | given: given.()}
      end

    {:ok, state, {:continue, :hello}}
  end

  # The branch first, so it has stopped watching what is ended then.
  @impl GenServer
  def handle_continue(:hello, state) do
    tell_branch(state, {:plugin_manager, self()})
    tell_agent(state, {:plugin_manager, self()})

    # One that starts after this asks what this knows.
    state =
      if Names.whereis({:branch, line(state)}), do: state, else: %{state | brought: {[], []}}

    left = for {id, _pid, _type, _modules} <- Supervisor.which_children(plugins(state)), do: id
    # One that starts something first: until it is ended, what it starts can't be.
    {starters, others} = Enum.split_with(left -- [__MODULE__], &match?({PluginStarter, _id}, &1))
    for id <- starters ++ others, do: Supervisor.terminate_child(plugins(state), id)

    :ok = EntryPipeline.end_orphans(pipelines(state))
    {:noreply, read(state)}
  end

  # From the manager of a branch, which may share what there is here. Until it says
  # what it shares, it counts as sharing all of it.
  @impl GenServer
  def handle_call(:share, {pid, _tag}, %{setup: %{}, job: nil, change: nil, left: []} = state) do
    Process.monitor(pid)
    all = for plugin <- state.setup.state.config.plugins, do: PluginConfig.id(plugin)
    state = put_in(state.sharers[pid], all)
    inherited = {state.setup.state.config.plugins, state.setup.parts, state.without}
    {:reply, {:ok, state.setup.data, inherited}, tell_parent(state)}
  end

  def handle_call(:share, _from, state), do: {:reply, :not_yet, state}
  # Nothing else is asked. Stopping this way keeps the state out of the log.
  def handle_call(_request, _from, state), do: {:stop, {:bad_call, __MODULE__}, state}

  # From an agent that started again.
  @impl GenServer
  def handle_cast(:tell_agent, %{result: result, retrying?: false} = state)
      when result != nil do
    tell_agent(state, {:setup, self(), current(state), false})
    {:noreply, state}
  end

  def handle_cast(:tell_agent, %{given_up: {:gone, reason}} = state),
    do: {:noreply, give_up(state, reason)}

  # The answer is on its way.
  def handle_cast(:tell_agent, state), do: {:noreply, state}

  def handle_cast({:brought, brought}, %{brought: :unknown} = state),
    do: {:noreply, go_on(%{state | brought: brought})}

  # The one that was there when this manager started was gone before it could answer, and
  # a new one was first.
  def handle_cast({:brought, _late}, state), do: {:noreply, state}

  # From a branch process that started.
  def handle_cast({:tell_branch, _pid} = message, %{brought: :unknown} = state),
    do: handle_cast(message, go_on(%{state | brought: {[], []}}))

  def handle_cast({:tell_branch, pid}, %{result: result, retrying?: false} = state)
      when result != nil do
    GenServer.cast(pid, {:setup, self(), current(state), false})

    for {plugin, outcome} <- state.outcomes,
        do: GenServer.cast(pid, {:plugin, plugin, outcome})

    # The one before may not have got to it.
    with {from, setup} <- state.change,
         true <- pid == Names.whereis({:branch, line(state)}),
         do: GenServer.cast(pid, {:change, self(), from, setup})

    {:noreply, state}
  end

  def handle_cast({:tell_branch, _pid}, %{given_up: {:gone, reason}} = state),
    do: {:noreply, give_up(state, reason)}

  def handle_cast({:tell_branch, pid}, state) do
    with %{job: {:load, config, _data, _base}} <- state,
         do: GenServer.cast(pid, which(config))

    {:noreply, state}
  end

  def handle_cast(:retry, state), do: {:noreply, retry(state)}

  # From the manager of a branch.
  def handle_cast({:shares, pid, ids}, %{sharers: sharers} = state)
      when is_map_key(sharers, pid),
      do: {:noreply, tell_parent(%{state | sharers: %{sharers | pid => ids}})}

  def handle_cast({:shares, _gone, _ids}, state), do: {:noreply, state}

  # From the branch, which has ended what it did.
  def handle_cast(:done, state) do
    cast_parent(state, {:shares, self(), []})
    {:noreply, state}
  end

  def handle_cast({:change, from, change}, state),
    do: {:noreply, next_change(%{state | queue: :queue.in({from, change}, state.queue)})}

  # The branch has found the list of a change on the Tape.
  def handle_cast({:written, data}, %{change: {_from, %{data: data} = setup}} = state),
    do: {:noreply, state |> take_over(setup) |> next_change()}

  def handle_cast({:not_written, from}, %{change: {from, _setup}} = state),
    do: {:noreply, %{state | change: nil} |> publish() |> next_change()}

  # The Tape has another list than the branch was told, such as one that was still
  # being written while this read it.
  def handle_cast({:tape_has, data}, %{change: {_from, %{data: data} = setup}} = state) do
    state = take_over(state, setup)
    tell_branch(state, {:setup, self(), current(state), false})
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

  def handle_cast({:processes, starter, result}, %{starter: {starter, monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    {:noreply, processes_started(state, result)}
  end

  # Of a change or a starter that is over.
  def handle_cast({late, _what}, state) when late in [:written, :not_written],
    do: {:noreply, state}

  def handle_cast({:processes, _starter, _result}, state), do: {:noreply, state}

  # From the task that asks `init`.
  def handle_cast({EntryPipeline, _id, _news} = message, state),
    do: {:noreply, news(state, message)}

  # Only the kernel casts to this, so that is a bug in it.
  def handle_cast(_unknown, state), do: {:stop, {:bad_cast, __MODULE__}, state}

  @impl GenServer
  def handle_info(:retry, state), do: {:noreply, read(%{state | result: nil})}

  def handle_info(:start, %{left: [{plugin, children} | _left]} = state) do
    case ending(state, plugin, children) do
      nil when children == [] -> {:noreply, processes_started(state, {:ok, self(), []})}
      nil -> {:noreply, start(state, plugin, children)}
      supervisor -> {:noreply, %{state | awaited: Process.monitor(supervisor)}}
    end
  end

  # Without a word of what came of it.
  def handle_info({:DOWN, monitor, :process, pid, reason}, %{starter: {pid, monitor}} = state),
    do: {:noreply, processes_started(state, {:error, reason})}

  def handle_info({:DOWN, awaited, :process, _pid, _reason}, %{awaited: awaited} = state),
    do: {:noreply, start_next(%{state | awaited: nil})}

  # The processes this one shares are ended by the manager that comes next.
  def handle_info({:DOWN, parent, :process, _pid, _reason}, %{parent: parent} = state),
    do: {:stop, {:shutdown, :parent_manager_gone}, state}

  def handle_info({:DOWN, _monitor, :process, pid, _reason}, %{sharers: sharers} = state)
      when is_map_key(sharers, pid),
      do: {:noreply, tell_parent(%{state | sharers: Map.delete(sharers, pid)})}

  def handle_info({:ask_parent, on_tape}, state), do: {:noreply, inherit(state, on_tape)}

  def handle_info(message, state) do
    case Requests.answer(state.requests, message) do
      {:ok, :configured, answer, requests} ->
        {:noreply, go_on(%{state | requests: requests, read: answer})}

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

  defp read(state) do
    %{state | requests: Requests.ask(state.requests, {:configured, state.branch}, :configured)}
  end

  # With both answers.
  defp go_on(%{read: read, brought: brought} = state) when read == nil or brought == :unknown,
    do: state

  defp go_on(%{read: read} = state),
    do: on_tape(%{state | read: nil, unread?: match?({:error, _reason}, read)}, read)

  defp on_tape(%{branch: branch} = state, {:ok, on_tape, _position}) when branch != nil,
    do: inherit(state, on_tape)

  defp on_tape(state, {:ok, on_tape, position}) do
    case PluginList.decide(state.given, on_tape, position) do
      {:ok, data} -> prepare(state, :load, data, on_tape)
      {:error, reason} -> started(state, {:error, reason})
    end
  end

  # A branch doesn't end because the Tape can't be read just now.
  defp on_tape(%{branch: branch} = state, {:error, reason}) when branch != nil,
    do: retry(%{state | result: {:error, reason}})

  # Only the agent kills the writer, and it does that when its time is over.
  defp on_tape(state, {:error, :killed}), do: started(state, {:error, :storage_timeout})
  defp on_tape(state, {:error, reason}), do: started(state, {:error, reason})

  # What the line a branch is from has, which may take until that one is ready.
  defp inherit(state, on_tape) do
    case share(state) do
      {:ok, pid, data, inherited} ->
        {plugins, parts, without} = inherited
        state = %{state | inherited: {plugins, parts}, without: Map.merge(state.without, without)}
        state = %{state | parent: state.parent || Process.monitor(pid)}

        case list(state, on_tape, data) do
          {:ok, list} -> prepare(%{state | base: on_tape}, :load, list, list)
          {:error, reason} -> started(state, {:error, reason})
        end

      :not_yet ->
        Process.send_after(self(), {:ask_parent, on_tape}, @parent_retry)
        state
    end
  end

  # A call of a tool still has the name of a list, which may be gone by now.
  defp list(state, nil, data) do
    with {:ok, args} <- PluginList.for_fork(data, state.args.()),
         do: {:ok, PluginList.of_branch(data, Map.get(args, :plugins))}
  end

  defp list(_state, on_tape, _data), do: {:ok, on_tape}

  defp share(state) do
    with pid when pid != nil <- Names.whereis({:plugin_manager, parent_line(state)}),
         {:ok, data, inherited} <- GenServer.call(pid, :share) do
      {:ok, pid, data, inherited}
    else
      _not_now -> :not_yet
    end
  catch
    :exit, _gone -> :not_yet
  end

  defp parent_line(%{branch: branch} = state) do
    parent =
      case branch |> String.split("/") |> Enum.drop(-1) do
        [] -> nil
        names -> Enum.join(names, "/")
      end

    Names.line(state.id, parent)
  end

  defp cast_parent(%{branch: nil}, _message), do: :ok

  defp cast_parent(state, message),
    do: GenServer.cast(Names.via({:plugin_manager, parent_line(state)}), message)

  # What this line and its branches have of the processes further up.
  defp tell_parent(state) do
    held = Enum.concat([state.shared | Map.values(state.sharers)])
    cast_parent(state, {:shares, self(), Enum.uniq(held) -- Map.keys(state.started)})
    state
  end

  # Asks what a list brings. `base` is what is on the Tape now.
  defp prepare(state, job, data, base) do
    case Config.new(PluginList.plugins(data)) do
      {:ok, config} ->
        if job == :load, do: tell_branch(state, which(config))
        ask(%{state | job: {job, config, data, base}}, config.pipeline.init, [])

      {:error, reason} ->
        prepared(state, job, {:error, reason})
    end
  end

  defp ask(%{job: {job, config, data, base}} = state, [], parts) do
    result =
      with {:ok, setup} <- Setup.finish(config, state.id, Enum.reverse(parts), data.tools),
           :ok <- PluginList.storable(data),
           do: {:ok, %{setup | state: skip(state, setup.state), data: data, base: base}}

    prepared(%{state | job: nil, asking: nil}, job, result)
  end

  # One that is as it was has nothing new to say.
  defp ask(state, [plugin | later], parts) do
    case known(state, plugin) || left_out(state, plugin) do
      nil -> ask_init(state, plugin, later, parts)
      part -> ask(state, later, [part | parts])
    end
  end

  # Without its tools, its state and its processes. A change that names it once more has
  # it asked.
  defp left_out(%{job: {:load, _config, _data, _base}, without: without}, plugin)
       when is_map_key(without, plugin),
       do: {PluginConfig.id(plugin), %{}}

  defp left_out(_state, _plugin), do: nil

  defp skip(state, setup_state) do
    for plugin <- setup_state.config.plugins,
        crash = state.without[plugin],
        reduce: setup_state,
        do: (setup_state -> State.skip(setup_state, crash))
  end

  defp known(%{job: {{:change, _from}, _config, _data, _base}, setup: setup}, plugin),
    do: part_of({setup.state.config.plugins, setup.parts}, plugin)

  defp known(state, plugin),
    do: part_of(state.inherited, plugin) || part_of(state.brought, plugin)

  defp part_of({plugins, parts}, plugin) do
    if plugin in plugins, do: List.keyfind(parts, PluginConfig.id(plugin), 0)
  end

  defp ask_init(state, plugin, later, parts) do
    agent = LineName.own(state.id, state.branch)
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
      {:ok, part} ->
        ask(%{state | without: Map.delete(state.without, plugin)}, later, [part | parts])

      {:crash, crash} ->
        failed(state, crash)
    end
  end

  defp failed(
         %{job: {job, _config, _data, _base}, asking: {plugin, _later, _parts, _task}} = state,
         crash
       ),
       do: prepared(%{state | job: nil, asking: nil, broke: plugin}, job, {:error, crash})

  # Those it shares are running already, so only the others are started here.
  defp prepared(%{branch: branch} = state, :load, {:ok, setup}) when branch != nil do
    {plugins, _parts} = state.inherited

    shared =
      for plugin <- setup.state.config.plugins, plugin in plugins, do: PluginConfig.id(plugin)

    children = Enum.reject(setup.children, fn {plugin, _children} -> plugin in shared end)
    state = tell_parent(%{state | shared: shared})
    started(state, {:ok, %{setup | children: children}})
  end

  defp prepared(state, :load, result), do: started(state, result)

  defp prepared(state, {:change, from}, {:ok, setup}) do
    before = state.setup
    warn_unmarked(setup, before.state.config.plugins)
    kept = for plugin <- setup.state.config.plugins, do: PluginConfig.id(plugin)

    restart =
      for plugin <- kept, processes(setup, plugin) != processes(before, plugin), do: plugin

    draining =
      for {plugin, _children} <- before.children,
          plugin not in kept,
          into: Map.drop(before.draining, kept),
          do: {plugin, Setup.tool_names(before, plugin)}

    # One that stays as it was goes on to share what it shares.
    shared =
      for plugin <- setup.state.config.plugins,
          plugin in before.state.config.plugins,
          PluginConfig.id(plugin) in state.shared,
          do: PluginConfig.id(plugin)

    children = Enum.reject(setup.children, fn {plugin, _children} -> plugin in shared end)
    setup = %{setup | children: children, restart: restart -- shared, draining: draining}

    if ends_shared?(state, from, setup) do
      tell_branch(state, {:refused, from, :busy})
      next_change(state)
    else
      # Not known while processes are to change, as of now: the branch takes the list
      # over before this one hears that it is written.
      state = publish(%{state | change: {from, setup}})
      tell_branch(state, {:change, self(), from, setup})
      state
    end
  end

  defp prepared(state, {:change, from}, {:error, reason}) do
    tell_branch(state, {:refused, from, reason})
    next_change(state)
  end

  # A rewind waits for the branches to be done, so what they still hold doesn't count.
  defp ends_shared?(_state, {_ref, _rewind}, _setup), do: false

  defp ends_shared?(state, _from, setup) do
    held = state.sharers |> Map.values() |> Enum.concat()

    Enum.any?(setup.restart ++ Map.keys(setup.draining), fn plugin ->
      plugin in held and processes(state.setup, plugin) != []
    end)
  end

  defp started(state, result) do
    state = %{state | result: result}

    with {:ok, setup} <- result do
      {others, _parts} = state.inherited
      warn_unmarked(setup, others)
      if setup.state.config.pipeline.propose == [], do: warn_no_propose(state)
    end

    state =
      case result do
        {:ok, setup} -> %{state | setup: setup, retrying?: false}
        {:error, _reason} -> state
      end

    message = {:setup, self(), result, state.retrying?}

    case result do
      {:ok, setup} ->
        state = follow(state, setup, setup.children)
        # The branch first: whoever the agent answers may ask it at once.
        tell_branch(state, message)
        tell_agent(state, message)
        next_change(state)

      # A branch that is on the Tape goes on asking, as a Session does that worked.
      {:error, _reason} when state.branch != nil ->
        if state.base == nil, do: tell_branch(state, message), else: retry(state)

      {:error, _reason} ->
        tell_branch(state, message)
        tell_agent(state, message)
        state
    end
  end

  # Only what went wrong this time is counted, as it may hide another one.
  defp retry(%{result: {:error, reason}} = state) do
    what = what(state, reason)
    count = Map.get(state.tries, what, 0) + 1
    state = %{state | retrying?: true, tries: Map.put(state.tries, what, count)}
    if is_struct(reason, PluginCrash), do: notify(state, {:plugin_crashed, reason})
    delay = @first_retry * Integer.pow(2, min(count, 10) - 1)

    cond do
      what == :tape ->
        :ok = GenServer.cast(Names.via({:agent, state.id}), {:storage_failed, reason})
        ask_later(state, min(delay, @last_retry))

      count < @tries ->
        ask_later(state, delay)

      true ->
        over(state, reason)
    end
  end

  defp what(%{unread?: true}, _reason), do: :tape
  defp what(_state, %PluginCrash{plugin: plugin}), do: plugin
  defp what(_state, _reason), do: :setup

  defp ask_later(state, delay) do
    Process.send_after(self(), :retry, delay)
    state
  end

  # The list is asked for once more, so whatever needs the plugin is found out.
  defp over(state, %PluginCrash{plugin: id} = crash) do
    notify(state, {:plugin_failed, id})

    if state.broke.on_crash == :skip,
      do: ask_later(%{state | without: Map.put(state.without, state.broke, crash)}, 0),
      else: give_up(state, {:plugin_crashed, id})
  end

  defp over(state, reason), do: give_up(state, reason)

  # By way of the branch also on the main line, so whoever follows the Session hears first
  # what broke. A branch or an agent that starts meanwhile asks, and gets it again.
  defp give_up(state, reason) do
    tell_branch(state, {:give_up, reason})
    %{state | given_up: {:gone, reason}}
  end

  defp notify(state, notice), do: tell_branch(state, {:notice, notice})

  # What a branch or an agent that started again is told.
  defp current(state), do: if(state.setup, do: {:ok, state.setup}, else: state.result)

  # The Tape has the new list.
  defp take_over(state, setup) do
    setup = %{setup | base: setup.data}
    tell_agent(state, {:list, setup.state})

    children =
      for plugin <- setup.restart, do: {plugin, processes(setup, plugin)}

    ids = for plugin <- setup.state.config.plugins, do: PluginConfig.id(plugin)
    own = for {plugin, _children} <- setup.children, do: plugin
    state = %{state | shared: Enum.filter(state.shared, &(&1 in ids and &1 not in own))}
    state = %{state | setup: setup, result: {:ok, setup}, change: nil}
    state |> follow(setup, children) |> tell_parent()
  end

  # Starts the processes in `children`. Those of a plugin that is gone are stopped
  # once the branch says that its calls have ended.
  defp follow(state, setup, children) do
    wanted = for plugin <- setup.state.config.plugins, do: PluginConfig.id(plugin)
    state = %{state | left: children, outcomes: Map.take(state.outcomes, wanted)}
    state |> publish() |> start_next()
  end

  # Beside the name of a branch's manager, what `Shifu.Kernel.LineName` goes by.
  defp publish(%{branch: nil} = state), do: state

  defp publish(state) do
    changing? = match?({_from, %{restart: [_first | _rest]}}, state.change)
    failed? = Enum.any?(state.outcomes, &match?({_plugin, {:failed, _reason}}, &1))
    known = if state.left == [] and not changing? and not failed?, do: state.keys
    key = {:plugin_manager, line(state)}
    _value = Registry.update_value(Shifu.Registry, key, fn _earlier -> known end)
    state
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

  # Whether it may be skipped is for whoever wrote it to say, or for the application.
  defp warn_unmarked(setup, known) do
    marked = for {module, opts} <- setup.data.plugins, opts[:on_crash], do: {module, opts[:as]}

    for %{module: module, as: as} = plugin <- setup.state.config.plugins,
        plugin not in known,
        {module, as} not in marked,
        Plugin.mark(module) == nil,
        function_exported?(module, :check_entry, 2) or
          function_exported?(module, :revise_entry, 2) do
      Logger.warning(
        "#{inspect(PluginConfig.id(plugin))} checks or revises entries, and is skipped if " <>
          "it keeps crashing. Say so with on_crash: :skip, or have the Run fail with " <>
          "on_crash: :fail_run"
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
      do: Names.whereis({:plugin, line(state), plugin})
  end

  defp start(state, plugin, children) do
    # Only one that this manager started is used again: the name of one that is on its
    # way down may still be taken.
    there = if state.started[plugin], do: Names.whereis({:plugin, line(state), plugin})
    config = Enum.find(state.setup.state.config.plugins, &(PluginConfig.id(&1) == plugin))

    job = %{
      manager: self(),
      supervisor: there || start_supervisor(state, plugin),
      timeout: config.init_timeout,
      running: if(there, do: state.started[plugin], else: []),
      children: children
    }

    {:ok, starter} = Supervisor.start_child(plugins(state), {PluginStarter, job})
    %{state | starter: {starter, Process.monitor(starter)}}
  end

  defp processes_started(%{left: [{plugin, _children} | left]} = state, result) do
    {outcome, state} =
      case result do
        {:ok, manager, []} ->
          {{:started, manager}, stop(state, plugin)}

        {:ok, supervisor, children} ->
          {{:started, supervisor}, put_in(state.started[plugin], children)}

        {:error, reason} ->
          # None of them without the others.
          {{:failed, Crash.without_args(reason)}, stop(state, plugin)}
      end

    keys = MapSet.union(state.keys, MapSet.new(Names.children(line(state))))
    outcomes = Map.put(state.outcomes, plugin, outcome)
    state = publish(%{state | starter: nil, left: left, outcomes: outcomes, keys: keys})
    tell_branch(state, {:plugin, plugin, outcome})
    state |> start_next() |> next_change()
  end

  defp start_supervisor(state, plugin) do
    spec = Supervisor.child_spec({PluginChildren, {line(state), plugin}}, id: plugin)
    {:ok, supervisor} = Supervisor.start_child(plugins(state), spec)
    supervisor
  end

  defp stop(state, plugin) do
    _gone = Supervisor.terminate_child(plugins(state), plugin)
    %{state | started: Map.delete(state.started, plugin)}
  end

  # So the status says which plugins the Session waits for.
  defp which(config), do: {:plugins, Enum.map(config.plugins, &PluginConfig.id/1)}

  # The agent goes by the list of the main line.
  defp tell_agent(%{branch: nil} = state, message),
    do: GenServer.cast(Names.via({:agent, state.id}), message)

  defp tell_agent(_of_a_branch, _message), do: :ok

  defp tell_branch(state, message),
    do: GenServer.cast(Names.via({:branch, line(state)}), message)

  defp line(state), do: Names.line(state.id, state.branch)
  defp plugins(state), do: Names.via({:plugins, line(state)})
  defp pipelines(state), do: Names.via({:entry_pipelines, line(state)})
end
