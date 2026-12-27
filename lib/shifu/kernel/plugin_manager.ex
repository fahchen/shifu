defmodule Shifu.Kernel.PluginManager do
  @moduledoc """
  Asks the plugins of a Session what they bring, and starts their processes.

  It asks `init` one plugin after the other, each in a `Shifu.Kernel.EntryPipeline`,
  and keeps what came of it, for a branch or an agent that starts again. Then it
  starts the processes, plugin by plugin. They may take their time, and may call the
  agent while they start. So it, the agent and the branch only send messages to each
  other, and none waits for another.

  The agent has the list of plugins, and hears how asking them went, because it
  knows who waits for that. The branch gets what they brought and how their
  processes are doing.

  A manager that starts again ends what the one before it left, and asks anew.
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
  alias Shifu.Kernel.Setup
  alias Shifu.Plugin

  # Between two tries to ask again after a restart.
  @first_retry 200
  @last_retry 60_000

  @typedoc "What became of the processes of a plugin."
  @type outcome :: {:started, pid()} | {:failed, term()}

  typed_structor do
    @typedoc """
      * `config` - what the agent has told, `nil` until then
      * `asking` - the plugin that is asked now, those after it, what the ones before
        it brought, and the task
      * `result` - of asking all of them, once that is there
      * `retrying?` - that failed, and it goes on to ask until it works
      * `outcomes` - of the processes that were started
      * `left` - the plugins whose processes are still to be started
    """

    field :id, String.t(), enforce: true
    field :config, Config.t()
    field :choice, %{optional(String.t()) => Plugin.id()}
    field :asking, {PluginConfig.t(), [PluginConfig.t()], [Setup.part()], EntryPipeline.t()}
    field :result, {:ok, Setup.t()} | {:error, term()}
    field :retrying?, boolean(), default: false
    field :delay, pos_integer(), default: @first_retry
    field :outcomes, %{optional(Plugin.id()) => outcome()}, default: %{}
    field :left, [{Plugin.id(), [Supervisor.child_spec()]}], default: []
  end

  @doc "Starts the manager of the Session with that ID."
  @spec start_link(String.t()) :: GenServer.on_start()
  def start_link(session_id) do
    name = Names.via({:plugin_manager, session_id})
    GenServer.start_link(__MODULE__, session_id, name: name)
  end

  @impl GenServer
  def init(session_id), do: {:ok, %__MODULE__{id: session_id}, {:continue, :hello}}

  # The branch first, so it has stopped watching what is ended then.
  @impl GenServer
  def handle_continue(:hello, state) do
    tell_branch(state, {:plugin_manager, self()})
    tell_agent(state, {:plugin_manager, self()})

    for {id, _pid, _type, _modules} <- Supervisor.which_children(plugins(state)),
        id != __MODULE__,
        do: Supervisor.terminate_child(plugins(state), id)

    :ok = EntryPipeline.end_orphans(pipelines(state))
    {:noreply, state}
  end

  @impl GenServer
  def handle_cast({:config, config, choice}, %{config: nil} = state) do
    state = %{state | config: config, choice: choice}
    {:noreply, ask(state, config.pipeline.init, [])}
  end

  # From an agent that started again.
  def handle_cast({:config, _config, _choice}, %{result: result, retrying?: false} = state)
      when result != nil do
    tell_agent(state, {:setup, self(), result, false})
    {:noreply, state}
  end

  # The answer is on its way.
  def handle_cast({:config, _config, _choice}, state), do: {:noreply, state}

  # From a branch that started again.
  def handle_cast(:tell_branch, %{result: result, retrying?: false} = state)
      when result != nil do
    tell_branch(state, {:setup, self(), result, false})
    for {plugin, outcome} <- state.outcomes, do: tell_branch(state, {:plugin, plugin, outcome})
    {:noreply, state}
  end

  def handle_cast(:tell_branch, state), do: {:noreply, state}

  def handle_cast(:retry, state) do
    Process.send_after(self(), :retry, state.delay)
    delay = min(state.delay * 2, @last_retry)
    {:noreply, %{state | retrying?: true, delay: delay}}
  end

  def handle_cast(message, state), do: {:noreply, news(state, message)}

  @impl GenServer
  def handle_info(:retry, state),
    do: {:noreply, ask(%{state | result: nil}, state.config.pipeline.init, [])}

  def handle_info(:start, %{left: [{plugin, children} | left]} = state) do
    outcome = start(state, plugin, children)
    tell_branch(state, {:plugin, plugin, outcome})
    state = %{state | left: left, outcomes: Map.put(state.outcomes, plugin, outcome)}
    {:noreply, start_next(state)}
  end

  def handle_info(message, state), do: {:noreply, news(state, message)}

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

  defp ask(state, [], parts) do
    result = Setup.finish(state.config, state.id, Enum.reverse(parts), state.choice)
    answer(state, result)
  end

  defp ask(state, [plugin | later], parts) do
    agent = Names.via({:agent, state.id})
    # It may fetch what it needs, and only who started the Session waits for that.
    patient = %{plugin | timeout: plugin.init_timeout}
    fun = fn -> PluginConfig.call(patient, :init, [agent, patient.opts]) end
    task = EntryPipeline.start(pipelines(state), fun, %{})
    %{state | asking: {plugin, later, parts, task}}
  end

  # What a task says, or what has become of it.
  defp news(%{asking: {plugin, later, parts, task}} = state, message) do
    case EntryPipeline.news(task, message) do
      {:done, answer, notices} -> part(state, plugin, answer, notices, later, parts)
      {:crash, crash} -> answer(state, {:error, crash})
      {:goes_on, task} -> %{state | asking: {plugin, later, parts, task}}
      :none -> state
    end
  end

  defp news(state, _late), do: state

  defp part(state, plugin, answer, notices, later, parts) do
    warn(notices)

    case Setup.part(plugin, answer) do
      {:ok, part} -> ask(state, later, [part | parts])
      {:crash, crash} -> answer(state, {:error, crash})
    end
  end

  defp answer(state, result) do
    setup = {:setup, self(), result, state.retrying?}
    # The branch first: whoever the agent answers may ask it at once.
    tell_branch(state, setup)
    tell_agent(state, setup)
    state = %{state | asking: nil, result: result}

    case result do
      {:ok, setup} -> start_next(%{state | retrying?: false, left: setup.children})
      {:error, _reason} -> state
    end
  end

  # One per message, so that others get their turn in between.
  defp start_next(%{left: []} = state), do: state

  defp start_next(state) do
    send(self(), :start)
    state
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

  defp start(state, plugin, children) do
    spec = Supervisor.child_spec({PluginChildren, {state.id, plugin}}, id: plugin)
    {:ok, supervisor} = Supervisor.start_child(plugins(state), spec)

    case start_all(children, supervisor) do
      :ok ->
        {:started, supervisor}

      {:error, reason} ->
        # None of them without the others.
        _gone = Supervisor.terminate_child(plugins(state), plugin)
        {:failed, Crash.without_args(reason)}
    end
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

  defp tell_agent(state, message), do: GenServer.cast(Names.via({:agent, state.id}), message)
  defp tell_branch(state, message), do: GenServer.cast(Names.via({:branch, state.id}), message)

  defp plugins(state), do: Names.via({:plugins, state.id})
  defp pipelines(state), do: Names.via({:entry_pipelines, state.id})
end
