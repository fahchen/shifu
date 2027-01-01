defmodule Shifu.Kernel.LinePlugins do
  @moduledoc """
  What a line knows of its plugins: which there are, what they brought, and how they are
  doing.

  This is no process. The line keeps it in its state, hands over what it hears of plugins,
  and does what `take_events/1` returns. The plugins' code runs elsewhere: each plugin has
  a `Shifu.Kernel.Plugin`, which is told what to do and casts back what came of it. So
  nothing here waits.

  ## The start

  The list comes from the Tape or from the application, see `Shifu.Kernel.PluginList`. It
  asks `init` one plugin after the other, and checks what they brought together. Then each
  plugin has its processes started, one plugin after the other in the order of the list, so
  a later one can count on those of an earlier one.

  ## Forks

  Every line has this for the list on its own path. That of a fork that isn't opened yet is
  the list of the line it is from, or the plugins the call names. A plugin that is as that
  line has it, module, alias and options, is not asked again: the fork takes over what it
  brought and shares its processes. It still has a `Shifu.Kernel.Plugin` of its own. Only
  for the others it asks `init`, with the thread as the fork sees it, and starts processes.

  The line that a fork is from notes what each shares, and refuses a change that would end
  or restart such processes while that fork has something to do. An idle one holds nothing, and
  asks what there is before it goes on. If shared processes end, a fork is told in any case, and
  shares again. A fork never outlives the process of the line it is from.

  ## Changes

  One change of the list is made at a time, the others wait in line. The plugins are asked
  what the new list brings while the line goes on. It then writes the list between two
  groups, and says whether it is there. Only then do processes start or stop: what is on
  the Tape is what counts, also after whatever broke in between.

  A plugin that is gone keeps its `Shifu.Kernel.Plugin` and its processes until the last
  call of one of its tools has ended. So does one that a fork goes on without because the
  line it is from does.

  ## Trying again

  A `Shifu.Kernel.Plugin` that breaks is started again after a while, up to 5 times in a
  row. It gets what the plugin brought before, so `init` isn't asked again and no tool is
  another one all of a sudden. The line does nothing meanwhile, and the application hears
  of each time.

  The first time that a list can't be had is the end of the start. A line that has worked
  before asks an `init` that breaks up to 5 more times.

  After that `:on_crash` of the plugin counts: the line goes on without it, or is given up.
  For the main line that is the Session, see `Shifu.Kernel.Thread`, and for a fork the call
  that opened it. A Tape that can't be read doesn't count for that: the main line knows how
  long that goes on.
  """

  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugin
  alias Shifu.Kernel.PluginChildren
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.PluginState
  alias Shifu.Kernel.Plugins
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.PluginCrash
  alias Shifu.Tape

  @main Lines.main()

  # Until a plugin that broke is started again, each time.
  @restart_delay 1_000
  # Until the Tape is read again, the first time, and twice as long each time after that.
  @first_retry 200
  # After the first time.
  @retries 5
  # Until the Tape is read again, at most.
  @last_retry 5_000
  # A plugin that has run for so long since it was started again has worked.
  @quiet 15_000
  # Until something is asked for again that is about to be there.
  @soon 10

  # What the plugins are asked for: a start of the line, or a change somebody waits for.
  @typep job :: :load | {:change, Runtime.from()}

  @typedoc """
  What the line has to do about it.

    * `{:setup, setup}` - go by this
    * `{:not_set_up, reason}` - end, as the plugins of a line that never worked can't be had
    * `{:give_up, reason}` - end, as they can't be had with the last try either
    * `:over_again` - ask no plugin until the next setup. A change that was handed over
      comes to nothing.
    * `:down` - ask none until all are back
    * `{:change, from, setup}` - write the list, and say what came of it with `written/2`
      or `not_written/2`
    * `{:refused, from, reason}` - tell who waits for a change
    * `{:notice, notice}` - tell the subscribers
    * `{:storage_failed, reason}` - tell the main line
    * `{:gone, plugin, pid}` - that process broke, and whatever it ran has ended
  """
  @type event ::
          {:setup, Setup.t()}
          | {:not_set_up, term()}
          | {:give_up, term()}
          | :over_again
          | :down
          | {:change, Runtime.from(), Setup.t()}
          | {:refused, Runtime.from(), term()}
          | {:notice, term()}
          | {:storage_failed, term()}
          | {:gone, Shifu.Plugin.id(), pid()}

  @typedoc """
  Something is gone that has broken, or the line is closing, and nothing here tells. If it
  isn't closing, `broke/2` goes on with that.
  """
  @type loss ::
          {:plugin, Shifu.Plugin.id(), pid(), term()}
          | {:children, Shifu.Plugin.id(), pid(), told()}

  # A `Shifu.Kernel.Plugin`: about to be started, there, told to end, or waiting for the
  # next try.
  @typep process ::
           {:starting, Task.t()}
           | {:up, pid(), reference()}
           | {:leaving, reference()}
           | {:waiting, reference()}

  # How the plugin is configured, what its `init` brought, and which processes it has here.
  @typep told :: {PluginConfig.t(), Setup.part(), children :: [term()]}

  @typep change :: %{
           from: Runtime.from(),
           setup: Setup.t(),
           restart: [Shifu.Plugin.id()]
         }

  typed_structor do
    @typedoc """
      * `args` - of the call that opens the fork, `nil` on the main line
      * `given` - by the application, see `Shifu.Kernel.PluginList.given/1`
      * `at` - what the start waits for, `nil` once the list is known
      * `inherited` - the plugins of that line and what they brought
      * `shared` - the plugins whose processes are those of that line
      * `released?` - this is an idle fork, and holds nothing of what it shares
      * `sharers` - the lines that share what there is here, and what each does
      * `fresh?` - what this one has of the line it is from was asked for since it was released,
        and no fork was told of it yet
      * `askers` - those that want to know what there is
      * `keys` - that processes started here have registered, see `Shifu.Kernel.LineName`
      * `job` - what is asked for now
      * `asking` - the plugin that is asked now, those after it, what the ones before it
        brought, and whether its process has been told
      * `setup` - what the line has now
      * `base` - the list on the Tape when that was read
      * `worked?` - the line has had a setup, maybe with another process than this one
      * `reading` - the task that reads the list
      * `unread?` - the Tape couldn't be read the last time
      * `tries` - how often what went wrong did: the `init` of each plugin, `:setup` for
        what they bring together, `:tape` for the Tape
      * `broke` - the plugin whose `init` broke last
      * `given_up?` - the last try has failed
      * `without` - the crash of each plugin that the line goes on without
      * `change` - asked and on its way to the Tape
      * `queue` - the changes that wait
      * `draining` - the plugins that are gone or left out, which stay while one of their
        tools runs
      * `processes` - the `Shifu.Kernel.Plugin` of each plugin
      * `crashes` - how often in a row that broke, and since when it is back, `nil` while it
        isn't
      * `has` - what each of them was told that the plugin brought
      * `states` - how the processes of each plugin are doing
      * `left` - the plugins whose process has yet to be told, first the one whose turn it is
      * `telling` - the one that is at it
      * `failed` - those whose processes didn't all start
      * `events` - for the line, the last one first
    """

    field :session_id, String.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :hibernate_after, timeout(), enforce: true
    field :plugin_restart_delay, non_neg_integer(), default: @restart_delay
    field :leftover_timeout, non_neg_integer(), enforce: true
    field :args, (-> map())
    field :given, PluginList.given()
    field :tape, Tape.t(), enforce: true
    field :reading, reference()

    field :at,
          :supervisor | :list | {:parent, PluginList.t() | nil} | :pause,
          default: :supervisor

    field :inherited, {[PluginConfig.t()], [Setup.part()]}, default: {[], []}
    field :shared, [Shifu.Plugin.id()], default: []
    field :released?, boolean(), default: false
    field :fresh?, boolean(), default: false
    field :sharers, %{optional(pid()) => [Shifu.Plugin.id()]}, default: %{}
    field :askers, [pid()], default: []
    field :keys, MapSet.t(), default: MapSet.new()
    field :job, {job(), Config.t(), PluginList.t(), PluginList.t() | nil}
    field :asking, {PluginConfig.t(), [PluginConfig.t()], [Setup.part()], told? :: boolean()}
    field :setup, Setup.t()
    field :base, PluginList.t()
    field :worked?, boolean(), default: false
    field :unread?, boolean(), default: false
    field :tries, %{optional(Shifu.Plugin.id() | :setup | :tape) => pos_integer()}, default: %{}
    field :broke, PluginConfig.t()
    field :given_up?, boolean(), default: false
    field :without, %{optional(PluginConfig.t()) => PluginCrash.t()}, default: %{}
    field :change, change()
    field :queue, :queue.queue({Runtime.from(), PluginList.change()}), default: :queue.new()
    field :draining, [Shifu.Plugin.id()], default: []
    field :processes, %{optional(Shifu.Plugin.id()) => process()}, default: %{}

    field :crashes, %{optional(Shifu.Plugin.id()) => {pos_integer(), integer() | nil}},
      default: %{}

    field :has, %{optional(Shifu.Plugin.id()) => told()}, default: %{}
    field :states, %{optional(Shifu.Plugin.id()) => PluginState.t()}, default: %{}
    field :left, [Shifu.Plugin.id()], default: []
    field :telling, Shifu.Plugin.id()
    field :failed, MapSet.t(), default: MapSet.new()
    field :events, [event()], default: []
  end

  # What the line says

  @doc """
  Knows nothing yet, and waits for `supervised/1`. Takes the options of
  `Shifu.Kernel.Thread`, and whether another process of the line has had a setup.
  """
  @spec new(keyword(), boolean()) :: t()
  def new(opts, worked?) do
    fork = opts[:fork]

    struct!(__MODULE__,
      session_id: opts[:id],
      line: opts[:line],
      worked?: worked?,
      hibernate_after: Keyword.get(opts, :hibernate_after, :infinity),
      plugin_restart_delay: Keyword.get(opts, :plugin_restart_delay, @restart_delay),
      leftover_timeout: Keyword.fetch!(opts, :leftover_timeout),
      args: fork && fork.args,
      given: opts[:given] && opts[:given].(),
      tape: opts[:tape]
    )
  end

  @doc "Goes on once the supervisor of the plugins is there."
  @spec supervised(t()) :: t()
  def supervised(%__MODULE__{at: :supervisor} = plugins), do: read(plugins)
  # Another one, after the first broke. That each plugin is gone is heard of each.
  def supervised(%__MODULE__{} = plugins), do: plugins

  @doc "What the line has to do, in that order."
  @spec take_events(t()) :: {[event()], t()}
  def take_events(%__MODULE__{events: events} = plugins),
    do: {Enum.reverse(events), %{plugins | events: []}}

  @doc "How the processes of each plugin are doing."
  @spec states(t()) :: %{optional(Shifu.Plugin.id()) => PluginState.t()}
  def states(%__MODULE__{states: states}), do: states

  @doc "Whether a plugin isn't ready."
  @spec starting?(t()) :: boolean()
  def starting?(%__MODULE__{states: states}),
    do: Enum.any?(states, &match?({_plugin, :starting}, &1))

  @doc "Changes the list, once its turn comes. An event says what came of it."
  @spec change(t(), Runtime.from(), PluginList.change()) :: t()
  def change(%__MODULE__{} = plugins, from, change),
    do: next(%{plugins | queue: :queue.in({from, change}, plugins.queue)})

  @doc "The list of a change is on the Tape."
  @spec written(t(), PluginList.t()) :: t()
  def written(%__MODULE__{change: %{setup: %{data: data}} = change} = plugins, data),
    do: take_over(plugins, change)

  @doc "The list of a change is not on the Tape."
  @spec not_written(t(), Runtime.from()) :: t()
  def not_written(%__MODULE__{change: %{from: from}} = plugins, from),
    do: next(publish(tidy(%{plugins | change: nil})))

  @doc """
  The Tape has another list than the line was told, such as one that was still being
  written when this was read.
  """
  @spec outdated(t()) :: t()
  def outdated(%__MODULE__{} = plugins), do: over_again(plugins)

  @doc "Ends the plugins that are gone and aren't in `busy`, which have a tool that runs."
  @spec drain(t(), [Shifu.Plugin.id()]) :: t()
  def drain(%__MODULE__{} = plugins, busy) do
    {waiting, done} = Enum.split_with(plugins.draining, &(&1 in busy))
    if done == [], do: plugins, else: tidy(%{plugins | draining: waiting})
  end

  @doc "This fork is idle, so it holds nothing of the line it is from."
  @spec release(t()) :: t()
  def release(%__MODULE__{released?: true} = plugins), do: plugins

  def release(%__MODULE__{} = plugins),
    do: tell_parent(%{plugins | released?: true, fresh?: false})

  @doc """
  This fork goes on. What it shares may be about to end, so it asks for that as at its start,
  once no change of its own goes on.
  """
  @spec claim(t()) :: t()
  def claim(%__MODULE__{released?: true, at: nil, job: nil, change: nil} = plugins),
    do: ask_again(%{plugins | released?: false})

  def claim(%__MODULE__{} = plugins), do: plugins

  defp ask_again(plugins), do: plugins |> event(:down) |> ask_parent(plugins.setup.data)

  # What a fork says

  @doc "Tells a fork what there is, once nothing of that is about to change."
  @spec share(t(), pid()) :: t()
  def share(%__MODULE__{} = plugins, fork),
    do: next(%{plugins | askers: Enum.uniq([fork | plugins.askers])})

  @doc "Notes what a fork shares, with the forks it has itself."
  @spec shares(t(), pid(), [Shifu.Plugin.id()]) :: t()
  def shares(%__MODULE__{sharers: sharers} = plugins, fork, ids) when is_map_key(sharers, fork),
    do: tell_parent(%{plugins | sharers: %{sharers | fork => ids}})

  def shares(%__MODULE__{} = plugins, _gone, _ids), do: plugins

  # What the line it is from says

  @doc "Takes over what that line has."
  @spec inherit(t(), PluginList.t(), term()) :: t()
  def inherit(%__MODULE__{at: {:parent, on_tape}} = plugins, list, {configs, parts, without}) do
    plugins = %{
      plugins
      | at: nil,
        base: on_tape,
        inherited: {configs, parts},
        fresh?: true,
        without: Map.merge(plugins.without, without)
    }

    case own_list(plugins, on_tape, list) do
      {:ok, own} -> prepare(plugins, :load, own, own)
      {:error, reason} -> failed(plugins, reason)
    end
  end

  # It was asked once more since.
  def inherit(%__MODULE__{} = plugins, _list, _late), do: plugins

  @doc "What this line shares has ended, or is about to."
  @spec share_again(t()) :: t()
  def share_again(%__MODULE__{} = plugins), do: over_again(plugins)

  # What a plugin says

  @doc """
  Takes the news of a `Shifu.Kernel.Plugin`. The end of its processes may have to be
  looked into.
  """
  @spec hear(t(), pid(), Shifu.Plugin.id(), Plugin.news()) :: {:ok, t()} | {:lost, loss()}
  def hear(%__MODULE__{processes: processes} = plugins, pid, id, news) do
    case {processes[id], news} do
      {{:up, ^pid, _monitor}, :ended} ->
        {:lost, {:children, id, pid, plugins.has[id]}}

      {{:up, ^pid, _monitor}, news} ->
        {:ok, told(plugins, id, news)}

      # It was given up meanwhile.
      _late ->
        {:ok, plugins}
    end
  end

  @doc """
  Takes a message that is about the plugins, `:none` if it isn't.
  """
  @spec handle(t(), term()) :: {:ok, t()} | {:lost, loss()} | :none
  def handle(%__MODULE__{} = plugins, {__MODULE__, message}), do: {:ok, due(plugins, message)}

  def handle(%__MODULE__{} = plugins, {ref, answer} = message) when is_reference(ref) do
    case Enum.find(plugins.processes, &match?({_id, {:starting, %Task{ref: ^ref}}}, &1)) do
      {id, _starting} ->
        Process.demonitor(ref, [:flush])
        {:ok, started(plugins, id, answer)}

      nil ->
        answer(plugins, message)
    end
  end

  def handle(%__MODULE__{sharers: sharers} = plugins, {:DOWN, _monitor, :process, pid, _reason})
      when is_map_key(sharers, pid),
      do: {:ok, tell_parent(%{plugins | sharers: Map.delete(sharers, pid)})}

  def handle(%__MODULE__{} = plugins, {:DOWN, monitor, :process, pid, reason} = message) do
    case Enum.find(plugins.processes, &monitored?(&1, monitor)) do
      {id, {:up, _pid, _monitor}} -> {:lost, {:plugin, id, pid, reason}}
      {id, {:leaving, _monitor}} -> {:ok, go_on(forget(plugins, id))}
      nil -> answer(plugins, message)
    end
  end

  def handle(%__MODULE__{} = plugins, message), do: answer(plugins, message)

  @doc "Goes on with what has broken."
  @spec broke(t(), loss()) :: t()
  # Those that came after them may run by now.
  def broke(%__MODULE__{} = plugins, {:children, id, pid, told}) do
    if match?({:up, ^pid, _monitor}, plugins.processes[id]) and plugins.has[id] == told,
      do: moved(plugins, id, :ended, {:plugin_processes_stopped, id}),
      else: plugins
  end

  def broke(%__MODULE__{} = plugins, {:plugin, id, pid, reason}) do
    case plugins.processes[id] do
      {:up, ^pid, _monitor} -> plugins |> crashed(id, reason) |> event({:gone, id, pid})
      # It was to end when the line heard that it broke.
      {:leaving, _monitor} -> go_on(forget(plugins, id))
    end
  end

  defp monitored?({_id, {:up, _pid, monitor}}, monitor), do: true
  defp monitored?({_id, {:leaving, monitor}}, monitor), do: true
  defp monitored?(_another, _monitor), do: false

  defp answer(%{reading: ref} = plugins, {ref, answer}) when ref != nil do
    Process.demonitor(ref, [:flush])
    unread? = match?({:error, _reason}, answer)
    {:ok, decide(%{plugins | at: nil, reading: nil, unread?: unread?}, answer)}
  end

  defp answer(_plugins, _message), do: :none

  # What this has sent itself
  defp due(%{at: :pause} = plugins, :read_again), do: read(plugins)

  defp due(plugins, {:start, id, ref}) do
    if plugins.processes[id] == {:waiting, ref}, do: start(plugins, id), else: plugins
  end

  defp due(plugins, _late), do: plugins

  defp later(message, delay), do: Process.send_after(self(), {__MODULE__, message}, delay)

  defp event(plugins, event), do: %{plugins | events: [event | plugins.events]}

  # Which list it is

  # Everything starts over, also what is being asked. What runs goes on until it is clear
  # that it isn't as it should be.
  defp over_again(plugins) do
    :ok = tell_sharers(plugins)

    plugins =
      case plugins.job do
        {{:change, from}, _config, _data, _base} -> event(plugins, {:refused, from, :restarted})
        _load_or_none -> plugins
      end

    %{plugins | job: nil, asking: nil, change: nil} |> event(:over_again) |> read() |> publish()
  end

  # One that is still going on is too old by then.
  defp read(%{tape: tape, line: line} = plugins) do
    %Task{ref: ref} =
      Task.async(fn -> Crash.private(fn -> Storage.plugin_list(tape, line) end) end)

    %{plugins | at: :list, reading: ref}
  end

  defp decide(plugins, {:error, reason}), do: failed(plugins, reason)

  defp decide(%{line: @main} = plugins, {:ok, on_tape, empty?}) do
    case PluginList.decide(plugins.given, on_tape, empty?) do
      {:ok, data} -> prepare(plugins, :load, data, on_tape)
      {:error, reason} -> failed(plugins, reason)
    end
  end

  defp decide(plugins, {:ok, on_tape, _empty?}), do: ask_parent(plugins, on_tape)

  # What that line has, which may take until it is ready.
  defp ask_parent(plugins, on_tape) do
    cast_parent(plugins, {:share, self()})
    %{plugins | at: {:parent, on_tape}}
  end

  # A call of a tool still has the name of a list, which may be gone by now.
  defp own_list(plugins, nil, list) do
    with {:ok, args} <- PluginList.for_fork(list, plugins.args.()),
         do: {:ok, PluginList.of_fork(list, Map.get(args, :plugins))}
  end

  defp own_list(_plugins, on_tape, _list), do: {:ok, on_tape}

  # What the plugins bring

  # `base` is what is on the Tape now.
  defp prepare(plugins, job, data, base) do
    case Config.new(PluginList.plugins(data)) do
      {:ok, config} ->
        plugins = if job == :load, do: listed(plugins, config), else: plugins
        ask(%{plugins | job: {job, config, data, base}}, config.pipeline.init, [])

      {:error, reason} ->
        prepared(plugins, job, {:error, reason})
    end
  end

  # So the status says which plugins the line waits for.
  defp listed(plugins, config) do
    states = Map.new(ids(config), &{&1, Map.get(plugins.states, &1, :starting)})
    %{plugins | states: states}
  end

  defp ask(%{job: {job, config, data, base}} = plugins, [], parts) do
    result =
      with {:ok, setup} <-
             Setup.finish(config, plugins.session_id, Enum.reverse(parts), data.tools),
           :ok <- PluginList.storable(data),
           do: {:ok, %{setup | state: skip(plugins, setup.state), data: data, base: base}}

    prepared(%{plugins | job: nil, asking: nil}, job, result)
  end

  # One that is as it was has nothing new to say.
  defp ask(plugins, [plugin | later], parts) do
    case known(plugins, plugin) || left_out(plugins, plugin) do
      nil -> tell_to_ask(%{plugins | asking: {plugin, later, parts, false}})
      part -> ask(plugins, later, [part | parts])
    end
  end

  # Without its tools, its state and its processes. A change that configures it in another
  # way has it asked.
  defp left_out(plugins, plugin) do
    if is_map_key(plugins.without, plugin), do: {PluginConfig.id(plugin), %{}}
  end

  defp skip(plugins, state) do
    for plugin <- state.config.plugins,
        crash = plugins.without[plugin],
        reduce: state,
        do: (state -> State.skip(state, crash))
  end

  defp known(%{without: without}, plugin) when is_map_key(without, plugin), do: nil

  defp known(plugins, plugin),
    do: part_of(plugins.inherited, plugin) || part_of(own(plugins), plugin)

  defp own(%{setup: nil}), do: {[], []}
  defp own(%{setup: setup}), do: {setup.state.config.plugins, setup.parts}

  defp part_of({configs, parts}, plugin) do
    if plugin in configs, do: List.keyfind(parts, PluginConfig.id(plugin), 0)
  end

  defp tell_to_ask(%{asking: {plugin, later, parts, false}} = plugins) do
    id = PluginConfig.id(plugin)

    case plugins.processes[id] do
      nil ->
        start(plugins, id)

      {:up, pid, _monitor} ->
        :ok = Plugin.ask_init(pid, plugin)
        %{plugins | asking: {plugin, later, parts, true}}

      _not_there ->
        plugins
    end
  end

  defp tell_to_ask(plugins), do: plugins

  defp prepared(plugins, :load, {:ok, setup}), do: loaded(plugins, setup)
  defp prepared(plugins, :load, {:error, reason}), do: failed(plugins, reason)

  defp prepared(plugins, {:change, from}, {:error, reason}),
    do: plugins |> event({:refused, from, reason}) |> tidy() |> next()

  defp prepared(%{setup: before} = plugins, {:change, from}, {:ok, setup}) do
    warn_unmarked(setup, before.state.config.plugins)
    # One that stays as it was goes on to share what it shares.
    same =
      for plugin <- setup.state.config.plugins, plugin in before.state.config.plugins, do: plugin

    shared =
      for plugin <- same, PluginConfig.id(plugin) in plugins.shared, do: PluginConfig.id(plugin)

    setup = without_shared(setup, shared)
    kept = ids(setup)
    restart = for id <- kept -- shared, processes(setup, id) != processes(before, id), do: id

    if ends_shared?(plugins, from, Enum.concat(restart, ids(before) -- kept)) do
      plugins |> event({:refused, from, :busy}) |> tidy() |> next()
    else
      # Not known while processes are to change, as of now: the line takes the list over
      # before this hears that it is written.
      change = %{from: from, setup: setup, restart: restart}
      publish(event(%{plugins | change: change}, {:change, from, setup}))
    end
  end

  # A rewind waits for the forks to be done, so what they still hold doesn't count.
  defp ends_shared?(_plugins, {_from, %{}}, _ids), do: false

  defp ends_shared?(plugins, _from, ids) do
    held = plugins.sharers |> Map.values() |> Enum.concat()
    Enum.any?(ids, &(&1 in held and processes(plugins.setup, &1) != []))
  end

  # Those it shares are running already.
  defp without_shared(setup, shared),
    do: %{setup | children: Enum.reject(setup.children, fn {id, _children} -> id in shared end)}

  defp loaded(%{inherited: {inherited, _parts}} = plugins, setup) do
    shared =
      for plugin <- setup.state.config.plugins, plugin in inherited, do: PluginConfig.id(plugin)

    setup = without_shared(setup, shared)
    {known, _parts} = own(plugins)
    warn_unmarked(setup, inherited ++ known)

    if plugins.setup == nil and setup.state.config.pipeline.propose == [],
      do: warn_no_propose(plugins)

    %{plugins | setup: setup, shared: shared, worked?: true, tries: %{}}
    |> event({:setup, setup})
    |> follow()
  end

  # The Tape has the new list.
  defp take_over(plugins, %{setup: setup}) do
    setup = %{setup | base: setup.data}
    own = for {id, _children} <- setup.children, do: id
    shared = for id <- ids(setup), id in plugins.shared, id not in own, do: id
    follow(%{plugins | setup: setup, shared: shared, change: nil})
  end

  # What went wrong

  # A fork that is on the Tape goes on asking, as any line does that has worked. So does one
  # that couldn't read it.
  defp failed(%{worked?: worked?, base: base, line: line, unread?: unread?} = plugins, reason)
       when worked? or (line != @main and (base != nil or unread?)) do
    what = what(plugins, reason)
    count = Map.get(plugins.tries, what, 0) + 1
    plugins = %{plugins | tries: Map.put(plugins.tries, what, count)}

    # Only what went wrong this time is counted, as it may hide another one.
    plugins =
      if is_struct(reason, PluginCrash),
        do: event(plugins, {:notice, {:plugin_crashed, reason}}),
        else: plugins

    cond do
      what == :tape ->
        delay = min(@first_retry * Integer.pow(2, min(count, 10) - 1), @last_retry)
        plugins |> event({:storage_failed, reason}) |> pause(delay)

      count <= @retries ->
        pause(plugins, plugins.plugin_restart_delay)

      what == :setup ->
        give_up(plugins, reason)

      true ->
        over(plugins, plugins.broke, reason)
    end
  end

  defp failed(plugins, reason),
    do: event(plugins, {:not_set_up, reason})

  defp what(%{unread?: true}, _reason), do: :tape
  defp what(_plugins, %PluginCrash{plugin: id}), do: id
  defp what(_plugins, _reason), do: :setup

  defp pause(plugins, delay) do
    later(:read_again, delay)
    %{plugins | at: :pause}
  end

  # Whatever needs the plugin is found out as the list is asked for once more.
  defp over(plugins, plugin, %PluginCrash{plugin: id} = crash) do
    plugins = event(plugins, {:notice, {:plugin_failed, id}})

    if plugin.on_crash == :skip,
      do: over_again(%{plugins | without: Map.put(plugins.without, plugin, crash)}),
      else: give_up(plugins, {:plugin_crashed, id})
  end

  defp give_up(plugins, reason),
    do: event(%{plugins | given_up?: true}, {:give_up, reason})

  # The `Shifu.Kernel.Plugin` of each plugin

  defp start(plugins, id) do
    arg = %{
      session_id: plugins.session_id,
      line: plugins.line,
      id: id,
      owner: self(),
      hibernate_after: plugins.hibernate_after
    }

    put_in(
      plugins.processes[id],
      {:starting, Plugins.start_plugin(arg, plugins.leftover_timeout)}
    )
  end

  defp started(plugins, id, {:ok, pid}) do
    crashes =
      case plugins.crashes do
        %{^id => {count, nil}} = crashes -> %{crashes | id => {count, monotonic()}}
        crashes -> crashes
      end

    plugins = put_in(plugins.processes[id], {:up, pid, Process.monitor(pid)})
    %{plugins | crashes: crashes} |> tidy() |> go_on()
  end

  # The supervisor isn't there, or it broke and what it had before is still ending.
  defp started(plugins, id, _unavailable), do: start_later(plugins, id, @soon)

  defp start_later(plugins, id, delay) do
    ref = make_ref()
    later({:start, id, ref}, delay)
    put_in(plugins.processes[id], {:waiting, ref})
  end

  defp forget(plugins, id),
    do: %{
      plugins
      | processes: Map.delete(plugins.processes, id),
        has: Map.delete(plugins.has, id)
    }

  defp told_no_more(%{telling: id} = plugins, id), do: %{plugins | telling: nil}
  defp told_no_more(plugins, _id), do: plugins

  # Ends those that nobody needs.
  defp tidy(plugins) do
    needed = needed(plugins)

    Enum.reduce(plugins.processes, plugins, fn {id, process}, plugins ->
      if id in needed, do: plugins, else: leave(plugins, id, process)
    end)
  end

  defp leave(plugins, id, {:up, pid, monitor}) do
    :ok = Plugin.stop(pid)
    # It says no more what came of what it was told.
    put_in(forget(told_no_more(plugins, id), id).processes[id], {:leaving, monitor})
  end

  defp leave(plugins, id, {:waiting, _ref}), do: forget(plugins, id)
  # Its turn comes once it is there.
  defp leave(plugins, _id, _starting_or_leaving), do: plugins

  defp needed(plugins) do
    asked =
      case plugins.job do
        {_job, config, _data, _base} -> ids(config)
        nil -> []
      end

    changed = if plugins.change, do: ids(plugins.change.setup), else: []
    Enum.concat([wanted(plugins), plugins.draining, asked, changed])
  end

  # Those of the list that are to have a process.
  defp wanted(%{setup: nil}), do: []

  defp wanted(%{setup: setup, without: without}) do
    for plugin <- setup.state.config.plugins,
        not is_map_key(without, plugin),
        do: PluginConfig.id(plugin)
  end

  # Its processes end with it, and so does what it was at.
  defp crashed(plugins, id, reason) do
    :ok = abandon(plugins, id)
    :ok = Plugins.end_tasks(key(plugins))
    if processes(plugins.setup, id) != [], do: tell_sharers(plugins)
    crash = %PluginCrash{plugin: id, callback: nil, reason: {:exit, Crash.without_args(reason)}}
    plugins = plugins |> told_no_more(id) |> forget(id) |> refuse(id, crash)

    case configured(plugins, id) do
      # The last call of a plugin that is gone or left out, or a change that isn't written,
      # goes on without it.
      nil -> go_on(%{plugins | draining: List.delete(plugins.draining, id)})
      plugin -> plugins |> event({:notice, {:plugin_crashed, crash}}) |> try_again(plugin, crash)
    end
  end

  # One that somebody else is still to end is killed only if it answers nobody.
  defp abandon(plugins, id) do
    case Names.whereis({:plugin_children, key(plugins), id}) do
      nil ->
        :ok

      supervisor when plugins.telling == id ->
        PluginChildren.kill(supervisor)

      supervisor ->
        {:ok, _pid} = Task.start(PluginChildren, :stop, [supervisor])
        :ok
    end
  end

  # Whoever waits for a change that it was asked for can try that again.
  defp refuse(
         %{
           job: {{:change, from}, _config, _data, _base},
           asking: {plugin, _later, _parts, true}
         } = plugins,
         id,
         crash
       ) do
    if PluginConfig.id(plugin) == id do
      event(%{plugins | job: nil, asking: nil}, {:refused, from, %{crash | callback: :init}})
    else
      plugins
    end
  end

  defp refuse(plugins, _id, _crash), do: plugins

  # As it is on the line now, or is about to be with a start.
  defp configured(plugins, id) do
    {configs, _parts} = own(plugins)

    asked =
      case plugins.job do
        {:load, config, _data, _base} -> config.plugins
        _a_change_or_none -> []
      end

    Enum.find(
      asked ++ configs,
      &(PluginConfig.id(&1) == id and not is_map_key(plugins.without, &1))
    )
  end

  defp try_again(plugins, plugin, crash) do
    count = crashed_in_a_row(plugins.crashes[crash.plugin]) + 1

    if count <= @retries do
      # Whatever it was told, the next one has to be told again.
      again? = &(&1 == crash.plugin or &1 in plugins.left)

      asking =
        case plugins.asking do
          {^plugin, later, parts, _told?} -> {plugin, later, parts, false}
          asking -> asking
        end

      %{plugins | asking: asking, left: Enum.filter(wanted(plugins), again?)}
      |> put_in([Access.key(:crashes), crash.plugin], {count, nil})
      |> put_in([Access.key(:states), crash.plugin], :starting)
      |> event(:down)
      |> publish()
      |> start_later(crash.plugin, plugins.plugin_restart_delay)
      |> go_on()
    else
      over(%{plugins | crashes: Map.delete(plugins.crashes, crash.plugin)}, plugin, crash)
    end
  end

  defp crashed_in_a_row({count, since}),
    do: if(monotonic() - since < @quiet, do: count, else: 0)

  defp crashed_in_a_row(nil), do: 0

  defp monotonic, do: System.monotonic_time(:millisecond)

  # What each plugin is told

  # Has every plugin be as the setup says, one after the other. Those of before go on
  # where nothing has changed for them.
  defp follow(plugins) do
    left = for id <- wanted(plugins), plugins.has[id] != to_tell(plugins, id), do: id
    states = Map.new(ids(plugins.setup), &{&1, state(plugins, &1, &1 in left)})

    # Those that are gone, or left out, stay until none of their tools runs.
    draining = Map.keys(plugins.has) -- wanted(plugins)

    %{plugins | left: left, states: states, draining: draining}
    |> tidy()
    |> publish()
    |> tell_parent()
    |> go_on()
  end

  defp to_tell(plugins, id) do
    {configs, parts} = own(plugins)
    plugin = Enum.find(configs, &(PluginConfig.id(&1) == id))
    {plugin, List.keyfind(parts, id, 0), processes(plugins.setup, id)}
  end

  defp state(plugins, id, told?) do
    children = processes(plugins.setup, id)
    before = plugins.states[id]

    cond do
      match?(%{^id => {_count, nil}}, plugins.crashes) -> PluginState.new(true)
      children == [] -> PluginState.new(false)
      not told? -> before
      before == :running and match?(%{^id => {_plugin, _part, ^children}}, plugins.has) -> before
      true -> PluginState.new(true)
    end
  end

  defp go_on(plugins), do: plugins |> tell_to_ask() |> tell_next()

  defp tell_next(%{telling: nil, left: [id | later]} = plugins) do
    case plugins.processes[id] do
      nil ->
        start(plugins, id)

      {:up, pid, _monitor} ->
        {plugin, _part, children} = told = to_tell(plugins, id)
        :ok = Plugin.set_up(pid, plugin, children)
        plugins = put_in(plugins.states[id], state(plugins, id, true))
        put_in(%{plugins | left: later, telling: id}.has[id], told)

      _not_there ->
        plugins
    end
  end

  defp tell_next(plugins), do: next(plugins)

  # What came of it

  defp told(%{asking: {plugin, later, parts, true}} = plugins, _id, {:init, plugin, result}) do
    case result do
      {:ok, part} ->
        without = Map.delete(plugins.without, plugin)
        ask(%{plugins | asking: nil, without: without}, later, [part | parts])

      {:crash, crash} ->
        {job, _config, _data, _base} = plugins.job
        prepared(%{plugins | job: nil, asking: nil, broke: plugin}, job, {:error, crash})
    end
  end

  # What it was asked for has come to nothing meanwhile.
  defp told(plugins, _id, {:init, _plugin, _result}), do: plugins

  defp told(plugins, id, {:started, keys}) do
    keys = MapSet.union(plugins.keys, MapSet.new(keys))
    plugins = %{plugins | keys: keys, failed: MapSet.delete(plugins.failed, id)}
    happened(plugins, id, :started, {:plugin_processes_started, id})
  end

  defp told(plugins, id, {:failed, reason}) do
    plugins = %{plugins | failed: MapSet.put(plugins.failed, id)}
    happened(plugins, id, :failed, {:plugin_processes_failed, id, reason})
  end

  defp happened(plugins, id, event, notice),
    do: %{plugins | telling: nil} |> moved(id, event, notice) |> publish() |> tell_next()

  defp moved(plugins, id, event, notice) do
    case PluginState.next(plugins.states[id], event) do
      {:ok, state} -> event(put_in(plugins.states[id], state), {:notice, notice})
      :error -> plugins
    end
  end

  # What waits until nothing is about to change

  # What an idle fork had may be gone by now, so it asks for that itself before it answers.
  defp next(
         %{setup: %{}, at: nil, job: nil, change: nil, left: [], telling: nil, given_up?: false} =
           plugins
       )
       when plugins.released? and not plugins.fresh? and plugins.askers != [],
       do: ask_again(plugins)

  defp next(
         %{setup: %{}, at: nil, job: nil, change: nil, left: [], telling: nil, given_up?: false} =
           plugins
       ),
       do: plugins |> answer_forks() |> next_change()

  defp next(plugins), do: plugins

  # Until it says what it shares, a fork counts as sharing all of it.
  defp answer_forks(%{askers: []} = plugins), do: plugins

  defp answer_forks(%{setup: setup, askers: askers} = plugins) do
    inherited = {setup.state.config.plugins, setup.parts, plugins.without}

    for fork <- askers do
      unless is_map_key(plugins.sharers, fork), do: Process.monitor(fork)
      GenServer.cast(fork, {:shared, setup.data, inherited})
    end

    sharers = Map.merge(plugins.sharers, Map.new(askers, &{&1, ids(setup)}))
    tell_parent(%{plugins | askers: [], sharers: sharers, fresh?: false})
  end

  defp next_change(plugins) do
    case :queue.out(plugins.queue) do
      {{:value, {from, change}}, queue} -> make(%{plugins | queue: queue}, from, change)
      {:empty, _queue} -> plugins
    end
  end

  defp make(%{setup: %{data: list}} = plugins, from, change) do
    case PluginList.change(list, change) do
      {:ok, data} -> prepare(plugins, {:change, from}, data, list)
      {:error, reason} -> plugins |> event({:refused, from, reason}) |> next()
    end
  end

  # What other lines have to know

  # Beside the name of a fork's process, what `Shifu.Kernel.LineName` goes by.
  defp publish(%{line: @main} = plugins), do: plugins

  defp publish(plugins) do
    known = if settled?(plugins), do: plugins.keys

    _value =
      Registry.update_value(Shifu.Registry, {:thread, key(plugins)}, fn _before -> known end)

    plugins
  end

  defp settled?(plugins) do
    changing? = match?(%{restart: [_first | _rest]}, plugins.change)
    failed? = Enum.any?(ids(plugins.setup), &(&1 in plugins.failed))
    # Calls don't wait for one that has no processes here.
    starting? = Enum.any?([plugins.telling | plugins.left], &(processes(plugins.setup, &1) != []))
    plugins.at == nil and not (starting? or changing? or failed?)
  end

  # What this line and its forks have of the processes further up.
  defp tell_parent(plugins) do
    shared = if plugins.released?, do: [], else: plugins.shared
    held = Enum.concat([shared | Map.values(plugins.sharers)])
    own = for {id, {_plugin, _part, [_first | _rest]}} <- plugins.has, do: id
    cast_parent(plugins, {:shares, self(), Enum.uniq(held) -- own})
    plugins
  end

  defp cast_parent(%{line: @main}, _message), do: :ok

  defp cast_parent(plugins, message),
    do: GenServer.cast(Names.via({:thread, parent_key(plugins)}), message)

  defp tell_sharers(plugins) do
    for {fork, _ids} <- plugins.sharers, do: GenServer.cast(fork, :share_again)
    :ok
  end

  defp key(plugins), do: Names.line(plugins.session_id, plugins.line)
  defp parent_key(plugins), do: Names.line(plugins.session_id, Lines.parent(plugins.line))

  # The plugins of a setup

  defp ids(nil), do: []
  defp ids(%Setup{state: %{config: config}}), do: ids(config)
  defp ids(%Config{plugins: plugins}), do: Enum.map(plugins, &PluginConfig.id/1)

  defp processes(nil, _id), do: []

  defp processes(setup, id) do
    case List.keyfind(setup.children, id, 0) do
      {_id, children} -> children
      nil -> []
    end
  end

  # Warnings

  # Whether it may be skipped is for whoever wrote it to say, or for the application.
  defp warn_unmarked(setup, known) do
    marked = for {module, opts} <- setup.data.plugins, opts[:on_crash], do: {module, opts[:as]}

    for %{module: module, as: as} = plugin <- setup.state.config.plugins,
        plugin not in known,
        {module, as} not in marked,
        Shifu.Plugin.mark(module) == nil,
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
  defp warn_no_propose(plugins) do
    Logger.warning(
      "no plugin of the shifu Session #{plugins.session_id} has a propose/1: " <>
        "it records what it is sent, and does nothing by itself"
    )
  end
end
