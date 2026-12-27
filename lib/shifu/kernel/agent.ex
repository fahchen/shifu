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

  Plugins have to say what they bring, and their processes have to be there, before
  any of them is asked and a call starts. Until then what needs them is put off.
  `Shifu.Kernel.PluginManager` does both and tells this process, which keeps track of
  how the processes are doing.

  A tool runner or the processes of a plugin that are gone may have broken, or the
  Session is closing, and the reason doesn't tell. So this process first asks the
  supervisor of the Session, which answers only if it isn't closing. Until then, and
  if it is, nothing is written about them.

  The Tape is read and written by `Shifu.Kernel.TapeWriter`, so storage that hangs
  doesn't stop this process. While one such request goes on, it puts off whatever
  arrives, as during a round, and takes a stop, a question for the status and the output
  of a tool all the same. `Shifu.Kernel.Requests` ends a writer that takes too long.

  When the Tape can't be written, this process computes the Session again from
  the Tape without exiting. A storage that is down for a while would otherwise
  use up the restarts of the supervisor and take the running calls with it.
  After a crash of this process the same code runs.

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
  alias Shifu.Kernel.PluginState
  alias Shifu.Kernel.Requests
  alias Shifu.Kernel.Round
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Status
  alias Shifu.Kernel.Subscribers
  alias Shifu.Kernel.TapeWriter
  alias Shifu.Plugin

  @typep message :: {:call, term(), GenServer.from()} | {:cast, term()} | {:info, term()}

  typed_structor do
    @typedoc """
      * `put_off` - what arrived while plugins were being asked, or weren't ready, or
        the storage was at work
      * `choice` - which plugin a tool is from if several bring it
      * `waiter` - who waits until the plugins have said what they bring
      * `answered?` - they have, to the manager that runs now
      * `set_up?` - they have at least once
      * `tried?` - the Tape was read, or couldn't be
      * `plugins` - how the processes of each are doing
      * `monitors` - the supervisor of each whose processes run
      * `asked` - the questions about what is gone that aren't answered yet
    """

    field :runtime, Runtime.t(), enforce: true
    field :put_off, :queue.queue(message()), default: :queue.new()
    field :choice, %{optional(String.t()) => Plugin.id()}, enforce: true
    field :waiter, reference()
    field :answered?, boolean(), default: false
    field :set_up?, boolean(), default: false
    field :tried?, boolean(), default: false
    field :plugins, %{optional(Plugin.id()) => PluginState.t()}, enforce: true
    field :monitors, %{optional(reference()) => Plugin.id()}, default: %{}
    field :asked, :gen_server.request_id_collection(), enforce: true
  end

  @doc """
  Starts the process.

    * `:id` - of the Session
    * `:config` - its plugins, without their tools
    * `:tools` - which plugin a tool is from if several bring it
    * `:storage_timeout` - milliseconds the storage has for one request
    * `:snapshot_every` - number of entries between two snapshots
    * `:max_proposals` - how many in a row, without a message in between
    * `:waiter` - an alias that is told how asking the plugins went
    * `:hibernate_after` - milliseconds without a message
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :id)
    idle = Keyword.take(opts, [:hibernate_after])
    GenServer.start_link(__MODULE__, opts, [name: Names.via({:agent, session_id})] ++ idle)
  end

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :id)
    config = Keyword.fetch!(opts, :config)
    ids = Enum.map(config.plugins, &PluginConfig.id/1)

    runtime = %Runtime{
      initial: State.new(config, session_id, Map.new(ids, &{&1, %{}})),
      requests: Requests.new(session_id, Keyword.fetch!(opts, :storage_timeout)),
      subscribers: Subscribers.new(session_id),
      calls: %Calls{session_id: session_id, tools: %{}},
      snapshot_every: Keyword.fetch!(opts, :snapshot_every),
      max_proposals: Keyword.fetch!(opts, :max_proposals)
    }

    agent = %__MODULE__{
      runtime: runtime,
      choice: Keyword.fetch!(opts, :tools),
      waiter: opts[:waiter],
      plugins: Map.new(ids, &{&1, :starting}),
      asked: :gen_server.reqids_new()
    }

    # A manager that is there already doesn't say hello again.
    with pid when pid != nil <- Names.whereis({:plugin_manager, session_id}),
         do: configure(agent, pid)

    {:ok, agent}
  end

  @impl GenServer
  def handle_call(:status, _from, agent),
    do: {:reply, Status.of(agent.runtime, agent.plugins), agent}

  def handle_call({:output, call_id, chunk}, _from, agent),
    do: {:reply, :ok, update(agent, &CallFlow.output(&1, call_id, chunk))}

  def handle_call({:stop, entry}, from, %{runtime: %{round: round, storing: nil}} = agent)
      when round != nil,
      do: {:noreply, agent |> update(&Rounds.stop(&1, entry, from)) |> catch_up()}

  def handle_call({:stop, entry}, from, agent) do
    stop = &Runtime.stop(%{&1 | steps: 0}, entry, from, fn runtime -> runtime end)
    {:noreply, agent |> update(stop) |> catch_up()}
  end

  def handle_call(request, from, agent), do: {:noreply, arrived(agent, {:call, request, from})}

  # From the manager of plugins. None of it waits for a round.

  @impl GenServer
  def handle_cast({:plugin_manager, pid}, agent) do
    Enum.each(Map.keys(agent.monitors), &Process.demonitor(&1, [:flush]))
    configure(agent, pid)
    plugins = Map.new(agent.plugins, fn {plugin, _state} -> {plugin, :starting} end)
    agent = %{agent | answered?: false, plugins: plugins, monitors: %{}}
    {:noreply, update(agent, &Rounds.park(%{&1 | starting?: true}))}
  end

  # An agent that started again may be told twice.
  def handle_cast({:setup, _manager, _result, _again?}, %{answered?: true} = agent),
    do: {:noreply, agent}

  def handle_cast({:setup, _manager, {:ok, setup}, _again?}, agent),
    do: {:noreply, set_up(agent, setup)}

  # A Session that never worked ends. One that did stays, and asks again.
  def handle_cast({:setup, manager, {:error, reason}, again?}, agent) do
    if agent.set_up? or again?,
      do: GenServer.cast(manager, :retry),
      else: give_up(agent, reason)

    {:noreply, agent}
  end

  def handle_cast({:plugin, plugin, {:started, supervisor}}, agent),
    do: {:noreply, plugin(agent, plugin, :started, supervisor)}

  def handle_cast({:plugin, plugin, {:failed, reason}}, agent),
    do: {:noreply, plugin(agent, plugin, :failed, reason)}

  def handle_cast(message, agent), do: {:noreply, arrived(agent, {:cast, message})}

  @impl GenServer
  def handle_info(:rebuild, agent), do: {:noreply, rebuild(agent)}

  # It may write, which has to wait for what is being written.
  def handle_info(:resume_round, %{runtime: %{storing: storing}} = agent) when storing != nil do
    Process.send_after(self(), :resume_round, 10)
    {:noreply, agent}
  end

  def handle_info(:resume_round, agent),
    do: {:noreply, agent |> update(&Rounds.resume/1) |> catch_up()}

  def handle_info({TapeWriter, :at_work, writer}, agent),
    do: {:noreply, requests(agent, &Requests.at_work(&1, writer))}

  def handle_info({:timeout, timer, Requests}, agent),
    do: {:noreply, requests(agent, &Requests.expired(&1, timer))}

  def handle_info(message, agent) do
    case Requests.answer(agent.runtime.requests, message) do
      {:ok, label, answer, requests} ->
        agent = put_in(agent.runtime.requests, requests)
        {:noreply, agent |> update(&Runtime.answered(&1, label, answer)) |> settle()}

      :none ->
        {:noreply, asked(agent, message)}
    end
  end

  defp requests(agent, fun), do: put_in(agent.runtime.requests, fun.(agent.runtime.requests))

  # Goes on with what waited for the storage.
  defp settle(agent), do: agent |> ready() |> catch_up()

  defp asked(agent, message) do
    case :gen_server.check_response(message, agent.asked, true) do
      {answer, label, asked} ->
        agent = %{agent | asked: asked}
        # An error says that it is closing.
        if match?({:reply, _}, answer), do: broke(agent, label), else: agent

      _not_an_answer ->
        info(agent, message)
    end
  end

  defp info(agent, {:DOWN, monitor, :process, pid, reason}) do
    cond do
      is_map_key(agent.monitors, monitor) ->
        ask(agent, {:plugin, monitor})

      Calls.find(agent.runtime.calls, pid) != nil ->
        ask(agent, {:runner, pid, reason})

      true ->
        arrived(agent, {:info, {:DOWN, monitor, :process, pid, reason}})
    end
  end

  defp info(agent, message), do: arrived(agent, {:info, message})

  defp ask(agent, label) do
    session = Names.via({:session, Runtime.session_id(agent.runtime)})
    %{agent | asked: :gen_server.send_request(session, :count_children, label, agent.asked)}
  end

  # A manager that started again may have had the agent stop watching by now.
  defp broke(agent, {:plugin, monitor}) do
    if is_map_key(agent.monitors, monitor), do: ended(agent, monitor), else: agent
  end

  defp broke(agent, {:runner, pid, reason}), do: arrived(agent, {:info, {:gone, pid, reason}})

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

  defp arrived(%{runtime: %{storing: storing}} = agent, message) when storing != nil,
    do: put_off(agent, message)

  defp arrived(%{runtime: %{starting?: true}} = agent, message) do
    if needs_plugins?(agent, message),
      do: put_off(agent, message),
      else: handle(agent, message)
  end

  defp arrived(%{runtime: %{round: nil}} = agent, message),
    do: agent |> handle(message) |> catch_up()

  defp arrived(agent, {:call, _request, _from} = message), do: put_off(agent, message)

  defp arrived(agent, {_kind, content} = message) do
    case Crash.private(fn -> Rounds.news(agent.runtime, content) end) do
      {:ok, runtime} -> catch_up(%{agent | runtime: runtime})
      :none -> put_off(agent, message)
    end
  end

  # What may end in asking a plugin.
  defp needs_plugins?(_agent, {:call, {:subscribe, _pid, _position}, _from}), do: false
  defp needs_plugins?(_agent, {:call, _request, _from}), do: true
  defp needs_plugins?(_agent, {:cast, {:result, _pid, _result}}), do: true
  defp needs_plugins?(_agent, {:info, {:gone, _pid, _reason}}), do: true
  defp needs_plugins?(_agent, _other), do: false

  defp put_off(agent, message), do: %{agent | put_off: :queue.in(message, agent.put_off)}

  # Until one of them has plugins asked, or the storage at work, again. While the
  # Session isn't ready, only what needs no plugin is taken up.
  defp catch_up(%{runtime: %{storing: nil, starting?: true}} = agent) do
    waiting = :queue.to_list(agent.put_off)

    case Enum.split_while(waiting, &needs_plugins?(agent, &1)) do
      {_all, []} ->
        agent

      {before, [message | later]} ->
        agent = %{agent | put_off: :queue.from_list(before ++ later)}
        agent |> handle(message) |> catch_up()
    end
  end

  defp catch_up(%{runtime: %{storing: nil, round: nil}} = agent) do
    case :queue.out(agent.put_off) do
      {{:value, message}, left} -> %{agent | put_off: left} |> handle(message) |> catch_up()
      {:empty, _nothing} -> agent
    end
  end

  defp catch_up(agent), do: agent

  defp handle(agent, {:call, {:subscribe, pid, position}, from}) do
    answer = fn runtime ->
      GenServer.reply(from, :ok)
      runtime
    end

    update(agent, &Runtime.subscribe(&1, pid, position, answer))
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

  # If the Session is being computed again, workers report once more after that.
  defp handle(%{runtime: %{kernel: %{}}} = agent, {:cast, {:result, pid, result}}),
    do: message(agent, &CallFlow.reported(&1, pid, result))

  defp handle(agent, {:info, :try_again}), do: update(agent, &Runtime.advance/1)
  defp handle(agent, {:info, :wake}), do: message(agent, &Runtime.advance/1)
  defp handle(agent, {:info, :ask_later}), do: message(agent, &Runtime.ask_again/1)
  defp handle(agent, {:info, :advance}), do: update(agent, &step(%{&1 | advancing?: false}))

  defp handle(agent, {:info, {:run_timeout, pid}}),
    do: message(agent, &CallFlow.run_timeout(&1, pid))

  defp handle(agent, {:info, {:gone, pid, reason}}),
    do: message(agent, &CallFlow.down(&1, pid, reason))

  # Of a subscriber, or of a runner that isn't known any more.
  defp handle(agent, {:info, {:DOWN, _monitor, :process, pid, _reason}}),
    do:
      message(agent, fn runtime ->
        %{runtime | subscribers: Subscribers.remove(runtime.subscribers, pid)}
      end)

  # From a round that was ended, or an adapter that ran into a timeout and got its
  # answer after that.
  defp handle(agent, _late), do: agent

  defp request({:take, entry}, runtime, then), do: Runtime.take(runtime, entry, then)

  defp request({:start, entry}, runtime, then), do: CallFlow.request(runtime, entry, then)

  defp request({:background, call_id, meta}, runtime, then),
    do: CallFlow.background(runtime, call_id, meta, then)

  defp request(:ask_again, runtime, then), do: then.({:ok, Runtime.ask_again(runtime)})

  defp configure(agent, manager),
    do: GenServer.cast(manager, {:config, agent.runtime.initial.config, agent.choice})

  defp set_up(agent, %Setup{} = setup) do
    plugins =
      Map.new(agent.plugins, fn {plugin, _state} ->
        {plugin, PluginState.new(List.keymember?(setup.children, plugin, 0))}
      end)

    # Whoever waits for init doesn't wait for the Tape.
    if agent.waiter, do: send(agent.waiter, {agent.waiter, :ok})
    agent = %{agent | answered?: true, set_up?: true, plugins: plugins}
    agent |> update(&Runtime.set_up(&1, setup)) |> rebuild()
  end

  # Reads the Tape, if that is what is to be done: once the plugins have said what
  # they bring, and the processes that are needed are there.
  defp rebuild(%{set_up?: true, runtime: %{kernel: nil, storing: nil} = runtime} = agent) do
    pause = Requests.pause(runtime.requests)

    cond do
      pause > 0 ->
        Process.send_after(self(), :rebuild, pause)
        agent

      Enum.all?([:tape_writer, :entry_pipelines, :tool_runners], &there?(runtime, &1)) ->
        settle(%{update(agent, &read_tape/1) | tried?: true})

      true ->
        Process.send_after(self(), :rebuild, 10)
        agent
    end
  end

  # The state is there already, or being read, or nothing is known yet to compute
  # it with.
  defp rebuild(agent), do: settle(agent)

  defp read_tape(runtime) do
    Runtime.rebuild(runtime, fn
      {:ok, runtime} -> CallFlow.resume(runtime, & &1)
      {:error, runtime} -> runtime
    end)
  end

  defp there?(runtime, part), do: Names.whereis({part, Runtime.session_id(runtime)}) != nil

  # Gets ready if nothing is missing.
  defp ready(%{runtime: %{starting?: true, storing: nil}, answered?: true, tried?: true} = agent) do
    if :starting in Map.values(agent.plugins) do
      agent
    else
      agent
      |> update(&(%{&1 | starting?: false} |> Rounds.resume() |> Runtime.advance()))
      |> catch_up()
    end
  end

  defp ready(agent), do: agent

  defp give_up(agent, reason) do
    if agent.waiter, do: send(agent.waiter, {agent.waiter, {:error, reason}})
    # A supervisor can't stop while its child is what stops it.
    session = Names.whereis({:session, Runtime.session_id(agent.runtime)})
    {:ok, _pid} = Task.start(Supervisor, :stop, [session, :shutdown])
  end

  defp plugin(agent, plugin, event, detail) do
    case PluginState.next(agent.plugins[plugin], event) do
      {:ok, state} ->
        happened(put_in(agent.plugins[plugin], state), plugin, event, detail)

      # Told before.
      :error ->
        agent
    end
  end

  # If that supervisor is gone by now, the monitor says so at once.
  defp happened(agent, plugin, :started, supervisor) do
    agent = put_in(agent.monitors[Process.monitor(supervisor)], plugin)
    tell(agent, {:plugin_processes_started, plugin})
  end

  defp happened(agent, plugin, :failed, reason),
    do: tell(agent, {:plugin_processes_failed, plugin, reason})

  defp happened(agent, plugin, :ended, _nothing),
    do: tell(agent, {:plugin_processes_stopped, plugin})

  # The supervisor of a plugin's own processes gives up after too many crashes.
  defp ended(agent, monitor) do
    {plugin, monitors} = Map.pop!(agent.monitors, monitor)
    plugin(%{agent | monitors: monitors}, plugin, :ended, nil)
  end

  # It may have been the last one that the others wait for.
  defp tell(agent, notice),
    do: agent |> update(&Runtime.notify(&1, notice)) |> ready()

  # What to do next. Calls come first: one that ends may be what a plugin waits
  # for.

  defp step(%{kernel: nil} = runtime), do: runtime

  # What is stopped ends without the plugins, so also before they are ready.
  defp step(%{starting?: true} = runtime) do
    runtime
    |> stop_waiting()
    |> CallFlow.end_stopped(fn runtime ->
      if not runtime.advancing? and runtime.kernel != nil and
           Plugin.stopping?(runtime.kernel.session),
         do: finish_stopped(runtime),
         else: runtime
    end)
  end

  defp step(runtime), do: runtime |> stop_waiting() |> CallFlow.work(&decide/1)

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
      :ok -> Runtime.force(runtime, [entry], &elem(&1, 1))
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
        Runtime.write(%{runtime | steps: runtime.steps + 1}, draft, &elem(&1, 1))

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

  # Something happened, so plugins may propose again as often as before.
  defp message(agent, fun), do: update(agent, &fun.(%{&1 | steps: 0}))

  defp update(agent, fun),
    do: %{agent | runtime: Crash.private(fn -> fun.(agent.runtime) end)}
end
