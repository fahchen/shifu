defmodule Shifu.Kernel.Agent do
  @moduledoc """
  The process that owns a Session and is the only one to write to its Tape.

  It takes one message at a time. Each one leads to at most one group of
  entries, and the sender gets an answer once that group is written. What to do
  next is decided afterwards, with an `:advance` that this process sends to
  itself: it lines up behind everything that has already arrived, so a stop that
  is waiting takes effect before the next call starts.

  Plugins run in another process, see `Shifu.Kernel.Rounds`. While they are being
  asked, this one puts off whatever arrives and takes it up in the same order once
  they have answered. It doesn't put off a stop, a question for the status, or what a
  tool shows while it works: nothing of that has to do with plugins.

  When the Tape can't be written, this process computes the Session again from
  the Tape without exiting. A storage that is down for a while would otherwise
  use up the restarts of the supervisor and take the running calls with it.
  After a crash of this process the same code runs.

  The processes of plugins start after this one, which keeps track of them. Until none
  of them is starting any more, it writes what it is sent and ends what is stopped, but
  starts nothing and asks for no proposal.

  A Session may be idle for days between two inputs. So after a while without a
  message this process hibernates, which frees what earlier messages have left in its
  memory.
  """

  use GenServer
  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginStarter
  alias Shifu.Kernel.PluginState
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Status
  alias Shifu.Kernel.Subscribers
  alias Shifu.Plugin

  @typep message :: {:call, term(), GenServer.from()} | {:cast, term()} | {:info, term()}

  typed_structor do
    @typedoc """
      * `put_off` - what arrived while plugins were being asked
      * `plugins` - how the processes of each are doing
      * `monitors` - the supervisor of each whose processes run
    """

    field :runtime, Runtime.t(), enforce: true
    field :put_off, :queue.queue(message()), default: :queue.new()
    field :plugins, %{optional(Plugin.id()) => PluginState.t()}, enforce: true
    field :monitors, %{optional(reference()) => {Plugin.id(), pid()}}, default: %{}
  end

  @doc """
  Starts the process.

    * `:state` - the state for an empty Tape
    * `:tape` - where the entries are
    * `:snapshot_every` - number of entries between two snapshots
    * `:max_proposals` - how many in a row, without a message in between
    * `:with_processes` - the plugins that bring processes
    * `:hibernate_after` - milliseconds without a message
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :state).session.id
    idle = Keyword.take(opts, [:hibernate_after])
    GenServer.start_link(__MODULE__, opts, [name: Names.via({:agent, session_id})] ++ idle)
  end

  @impl GenServer
  def init(opts) do
    state = Keyword.fetch!(opts, :state)
    session_id = state.session.id

    calls = %Calls{session_id: session_id, tools: state.config.tools}

    runtime = %Runtime{
      initial: state,
      tape: Keyword.fetch!(opts, :tape),
      subscribers: Subscribers.new(session_id),
      calls: calls,
      snapshot_every: Keyword.fetch!(opts, :snapshot_every),
      max_proposals: Keyword.fetch!(opts, :max_proposals)
    }

    ids = Enum.map(state.config.plugins, &PluginConfig.id/1)
    with_processes = Keyword.get(opts, :with_processes, [])
    plugins = Map.new(ids, &{&1, PluginState.new(&1 in with_processes)})
    agent = %__MODULE__{runtime: runtime, plugins: plugins}
    {:ok, Enum.reduce(PluginStarter.done(session_id), agent, &before/2), {:continue, :rebuild}}
  end

  # What happened before this process started, and an agent before this one was told.
  defp before({plugin, :failed}, agent), do: move!(agent, plugin, :failed)

  # If that supervisor is gone by now, the monitor says so at once.
  defp before({plugin, {:started, supervisor}}, agent),
    do: agent |> move!(plugin, :started) |> watch(plugin, supervisor)

  defp move!(agent, plugin, event) do
    {:ok, state} = PluginState.next(agent.plugins[plugin], event)
    put_in(agent.plugins[plugin], state)
  end

  @impl GenServer
  def handle_continue(:rebuild, agent), do: {:noreply, rebuild(agent)}

  @impl GenServer
  def handle_call(:status, _from, agent),
    do: {:reply, Status.of(agent.runtime, agent.plugins), agent}

  def handle_call({:output, call_id, chunk}, _from, agent),
    do: {:reply, :ok, update(agent, &CallFlow.output(&1, call_id, chunk))}

  def handle_call({:stop, entry}, _from, %{runtime: %{round: nil}} = agent) do
    {reply, runtime} = private(fn -> Runtime.stop(%{agent.runtime | steps: 0}, entry) end)
    {:reply, reply, %{agent | runtime: runtime}}
  end

  def handle_call({:stop, entry}, from, agent),
    do: {:noreply, agent |> update(&Rounds.stop(&1, entry, from)) |> catch_up()}

  def handle_call(request, from, agent), do: {:noreply, arrived(agent, {:call, request, from})}

  @impl GenServer
  def handle_cast(message, agent), do: {:noreply, arrived(agent, {:cast, message})}

  @impl GenServer
  def handle_info(message, agent), do: {:noreply, arrived(agent, {:info, message})}

  # For the log, if this process breaks. The state holds the whole Session and the
  # options of the plugins. A message may be a result that no plugin has checked.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, agent} -> {:state, outline(agent.runtime)}
      {:message, _message} -> {:message, :hidden}
      {:log, _events} -> {:log, []}
      {:reason, reason} -> {:reason, Crash.without_args(reason)}
    end)
  end

  defp outline(runtime) do
    %{
      session_id: Runtime.session_id(runtime),
      position: if(runtime.kernel, do: runtime.kernel.session.position, else: :rebuilding),
      open_calls: Map.keys(runtime.calls.open),
      asking_plugins?: runtime.round != nil
    }
  end

  defp arrived(%{runtime: %{round: nil}} = agent, message),
    do: agent |> handle(message) |> catch_up()

  defp arrived(agent, {:call, _request, _from} = message), do: put_off(agent, message)

  defp arrived(agent, {_kind, content} = message) do
    case private(fn -> Rounds.news(agent.runtime, content) end) do
      {:ok, runtime} -> catch_up(%{agent | runtime: runtime})
      :none -> put_off(agent, message)
    end
  end

  defp put_off(agent, message), do: %{agent | put_off: :queue.in(message, agent.put_off)}

  # Until one of them has plugins asked again.
  defp catch_up(%{runtime: %{round: nil}} = agent) do
    case :queue.out(agent.put_off) do
      {{:value, message}, left} -> %{agent | put_off: left} |> handle(message) |> catch_up()
      {:empty, _nothing} -> agent
    end
  end

  defp catch_up(agent), do: agent

  defp handle(agent, {:call, {:subscribe, pid, position}, from}) do
    agent = update(agent, &Runtime.subscribe(&1, pid, position))
    GenServer.reply(from, :ok)
    agent
  end

  defp handle(%{runtime: %{kernel: nil}} = agent, {:call, _request, from}) do
    GenServer.reply(from, {:error, :rebuilding})
    agent
  end

  defp handle(agent, {:call, request, from}) do
    message(agent, fn runtime ->
      request(request, runtime, fn {reply, runtime} ->
        GenServer.reply(from, reply)
        runtime
      end)
    end)
  end

  defp handle(agent, {:cast, {:plugin, plugin, event, supervisor}})
       when event in [:started, :restarted],
       do: agent |> replaced(plugin, supervisor) |> plugin(plugin, event, supervisor)

  defp handle(agent, {:cast, {:plugin, plugin, :failed, reason}}),
    do: plugin(agent, plugin, :failed, reason)

  # If the Session is being computed again, workers report once more after that.
  defp handle(%{runtime: %{kernel: %{}}} = agent, {:cast, {:result, pid, result}}),
    do: message(agent, &CallFlow.reported(&1, pid, result))

  defp handle(agent, {:info, :rebuild}), do: rebuild(agent)
  defp handle(agent, {:info, :wake}), do: message(agent, &Runtime.advance/1)
  defp handle(agent, {:info, :ask_later}), do: message(agent, &Runtime.ask_again/1)

  defp handle(agent, {:info, :advance}) do
    ready? = :starting not in Map.values(agent.plugins)
    update(agent, &step(%{&1 | advancing?: false}, ready?))
  end

  defp handle(agent, {:info, {:run_timeout, pid}}),
    do: message(agent, &CallFlow.run_timeout(&1, pid))

  defp handle(agent, {:info, {:DOWN, monitor, :process, pid, reason}}) do
    if is_map_key(agent.monitors, monitor),
      do: ended(agent, monitor),
      else: message(agent, &gone(&1, pid, reason))
  end

  # From a round that was ended, or an adapter that ran into a timeout and got its
  # answer after that.
  defp handle(agent, _late), do: agent

  # Not if this process has found that out when it started.
  defp plugin(agent, plugin, event, detail) do
    case PluginState.next(agent.plugins[plugin], event) do
      {:ok, state} -> happened(put_in(agent.plugins[plugin], state), plugin, event, detail)
      :error -> agent
    end
  end

  # That the one before it is gone may still be on its way.
  defp replaced(agent, plugin, supervisor) do
    before = for {monitor, {^plugin, pid}} <- agent.monitors, pid != supervisor, do: monitor
    Enum.reduce(before, agent, &ended(&2, &1))
  end

  defp ended(agent, monitor) do
    Process.demonitor(monitor, [:flush])
    {{plugin, _supervisor}, monitors} = Map.pop!(agent.monitors, monitor)
    agent = move!(%{agent | monitors: monitors}, plugin, :ended)
    update(agent, &Runtime.notify(&1, {:plugin_processes_stopped, plugin}))
  end

  defp happened(agent, _plugin, :restarted, _supervisor), do: agent

  defp happened(agent, plugin, :started, supervisor),
    do: agent |> watch(plugin, supervisor) |> tell({:plugin_processes_started, plugin})

  defp happened(agent, plugin, :failed, reason),
    do: tell(agent, {:plugin_processes_failed, plugin, reason})

  # It may have been the last one that the others wait for.
  defp tell(agent, notice),
    do: update(agent, &(&1 |> Runtime.notify(notice) |> Runtime.advance()))

  defp gone(runtime, pid, reason) do
    if Subscribers.member?(runtime.subscribers, pid),
      do: %{runtime | subscribers: Subscribers.remove(runtime.subscribers, pid)},
      else: CallFlow.down(runtime, pid, reason)
  end

  defp request({:take, entry}, runtime, then), do: Runtime.take(runtime, entry, then)

  defp request({:start, entry}, runtime, then), do: CallFlow.request(runtime, entry, then)

  defp request({:background, call_id, meta}, runtime, then),
    do: CallFlow.background(runtime, call_id, meta, then)

  defp request(:ask_again, runtime, then), do: then.({:ok, Runtime.ask_again(runtime)})

  defp rebuild(agent) do
    update(agent, fn runtime ->
      case Runtime.rebuild(runtime) do
        {:ok, runtime} -> CallFlow.resume(runtime)
        {:error, runtime} -> runtime
      end
    end)
  end

  # What to do next. Calls come first: one that ends may be what a plugin waits
  # for.

  defp step(%{kernel: nil} = runtime, _ready?), do: runtime
  defp step(runtime, true), do: runtime |> stop_waiting() |> CallFlow.work(&decide/1)

  # What is stopped ends without the plugins, so also before all their processes are there.
  defp step(runtime, false) do
    runtime = runtime |> stop_waiting() |> CallFlow.end_stopped()

    if not runtime.advancing? and runtime.kernel != nil and
         Plugin.stopping?(runtime.kernel.session),
       do: finish_stopped(runtime),
       else: runtime
  end

  # If something was written, an :advance is on its way.
  defp decide(runtime) do
    cond do
      runtime.advancing? or runtime.kernel == nil -> runtime
      Plugin.stopping?(runtime.kernel.session) -> finish_stopped(runtime)
      true -> ask_plugins(runtime)
    end
  end

  # Nothing starts in a Run that is being stopped. It ends here, whatever plugins do,
  # once its calls have ended. By now they have, unless the worker of one is gone and
  # the message that says so is on its way.
  defp finish_stopped(runtime) do
    entry = Entry.run_finished(:stopped)

    case Rules.check(runtime.kernel.session, entry) do
      :ok -> runtime |> Runtime.force([entry]) |> elem(1)
      {:error, :busy} -> runtime
    end
  end

  defp ask_plugins(%{steps: max, max_proposals: max} = runtime) do
    notice = {:too_many_steps, max}
    Runtime.notify(%{runtime | idle: %{Runtime.idle() | wait: notice}}, notice)
  end

  defp ask_plugins(runtime) do
    Rounds.run(%{runtime | idle: Runtime.idle()}, [:propose], &next/2, fn
      {:stuck, _reason, runtime} ->
        runtime

      {:write, draft, runtime} ->
        {_reply, runtime} = Runtime.write(%{runtime | steps: runtime.steps + 1}, draft)
        runtime

      {{:idle, idle}, _draft, runtime} ->
        wait(%{runtime | idle: idle}, idle.after)
    end)
  end

  defp next(state, at) do
    case Round.next(state, at) do
      {:write, draft} -> {:write, draft}
      {:idle, idle, draft} -> {{:idle, idle}, draft}
    end
  end

  defp wait(runtime, nil), do: runtime
  defp wait(runtime, ms), do: %{runtime | wake: Process.send_after(self(), :wake, ms)}

  defp stop_waiting(%{wake: nil} = runtime), do: runtime

  defp stop_waiting(runtime) do
    Process.cancel_timer(runtime.wake)
    %{runtime | wake: nil}
  end

  # The supervisor of a plugin's own processes gives up after too many crashes.
  defp watch(agent, plugin, supervisor),
    do: put_in(agent.monitors[Process.monitor(supervisor)], {plugin, supervisor})

  # Something happened, so plugins may propose again as often as before.
  defp message(agent, fun), do: update(agent, &fun.(%{&1 | steps: 0}))

  defp update(agent, fun),
    do: %{agent | runtime: private(fn -> fun.(agent.runtime) end)}

  # What it works on doesn't show if this process breaks. A stacktrace may hold the
  # arguments of a function, and goes to the log and to whoever waits for an answer.
  defp private(fun) do
    fun.()
  catch
    kind, reason -> :erlang.raise(kind, reason, Crash.without_args(__STACKTRACE__))
  end
end
