defmodule Shifu.Kernel.Branch do
  @moduledoc """
  The process that holds one line of a Session, and decides what happens on it.

  It takes one message at a time. Each one leads to at most one group of
  entries, and the sender gets an answer once that group is written. What to do
  next is decided afterwards, with an `:advance` that this process sends to
  itself: it lines up behind everything that has already arrived, so a stop that
  is waiting takes effect before the next call starts.

  Plugins run in another process, see `Shifu.Kernel.Rounds`. While they are being
  asked, this one puts off whatever arrives and takes it up in the same order once
  they have answered. It doesn't put off a stop, a question for the status, or a
  tool over its time limit: nothing of that has to do with plugins.

  Plugins have to say what they bring, and their processes have to be there, before
  any of them is asked and a call starts. Until then what needs them is put off.
  `Shifu.Kernel.PluginManager` does both and tells this process, which keeps track of
  how the processes are doing.

  A tool runner or the processes of a plugin that are gone may have broken, or the
  line is closing, and the reason doesn't tell. So this process first asks the
  `Shifu.Kernel.BranchSupervisor`, which answers only if it isn't closing. Until
  then, and if it is, nothing is written about them.

  ## The agent

  What comes from outside arrives from the `Shifu.Kernel.Agent`, and the answer
  goes back to it. Writing is a message to it too. This process says hello to the
  agent when it starts, and again to the next one if the agent is gone. Neither
  ever waits for the other inside a function, so the agent goes on while this
  process is busy, and the other way round.

  The Tape is read and written by `Shifu.Kernel.TapeWriter`, so storage that hangs
  doesn't stop this process. While one such request goes on, it puts off whatever
  arrives, as during a round, and takes a stop and a question for the status all
  the same.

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
  alias Shifu.Kernel.Agent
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
  alias Shifu.Plugin

  @typep message :: {:call, term(), Runtime.from()} | {:cast, term()} | {:info, term()}

  typed_structor do
    @typedoc """
      * `put_off` - what arrived while plugins were being asked, or weren't ready, or
        the storage was at work
      * `current` - what of that is being handled, to start over with
      * `monitor` - of the agent
      * `answered?` - plugins have said what they bring, to the manager that runs now
      * `set_up?` - they have at least once
      * `tried?` - the Tape was read, or couldn't be
      * `plugins` - how the processes of each are doing
      * `monitors` - the supervisor of each whose processes run
      * `asked` - the questions about what is gone that aren't answered yet
    """

    field :runtime, Runtime.t(), enforce: true
    field :put_off, :queue.queue(message()), default: :queue.new()
    field :current, message()
    field :monitor, reference()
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
    * `:config` - returns its plugins, without their tools
    * `:snapshot_every` - number of entries between two snapshots
    * `:max_proposals` - how many in a row, without a message in between
    * `:hibernate_after` - milliseconds without a message
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :id)
    idle = Keyword.take(opts, [:hibernate_after])
    GenServer.start_link(__MODULE__, opts, [name: Names.via({:branch, session_id})] ++ idle)
  end

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :id)
    config = Keyword.fetch!(opts, :config).()
    ids = Enum.map(config.plugins, &PluginConfig.id/1)

    runtime = %Runtime{
      initial: State.new(config, session_id, Map.new(ids, &{&1, %{}})),
      requests: Requests.new(session_id),
      calls: %Calls{session_id: session_id, tools: %{}},
      snapshot_every: Keyword.fetch!(opts, :snapshot_every),
      max_proposals: Keyword.fetch!(opts, :max_proposals)
    }

    branch = %__MODULE__{
      runtime: runtime,
      plugins: Map.new(ids, &{&1, :starting}),
      asked: :gen_server.reqids_new()
    }

    # A manager that is there already is asked what it knows.
    with pid when pid != nil <- Names.whereis({:plugin_manager, session_id}),
         do: GenServer.cast(pid, :tell_branch)

    {:ok, attach(branch)}
  end

  # What the agent hands over. None of the answers waits for a round.

  @impl GenServer
  def handle_cast({:request, ref, :status}, branch) do
    Runtime.reply(branch.runtime, ref, Status.of(branch.runtime, branch.plugins))
    {:noreply, branch}
  end

  def handle_cast(
        {:request, ref, {:stop, entry}},
        %{runtime: %{round: round, storing: nil}} = branch
      )
      when round != nil,
      do: {:noreply, branch |> update(&Rounds.stop(&1, entry, ref)) |> catch_up()}

  def handle_cast({:request, ref, {:stop, entry}}, branch) do
    stop = &Runtime.stop(%{&1 | steps: 0}, entry, ref, fn runtime -> runtime end)
    {:noreply, branch |> update(stop) |> catch_up()}
  end

  def handle_cast({:request, ref, request}, branch),
    do: {:noreply, arrived(branch, {:call, request, ref})}

  # From the agent: what it reads for its subscribers didn't work.
  def handle_cast({:storage_failed, reason}, %{runtime: %{storing: nil, kernel: %{}}} = branch) do
    fail = &Runtime.give_up_state(&1, "read the Tape", reason)
    {:noreply, branch |> update(fail) |> catch_up()}
  end

  def handle_cast({:storage_failed, _reason}, branch), do: {:noreply, branch}

  # From the manager of plugins. None of it waits for a round.

  def handle_cast({:plugin_manager, _pid}, branch) do
    Enum.each(Map.keys(branch.monitors), &Process.demonitor(&1, [:flush]))
    plugins = Map.new(branch.plugins, fn {plugin, _state} -> {plugin, :starting} end)
    branch = %{branch | answered?: false, plugins: plugins, monitors: %{}}
    {:noreply, update(branch, &Rounds.park(%{&1 | starting?: true}))}
  end

  # A branch that started again may be told twice.
  def handle_cast({:setup, _manager, _result, _again?}, %{answered?: true} = branch),
    do: {:noreply, branch}

  def handle_cast({:setup, _manager, {:ok, setup}, _again?}, branch),
    do: {:noreply, set_up(branch, setup)}

  # The agent decides what comes of that.
  def handle_cast({:setup, _manager, {:error, _reason}, _again?}, branch),
    do: {:noreply, branch}

  def handle_cast({:plugin, plugin, {:started, supervisor}}, branch),
    do: {:noreply, plugin(branch, plugin, :started, supervisor)}

  def handle_cast({:plugin, plugin, {:failed, reason}}, branch),
    do: {:noreply, plugin(branch, plugin, :failed, reason)}

  def handle_cast(message, branch), do: {:noreply, arrived(branch, {:cast, message})}

  @impl GenServer
  def handle_info(:rebuild, branch), do: {:noreply, rebuild(branch)}
  def handle_info(:attach, branch), do: {:noreply, attach(branch)}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{monitor: monitor} = branch) do
    branch = update(branch, &Runtime.agent_gone/1)
    put_off = :queue.filter(&(not match?({:call, _request, _from}, &1)), branch.put_off)
    {:noreply, attach(%{branch | monitor: nil, put_off: put_off, current: nil})}
  end

  def handle_info({Agent, ref, answer}, branch),
    do: {:noreply, answered(branch, {:storing, ref}, answer)}

  # It may write, which has to wait for what is being written.
  def handle_info(:resume_round, %{runtime: %{storing: storing}} = branch) when storing != nil do
    Process.send_after(self(), :resume_round, 10)
    {:noreply, branch}
  end

  def handle_info(:resume_round, branch),
    do: {:noreply, branch |> update(&Rounds.resume/1) |> catch_up()}

  # At once, also while something else goes on.
  def handle_info({:run_timeout, pid}, branch),
    do: {:noreply, update(branch, &CallFlow.run_timeout(%{&1 | steps: 0}, pid))}

  def handle_info(message, branch) do
    case Requests.answer(branch.runtime.requests, message) do
      {:ok, label, answer, requests} ->
        branch = put_in(branch.runtime.requests, requests)
        {:noreply, answered(branch, label, timed_out(answer))}

      :none ->
        {:noreply, asked(branch, message)}
    end
  end

  # Only the agent kills the writer, and it does that when its time is over.
  defp timed_out({:error, :killed}), do: {:error, :storage_timeout}
  defp timed_out(answer), do: answer

  # Goes on with what waited for the answer. A group that was computed from too
  # little of the Tape has the message behind it handled again.
  defp answered(branch, label, answer) do
    case update(branch, &Runtime.answered(&1, label, answer)) do
      %{runtime: %{stale?: true}} = branch -> branch |> start_over() |> settle()
      branch -> settle(branch)
    end
  end

  defp start_over(%{current: current, runtime: %{replied: replied}} = branch) do
    put_off =
      case current do
        {:call, _request, from} when from != replied -> :queue.in_r(current, branch.put_off)
        _answered_or_nobody_s -> branch.put_off
      end

    branch = put_in(branch.runtime.stale?, false)
    rebuild(%{branch | put_off: put_off, current: nil})
  end

  # Says hello to the agent, once there is one.
  defp attach(branch) do
    case Names.whereis({:agent, Runtime.session_id(branch.runtime)}) do
      nil ->
        Process.send_after(self(), :attach, 10)
        branch

      agent ->
        monitor = Process.monitor(agent)
        :ok = GenServer.cast(agent, {:branch, self()})
        rebuild(put_in(%{branch | monitor: monitor}.runtime.agent, agent))
    end
  end

  # Goes on with what waited for the storage.
  defp settle(branch), do: branch |> ready() |> catch_up()

  defp asked(branch, message) do
    case :gen_server.check_response(message, branch.asked, true) do
      {answer, label, asked} ->
        branch = %{branch | asked: asked}
        # An error says that it is closing.
        if match?({:reply, _}, answer), do: broke(branch, label), else: branch

      _not_an_answer ->
        info(branch, message)
    end
  end

  defp info(branch, {:DOWN, monitor, :process, pid, reason}) do
    cond do
      is_map_key(branch.monitors, monitor) ->
        ask(branch, {:plugin, monitor})

      Calls.find(branch.runtime.calls, pid) != nil ->
        ask(branch, {:runner, pid, reason})

      true ->
        arrived(branch, {:info, {:DOWN, monitor, :process, pid, reason}})
    end
  end

  defp info(branch, message), do: arrived(branch, {:info, message})

  defp ask(branch, label) do
    session = Names.via({:branch_supervisor, Runtime.session_id(branch.runtime)})
    %{branch | asked: :gen_server.send_request(session, :count_children, label, branch.asked)}
  end

  # A manager that started again may have had the branch stop watching by now.
  defp broke(branch, {:plugin, monitor}) do
    if is_map_key(branch.monitors, monitor), do: ended(branch, monitor), else: branch
  end

  defp broke(branch, {:runner, pid, reason}), do: arrived(branch, {:info, {:gone, pid, reason}})

  # For the log, if this process breaks. The state holds the whole Session and the
  # options of the plugins. A message may be a result that no plugin has checked.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, branch} -> {:state, outline(branch.runtime)}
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

  defp arrived(%{runtime: %{storing: storing}} = branch, message) when storing != nil,
    do: put_off(branch, message)

  defp arrived(%{runtime: %{starting?: true}} = branch, message) do
    if needs_plugins?(branch, message),
      do: put_off(branch, message),
      else: take_up(branch, message)
  end

  defp arrived(%{runtime: %{round: nil}} = branch, message),
    do: branch |> take_up(message) |> catch_up()

  defp arrived(branch, {:call, _request, _from} = message), do: put_off(branch, message)

  defp arrived(branch, {_kind, content} = message) do
    case Crash.private(fn -> Rounds.news(branch.runtime, content) end) do
      {:ok, runtime} -> catch_up(%{branch | runtime: runtime})
      :none -> put_off(branch, message)
    end
  end

  # What may end in asking a plugin.
  defp needs_plugins?(_agent, {:call, _request, _from}), do: true
  defp needs_plugins?(_agent, {:cast, {:result, _pid, _result}}), do: true
  defp needs_plugins?(_agent, {:info, {:gone, _pid, _reason}}), do: true
  defp needs_plugins?(_agent, _other), do: false

  defp put_off(branch, message), do: %{branch | put_off: :queue.in(message, branch.put_off)}

  # Until one of them has plugins asked, or the storage at work, again. While the
  # Session isn't ready, only what needs no plugin is taken up.
  defp catch_up(%{runtime: %{storing: nil, starting?: true}} = branch) do
    waiting = :queue.to_list(branch.put_off)

    case Enum.split_while(waiting, &needs_plugins?(branch, &1)) do
      {_all, []} ->
        branch

      {before, [message | later]} ->
        branch = %{branch | put_off: :queue.from_list(before ++ later)}
        branch |> take_up(message) |> catch_up()
    end
  end

  defp catch_up(%{runtime: %{storing: nil, round: nil}} = branch) do
    case :queue.out(branch.put_off) do
      {{:value, message}, left} -> %{branch | put_off: left} |> take_up(message) |> catch_up()
      {:empty, _nothing} -> branch
    end
  end

  defp catch_up(branch), do: branch

  # Kept while it is handled, see `start_over/1`.
  defp take_up(branch, message), do: handle(%{branch | current: message}, message)

  defp handle(%{runtime: %{kernel: nil} = runtime} = branch, {:call, _request, from}) do
    Runtime.reply(runtime, from, {:error, :rebuilding})
    branch
  end

  defp handle(branch, {:call, request, from}) do
    message(branch, fn runtime ->
      request(request, runtime, fn {reply, runtime} ->
        Runtime.reply(runtime, from, reply)
        %{runtime | replied: from}
      end)
    end)
  end

  # If the Session is being computed again, workers report once more after that.
  defp handle(%{runtime: %{kernel: %{}}} = branch, {:cast, {:result, pid, result}}),
    do: message(branch, &CallFlow.reported(&1, pid, result))

  defp handle(branch, {:info, :try_again}), do: update(branch, &Runtime.advance/1)
  defp handle(branch, {:info, :wake}), do: message(branch, &Runtime.advance/1)
  defp handle(branch, {:info, :ask_later}), do: message(branch, &Runtime.ask_again/1)
  defp handle(branch, {:info, :advance}), do: update(branch, &step(%{&1 | advancing?: false}))

  defp handle(branch, {:info, {:gone, pid, reason}}),
    do: message(branch, &CallFlow.down(&1, pid, reason))

  # From a round that was ended, or an adapter that ran into a timeout and got its
  # answer after that.
  defp handle(branch, _late), do: branch

  defp request({:take, entry}, runtime, then), do: Runtime.take(runtime, entry, then)

  defp request({:start, entry}, runtime, then), do: CallFlow.request(runtime, entry, then)

  defp request({:background, call_id, meta}, runtime, then),
    do: CallFlow.background(runtime, call_id, meta, then)

  defp request(:ask_again, runtime, then), do: then.({:ok, Runtime.ask_again(runtime)})

  defp set_up(branch, %Setup{} = setup) do
    plugins =
      Map.new(branch.plugins, fn {plugin, _state} ->
        {plugin, PluginState.new(List.keymember?(setup.children, plugin, 0))}
      end)

    branch = %{branch | answered?: true, set_up?: true, plugins: plugins}
    branch |> update(&Runtime.set_up(&1, setup)) |> rebuild()
  end

  # Reads the Tape, if that is what is to be done: once the plugins have said what
  # they bring, and there is an agent and what else is needed.
  defp rebuild(%{set_up?: true, runtime: %{kernel: nil, storing: nil, agent: pid}} = branch)
       when pid != nil do
    parts = [:tape_writer, :entry_pipelines, :tool_runners]

    if Enum.all?(parts, &there?(branch.runtime, &1)) do
      settle(%{update(branch, &read_tape/1) | tried?: true})
    else
      Process.send_after(self(), :rebuild, 10)
      branch
    end
  end

  # The state is there already, or being read, or nothing is known yet to compute
  # it with.
  defp rebuild(branch), do: settle(branch)

  defp read_tape(runtime) do
    Runtime.rebuild(runtime, fn
      {:ok, runtime} -> CallFlow.resume(runtime, & &1)
      {:error, runtime} -> runtime
    end)
  end

  defp there?(runtime, part), do: Names.whereis({part, Runtime.session_id(runtime)}) != nil

  # Gets ready if nothing is missing.
  defp ready(%{runtime: %{starting?: true, storing: nil}, answered?: true, tried?: true} = branch) do
    if :starting in Map.values(branch.plugins) do
      branch
    else
      branch
      |> update(&(%{&1 | starting?: false} |> Rounds.resume() |> Runtime.advance()))
      |> catch_up()
    end
  end

  defp ready(branch), do: branch

  defp plugin(branch, plugin, event, detail) do
    case PluginState.next(branch.plugins[plugin], event) do
      {:ok, state} ->
        happened(put_in(branch.plugins[plugin], state), plugin, event, detail)

      # Told before.
      :error ->
        branch
    end
  end

  # If that supervisor is gone by now, the monitor says so at once.
  defp happened(branch, plugin, :started, supervisor) do
    branch = put_in(branch.monitors[Process.monitor(supervisor)], plugin)
    tell(branch, {:plugin_processes_started, plugin})
  end

  defp happened(branch, plugin, :failed, reason),
    do: tell(branch, {:plugin_processes_failed, plugin, reason})

  defp happened(branch, plugin, :ended, _nothing),
    do: tell(branch, {:plugin_processes_stopped, plugin})

  # The supervisor of a plugin's own processes gives up after too many crashes.
  defp ended(branch, monitor) do
    {plugin, monitors} = Map.pop!(branch.monitors, monitor)
    plugin(%{branch | monitors: monitors}, plugin, :ended, nil)
  end

  # It may have been the last one that the others wait for.
  defp tell(branch, notice),
    do: branch |> update(&Runtime.notify(&1, notice)) |> ready()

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
  defp message(branch, fun), do: update(branch, &fun.(%{&1 | steps: 0}))

  defp update(branch, fun),
    do: %{branch | runtime: Crash.private(fn -> fun.(branch.runtime) end)}
end
