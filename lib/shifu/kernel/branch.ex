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

  ## A change of the plugins

  The manager asks what the new list brings, and hands that over. This process writes
  the list between two rounds. Once the Tape has it, it takes over what the manager
  prepared and computes the Session again, as after a restart. Calls that run go on.
  Until the processes of new plugins are up, none proposes and no call starts.

  Whatever fails on the way, the Tape says which list counts: this process looks at it
  after each read, and tells the manager.

  A tool runner or the processes of a plugin that are gone may have broken, or the
  line is closing, and the reason doesn't tell. So this process first asks the
  `Shifu.Kernel.BranchSupervisor`, which answers only if it isn't closing. Until
  then, and if it is, nothing is written about them.

  ## Forks

  A fork is held by a process of this kind too, started for the call that opens it.
  It first writes its own `:fork_started` group, and then what it is told, as an input.
  After that it works as the main line does, with a list of plugins of its own, see
  `Shifu.Kernel.PluginManager`.

  Once it has no Run and no open call, it writes what it has concluded with as
  `:fork_reported`, and takes nothing more. Then it reports that to the line that opened
  it, the way a worker reports the result of a tool, and that line writes it, too. If
  something breaks in between, the first one is on the Tape: a process that finds it there
  only reports. The fork is ended once the other line has it. Asked to end before, it
  stops what it has open and reports then.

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
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.ModelRewind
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
  alias Shifu.Session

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
      * `brought` - the plugins that have said that, and what each did, for a manager
        that starts again
      * `plugins` - how the processes of each are doing
      * `monitors` - the supervisor of each whose processes run
      * `asked` - the questions about what is gone that aren't answered yet
      * `changes` - who waits for a change the manager hasn't handed over yet
      * `draining` - the tools of each plugin that is gone, whose processes stay while
        one of these runs
      * `fork` - the line that a fork is opened for and the arguments of the call
      * `closing` - what a fork that is to end reports once it has
      * `reported` - what it has reported
      * `deadline` - the timer of its time limit, once that is known
    """

    field :runtime, Runtime.t(), enforce: true
    field :put_off, :queue.queue(message()), default: :queue.new()
    field :current, message()
    field :monitor, reference()
    field :answered?, boolean(), default: false
    field :set_up?, boolean(), default: false
    field :tried?, boolean(), default: false
    field :brought, {[PluginConfig.t()], [Setup.part()]}, default: {[], []}
    field :plugins, %{optional(Plugin.id()) => PluginState.t()}, enforce: true
    field :monitors, %{optional(reference()) => Plugin.id()}, default: %{}
    field :asked, :gen_server.request_id_collection(), enforce: true
    field :changes, MapSet.t(), default: MapSet.new()
    field :draining, %{optional(Plugin.id()) => [String.t()]}, default: %{}
    field :fork, %{parent: Names.line(), args: (-> map())}
    field :closing, outcome()
    field :reported, outcome()
    field :deadline, reference()
  end

  @typedoc "What a fork reports."
  @type outcome :: {:ok | :error | :cancelled, term()}

  @doc """
  Starts the process.

    * `:id` - of the Session
    * `:line` - `"main"`, or the name of a fork
    * `:snapshot_every` - number of entries between two snapshots
    * `:max_proposals` - how many in a row, without a message in between
    * `:hibernate_after` - milliseconds without a message

  For a fork also `:fork`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :id)
    idle = Keyword.take(opts, [:hibernate_after])

    GenServer.start_link(
      __MODULE__,
      opts,
      [name: Names.via({:branch, Names.line(session_id, Keyword.fetch!(opts, :line))})] ++ idle
    )
  end

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :id)
    # Until the manager of plugins says which there are.
    {:ok, config} = Config.new([])

    name = opts[:line]
    state = State.new(config, session_id, %{})
    branch_opts = Keyword.take(opts, [:snapshot_every, :max_proposals, :hibernate_after])

    runtime = %Runtime{
      line: name,
      initial: put_in(state.session.line, name),
      requests: Requests.new(session_id),
      calls: %Calls{session_id: session_id, line: name, branch_opts: branch_opts, tools: %{}},
      snapshot_every: Keyword.fetch!(opts, :snapshot_every),
      max_proposals: Keyword.fetch!(opts, :max_proposals)
    }

    branch = %__MODULE__{
      fork: opts[:fork],
      runtime: runtime,
      plugins: %{},
      asked: :gen_server.reqids_new()
    }

    # A manager that is there already is asked what it knows.
    with pid when pid != nil <-
           Names.whereis({:plugin_manager, Names.line(session_id, name)}),
         do: GenServer.cast(pid, {:tell_branch, self()})

    {:ok, attach(branch)}
  end

  # What the agent hands over. None of the answers waits for a round.

  @impl GenServer
  def handle_cast({:request, ref, :status}, branch) do
    status =
      if untold?(branch),
        do: Status.starting(branch.plugins),
        else: Status.of(branch.runtime, branch.plugins)

    Runtime.reply(branch.runtime, ref, status)
    {:noreply, branch}
  end

  # A fork that ends takes nothing more.
  def handle_cast({:request, ref, _request}, %{closing: closing, reported: reported} = branch)
      when closing != nil or reported != nil do
    Runtime.reply(branch.runtime, ref, {:rejected, :fork_finished})
    {:noreply, branch}
  end

  # A stop before there is anything to stop waits, or it would be what opens the line.
  def handle_cast({:request, ref, {:stop, entry} = request}, %{fork: %{}} = branch) do
    session = known(branch.runtime)

    if session == nil or not told?(branch, session),
      do: {:noreply, put_off(branch, {:call, request, ref})},
      else: {:noreply, stop_now(branch, entry, ref)}
  end

  # The line that opened this fork, or its time limit, wants it to end.
  def handle_cast({:close, outcome}, branch), do: {:noreply, close(branch, outcome)}

  def handle_cast(:report, %{reported: nil} = branch), do: {:noreply, branch}
  def handle_cast(:report, branch), do: {:noreply, report(branch, branch.reported)}

  def handle_cast({:request, ref, {:stop, entry}}, branch),
    do: {:noreply, stop_now(branch, entry, ref)}

  # The manager asks the plugins while this goes on.
  def handle_cast({:request, ref, {:configure, change}}, branch) do
    case Names.whereis({:plugin_manager, Runtime.line(branch.runtime)}) do
      nil ->
        Runtime.reply(branch.runtime, ref, {:error, :restarting})
        {:noreply, branch}

      manager ->
        :ok = GenServer.cast(manager, {:change, ref, change})
        {:noreply, %{branch | changes: MapSet.put(branch.changes, ref)}}
    end
  end

  def handle_cast({:request, ref, request}, branch),
    do: {:noreply, arrived(branch, {:call, request, ref})}

  def handle_cast({:refused, ref, reason}, branch) do
    Runtime.reply(branch.runtime, ref, {:error, reason})
    {:noreply, %{branch | changes: MapSet.delete(branch.changes, ref)}}
  end

  # A rewind that the branch before this one was asked for: the agent has told whoever
  # sent it that it failed, so it must not be written.
  def handle_cast({:change, _manager, {_ref, %{line: asked}} = from, _setup}, branch)
      when asked != self() do
    tell_manager(branch, {:not_written, from})
    {:noreply, branch}
  end

  def handle_cast({:change, _manager, ref, setup}, branch) do
    branch = %{branch | changes: MapSet.delete(branch.changes, ref)}
    {:noreply, arrived(branch, {:change, {ref, setup}})}
  end

  # From the agent: what it reads for its subscribers didn't work.
  def handle_cast({:storage_failed, reason}, %{runtime: %{storing: nil, kernel: %{}}} = branch) do
    fail = &Runtime.give_up_state(&1, "read the Tape", reason)
    {:noreply, branch |> update(fail) |> settle()}
  end

  def handle_cast({:storage_failed, _reason}, branch), do: {:noreply, branch}

  # From the manager of plugins. None of it waits for a round.

  def handle_cast({:plugin_manager, pid}, branch) do
    :ok = GenServer.cast(pid, {:brought, branch.brought})
    Enum.each(Map.keys(branch.monitors), &Process.demonitor(&1, [:flush]))
    plugins = Map.new(branch.plugins, fn {plugin, _state} -> {plugin, :starting} end)

    # A change that waits for its turn goes, too.
    put_off = :queue.to_list(branch.put_off)
    queued = for {:change, {ref, _setup}} <- put_off, do: ref
    put_off = :queue.from_list(Enum.reject(put_off, &match?({:change, _change}, &1)))
    branch = %{branch | put_off: put_off}

    # Nobody else knows of the changes the one before had.
    waiting =
      case branch.runtime.change do
        %{from: from} -> [from]
        nil -> []
      end

    for ref <- Enum.concat([waiting, queued, branch.changes]),
        do: Runtime.reply(branch.runtime, ref, {:error, :restarted})

    branch = %{branch | answered?: false, plugins: plugins, monitors: %{}, changes: MapSet.new()}
    {:noreply, update(branch, &Rounds.park(%{&1 | starting?: true, change: nil}))}
  end

  # The list is known, and its plugins are being asked.
  def handle_cast({:plugins, ids}, branch),
    do: {:noreply, %{branch | plugins: Map.new(ids, &{&1, :starting})}}

  # A branch that started again may be told twice.
  def handle_cast({:setup, _manager, _result, _again?}, %{answered?: true} = branch),
    do: {:noreply, branch}

  def handle_cast({:setup, _manager, {:ok, setup}, _again?}, branch),
    do: {:noreply, set_up(branch, setup)}

  # A fork whose plugins can't be had before it is opened ends with that.
  def handle_cast({:setup, _manager, {:error, reason}, _again?}, %{fork: %{}} = branch),
    do: {:noreply, report(branch, {:error, reason})}

  # The agent decides what comes of that.
  def handle_cast({:setup, _manager, {:error, _reason}, _again?}, branch),
    do: {:noreply, branch}

  # How asking `init` once more went.
  def handle_cast({:notice, notice}, branch),
    do: {:noreply, update(branch, &Runtime.notify(&1, notice))}

  # Its plugins can't be had with the last try either. Without the main line there is no
  # Session, which is for the agent to end.
  def handle_cast({:give_up, _reason} = message, %{fork: nil} = branch) do
    :ok = GenServer.cast(Names.via({:agent, Runtime.session_id(branch.runtime)}), message)
    {:noreply, branch}
  end

  # Whatever runs is ended with it.
  def handle_cast({:give_up, reason}, branch),
    do: {:noreply, report(branch, branch.reported || {:error, reason})}

  def handle_cast({:plugin, plugin, {:started, supervisor}}, branch),
    do: {:noreply, plugin(branch, plugin, :started, supervisor)}

  def handle_cast({:plugin, plugin, {:failed, reason}}, branch),
    do: {:noreply, plugin(branch, plugin, :failed, reason)}

  # From the task that asks the plugins, or a tool. Some come too late.
  def handle_cast({from, _id, _news} = message, branch) when from in [EntryPipeline, :result],
    do: {:noreply, arrived(branch, {:cast, message})}

  # Only the kernel casts to this, so that is a bug in it.
  def handle_cast(_unknown, branch), do: {:stop, {:bad_cast, __MODULE__}, branch}

  @impl GenServer
  def handle_info(:rebuild, branch), do: {:noreply, rebuild(branch)}
  def handle_info(:attach, branch), do: {:noreply, attach(branch)}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{monitor: monitor} = branch) do
    branch = update(branch, &Runtime.agent_gone/1)
    put_off = :queue.filter(&(not match?({:call, _request, _from}, &1)), branch.put_off)
    {:noreply, attach(%{branch | monitor: nil, put_off: put_off, current: nil})}
  end

  def handle_info({Agent, :entries, entries}, branch),
    do: {:noreply, branch |> update(&Runtime.heard(&1, entries)) |> settle()}

  def handle_info({:close_timeout, pid}, branch),
    do: {:noreply, branch |> update(&CallFlow.close_timeout(&1, pid)) |> settle()}

  def handle_info(:fork_timeout, branch),
    do: {:noreply, close(branch, {:error, :timeout})}

  def handle_info({Agent, ref, answer}, branch),
    do: {:noreply, answered(branch, {:storing, ref}, answer)}

  # It may write, which has to wait for what is being written.
  def handle_info(:resume_round, %{runtime: %{storing: storing}} = branch) when storing != nil do
    Process.send_after(self(), :resume_round, 10)
    {:noreply, branch}
  end

  def handle_info(:resume_round, branch),
    do: {:noreply, branch |> update(&Rounds.resume/1) |> settle()}

  # At once, also while something else goes on.
  def handle_info({:run_timeout, pid}, branch),
    do: {:noreply, update(branch, &CallFlow.run_timeout(%{&1 | steps: 0}, pid))}

  def handle_info(message, branch) do
    case Requests.answer(branch.runtime.requests, message) do
      {:ok, label, answer, requests} ->
        branch = put_in(branch.runtime.requests, requests)
        {:noreply, answered(branch, label, answer)}

      :none ->
        {:noreply, asked(branch, message)}
    end
  end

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
        :ok = GenServer.cast(agent, {:branch, branch.runtime.line, self()})
        rebuild(put_in(%{branch | monitor: monitor}.runtime.agent, agent))
    end
  end

  # Goes on with what waited for the storage.
  defp settle(branch),
    do: branch |> update(&Runtime.absorb/1) |> follow_tape() |> ready() |> catch_up()

  # Looks at which list of plugins the Tape has, once nothing is being written.
  defp follow_tape(%{runtime: %{kernel: %{}, storing: nil, round: nil}} = branch),
    do: branch |> ask_to_rewind() |> conclude() |> drain() |> carry_on()

  defp follow_tape(branch), do: branch

  # A fork changes no plugins, so there is nobody to ask.
  defp ask_to_rewind(
         %{fork: %{}, runtime: %{asking: {{{:call, _id}, _rewind} = from, _list}}} = branch
       ) do
    branch = put_in(branch.runtime.asking, nil)
    arrived(branch, {:info, {:rewind_ready, from}})
  end

  # The manager gets the plugins that come back ready, one change at a time.
  defp ask_to_rewind(%{runtime: %{asking: {from, list}}} = branch) do
    branch = put_in(branch.runtime.asking, nil)

    case Names.whereis({:plugin_manager, Runtime.line(branch.runtime)}) do
      nil ->
        Runtime.reply(branch.runtime, from, {:error, :restarting})
        branch

      manager ->
        :ok = GenServer.cast(manager, {:change, from, {:rewind, list}})
        %{branch | changes: MapSet.put(branch.changes, from)}
    end
  end

  defp ask_to_rewind(branch), do: branch

  defp conclude(%{runtime: %{change: %{} = change, kernel: kernel}} = branch) do
    branch = put_in(branch.runtime.change, nil)

    if written?(change, kernel.session),
      do: adopt(branch, change),
      else: drop(branch, change)
  end

  # A fork that isn't opened yet has no list on the Tape.
  defp conclude(%{answered?: true, runtime: %{list: {data, base}, kernel: kernel}} = branch)
       when branch.fork == nil or kernel.forked_at != nil do
    case kernel.session.configured do
      on_tape when on_tape in [data, base] ->
        branch

      # One that was still being written when the manager read the Tape.
      on_tape ->
        tell_manager(branch, {:tape_has, on_tape})
        branch = %{branch | answered?: false}
        update(branch, &%{&1 | starting?: true})
    end
  end

  defp conclude(branch), do: branch

  defp written?(%{from: {_ref, rewind}}, session),
    do: Session.find_duplicate(session, rewind.proof) != nil

  defp written?(%{setup: setup}, session), do: session.configured == setup.data

  defp drop(branch, %{from: from, refused: reason}) do
    Runtime.reply(branch.runtime, from, {:error, reason || :not_written})
    tell_manager(branch, {:not_written, from})
    branch
  end

  defp adopt(branch, %{from: from, setup: setup}) do
    ids = Enum.map(setup.state.config.plugins, &PluginConfig.id/1)
    gone = Map.keys(branch.plugins) -- ids

    {unwatched, monitors} =
      Enum.split_with(branch.monitors, fn {_monitor, plugin} ->
        plugin in gone or plugin in setup.restart
      end)

    Enum.each(unwatched, fn {monitor, _plugin} -> Process.demonitor(monitor, [:flush]) end)

    plugins =
      Map.new(ids, fn id ->
        case branch.plugins do
          %{^id => state} -> {id, if(id in setup.restart, do: processes(setup, id), else: state)}
          _new -> {id, processes(setup, id)}
        end
      end)

    branch = %{
      branch
      | plugins: plugins,
        monitors: Map.new(monitors),
        draining: setup.draining,
        brought: brought(setup)
    }

    Runtime.reply(branch.runtime, from, :ok)
    tell_manager(branch, {:written, setup.data})

    branch
    |> update(&Runtime.set_up(%{&1 | crash: nil}, %{setup | base: setup.data}))
    |> hold()
    |> update(&read_tape/1)
    |> settle()
  end

  # One whose `init` broke has brought nothing, and is asked again.
  defp brought(%{state: %{config: config, skipped: skipped}, parts: parts}) do
    broke? = &match?(%{callback: :init}, skipped[PluginConfig.id(&1)])
    {Enum.reject(config.plugins, broke?), parts}
  end

  defp processes(setup, plugin),
    do: PluginState.new(List.keymember?(setup.children, plugin, 0))

  # Until new processes are up, nothing is proposed and no call starts.
  defp hold(branch),
    do: put_in(branch.runtime.holding?, :starting in Map.values(branch.plugins))

  # The processes of a plugin that is gone stay as long as one of its tools runs.
  defp drain(%{draining: draining} = branch) when map_size(draining) == 0, do: branch

  defp drain(branch) do
    %{calls: calls, kernel: %{session: session}} = branch.runtime

    running =
      for {id, %{status: status}} <- calls.open, status != :requested, do: session.calls[id].tool

    {done, left} =
      Enum.split_with(branch.draining, fn {_plugin, tools} -> tools -- running == tools end)

    Enum.each(done, fn {plugin, _tools} -> tell_manager(branch, {:drained, plugin}) end)
    %{branch | draining: Map.new(left)}
  end

  # What a fork does of its own accord: open its line, take what it is told, and
  # report once it is done.
  defp carry_on(%{fork: %{}, reported: nil, runtime: %{starting?: false}} = branch) do
    %{runtime: %{kernel: %{forked_at: forked_at}} = runtime} = branch

    cond do
      runtime.kernel.reported != nil -> report(branch, runtime.kernel.reported)
      # Something is on its way, or waits for a plugin to work again.
      runtime.advancing? or runtime.later != nil -> branch
      forked_at == nil -> open(branch)
      untold?(branch) -> tell(arm(branch))
      true -> end_if_done(arm(branch))
    end
  end

  defp carry_on(branch), do: branch

  defp open(%{closing: nil} = branch) do
    %{from: from} = branch.fork.args.()
    message(%{branch | current: nil}, &Runtime.open_line(&1, from))
  end

  defp open(branch), do: report(branch, branch.closing)

  defp tell(%{closing: nil, runtime: %{refused: nil}} = branch) do
    %{text: text} = branch.fork.args.()
    entry = Entry.input_received(told_id(branch), text)

    message(%{branch | current: nil}, fn runtime ->
      Runtime.take(runtime, entry, &told/1)
    end)
  end

  # A plugin may have called something before the fork was told, which it ends first.
  defp tell(%{closing: nil} = branch),
    do: end_if_done(%{branch | closing: branch.runtime.refused})

  defp tell(branch), do: end_if_done(branch)

  defp told({:ok, runtime}), do: runtime

  # It can't be told, so there is nothing for it to do.
  defp told({{:rejected, reason}, runtime}),
    do: Runtime.advance(%{runtime | refused: {:error, {:rejected, reason}}})

  # A plugin broke or the Tape failed, after which this is tried again.
  defp told({{:error, _reason}, runtime}), do: runtime

  defp told_id(branch), do: {:shifu_fork, branch.runtime.line}

  # Whether it is a fork that doesn't have what it is told yet.
  defp untold?(%{fork: %{}, runtime: %{kernel: %{session: session}}} = branch),
    do: not told?(branch, session)

  defp untold?(_branch), do: false

  defp told?(branch, session), do: is_map_key(session.ids, {:input_received, told_id(branch)})

  # The Session as far as it is known, also while it is computed again.
  defp known(%{kernel: %{session: session}}), do: session
  defp known(%{last: last}), do: last

  # The time limit counts from when the line was opened, also after a restart.
  defp arm(%{deadline: nil} = branch) do
    case branch.fork.args.() do
      %{timeout: timeout} when is_integer(timeout) ->
        passed = DateTime.diff(Runtime.now(), branch.runtime.kernel.forked_at, :millisecond)
        timer = Process.send_after(self(), :fork_timeout, max(timeout - passed, 0))
        %{branch | deadline: timer}

      _no_limit ->
        branch
    end
  end

  defp arm(branch), do: branch

  defp end_if_done(branch) do
    %{session: session} = branch.runtime.kernel
    open = open_calls(session)

    cond do
      branch.closing != nil and uncovered?(session, open) ->
        stop_all(branch)

      session.run != nil or open != [] or waiting?(branch) ->
        branch

      # What it was told opened a Run, so without that this is how one after it ended.
      true ->
        write_report(branch, branch.closing || conclusion(branch.runtime.kernel.ended))
    end
  end

  # Whether something is still to be handled. Before a fork has its word, what the
  # application sends waits for that.
  defp waiting?(branch),
    do: Enum.any?(:queue.to_list(branch.put_off), &(not waits?(branch, &1)))

  # What the Loop says of the Run that ended last.
  defp conclusion({_reason, %{error: reason}}), do: {:error, reason}
  defp conclusion({:stopped, _meta}), do: {:cancelled, nil}
  defp conclusion({_reason, meta}), do: {:ok, meta[:conclusion]}

  # Once it is written, `carry_on/1` finds it.
  defp write_report(branch, {outcome, value}) do
    entry = Entry.fork_reported(branch.runtime.line, outcome, value)
    message(%{branch | current: nil}, &Runtime.force(&1, [entry], fn {_reply, rt} -> rt end))
  end

  defp report(branch, {kind, value} = outcome) do
    line = Runtime.line(branch.runtime)

    with supervisor when supervisor != nil <- Names.whereis({:branch_supervisor, line}) do
      result = {:result, supervisor, {kind, value, []}}
      :ok = GenServer.cast(Names.via({:branch, branch.fork.parent}), result)
    end

    # It won't start a call, so it holds no processes of the line it is from.
    tell_manager(branch, :done)
    %{branch | reported: outcome}
  end

  defp close(%{reported: nil, closing: nil} = branch, outcome),
    do: %{branch | closing: outcome} |> cover() |> settle()

  defp close(branch, _outcome), do: branch

  # What goes on is stopped at once, also while nothing can be written.
  defp cover(branch) do
    with %Session{} = session <- known(branch.runtime),
         true <- uncovered?(session, open_calls(session)) do
      stop_all(branch)
    else
      _nothing -> branch
    end
  end

  defp open_calls(session), do: for({_id, %{outcome: nil} = call} <- session.calls, do: call)

  # Whether something goes on that no stop covers yet.
  defp uncovered?(%{run: %{stopped_at: nil}}, _open), do: true
  defp uncovered?(_session, open), do: Enum.any?(open, &(not &1.stopping))

  defp stop_all(branch), do: stop_now(branch, Entry.stop_all(), nil)

  # A stop doesn't wait for a round.
  defp stop_now(%{runtime: %{round: round, storing: nil}} = branch, entry, ref)
       when round != nil,
       do: branch |> update(&Rounds.stop(&1, entry, ref)) |> settle()

  defp stop_now(branch, entry, ref) do
    stop = &Runtime.stop(%{&1 | steps: 0}, entry, ref, fn runtime -> runtime end)
    branch |> update(stop) |> settle()
  end

  defp tell_manager(branch, message) do
    name = Names.via({:plugin_manager, Runtime.line(branch.runtime)})
    :ok = GenServer.cast(name, message)
  end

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
    session = Names.via({:branch_supervisor, Runtime.line(branch.runtime)})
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
      line: runtime.line,
      number: if(runtime.kernel, do: runtime.kernel.session.number, else: :rebuilding),
      open_calls: Map.keys(runtime.calls.open),
      asking_plugins?: runtime.round != nil
    }
  end

  defp arrived(%{runtime: %{storing: storing}} = branch, message) when storing != nil,
    do: put_off(branch, message)

  defp arrived(%{runtime: %{starting?: starting?, round: round}} = branch, message)
       when starting? or round == nil do
    if waits?(branch, message),
      do: put_off(branch, message),
      else: branch |> take_up(message) |> catch_up()
  end

  defp arrived(branch, {:call, _request, _from} = message), do: put_off(branch, message)

  defp arrived(branch, {_kind, content} = message) do
    case Crash.private(fn -> Rounds.news(branch.runtime, content) end) do
      {:ok, runtime} -> settle(%{branch | runtime: runtime})
      :none -> put_off(branch, message)
    end
  end

  # While the Session isn't ready, what may ask a plugin. In a fork that has yet
  # to take what it is told, what the application sends.
  defp waits?(%{runtime: %{starting?: true}} = branch, message),
    do: needs_plugins?(branch, message) or waits_for_word?(branch, message)

  defp waits?(branch, message), do: waits_for_word?(branch, message)

  defp waits_for_word?(branch, {:call, _request, _from}), do: untold?(branch)
  defp waits_for_word?(_branch, _message), do: false

  # What may end in asking a plugin.
  defp needs_plugins?(_agent, {:call, _request, _from}), do: true
  defp needs_plugins?(_agent, {:cast, {:result, _pid, _result}}), do: true
  defp needs_plugins?(_agent, {:info, {:gone, _pid, _reason}}), do: true
  defp needs_plugins?(_agent, _other), do: false

  defp put_off(branch, message), do: %{branch | put_off: :queue.in(message, branch.put_off)}

  # Until one of them has plugins asked, or the storage at work, again. While the
  # Session isn't ready, only what needs no plugin is taken up.
  defp catch_up(%{runtime: %{storing: nil, starting?: true}} = branch), do: take_any(branch)

  defp catch_up(%{runtime: %{storing: nil, round: nil}} = branch) do
    if untold?(branch) do
      take_any(branch)
    else
      case :queue.out(branch.put_off) do
        {{:value, message}, left} -> %{branch | put_off: left} |> take_up(message) |> catch_up()
        {:empty, _nothing} -> branch
      end
    end
  end

  defp catch_up(branch), do: branch

  # The first that doesn't have to wait.
  defp take_any(branch) do
    waiting = :queue.to_list(branch.put_off)

    case Enum.split_while(waiting, &waits?(branch, &1)) do
      {_all, []} ->
        branch

      {before, [message | later]} ->
        branch = %{branch | put_off: :queue.from_list(before ++ later)}
        branch |> take_up(message) |> catch_up()
    end
  end

  # Kept while it is handled, see `start_over/1`.
  defp take_up(branch, message) do
    branch = update(%{branch | current: message}, &Runtime.absorb/1)
    handle(branch, message)
  end

  # What came while the last entry of a fork was being written.
  defp handle(%{reported: reported} = branch, {:call, _request, from}) when reported != nil do
    Runtime.reply(branch.runtime, from, {:rejected, :fork_finished})
    branch
  end

  defp handle(%{runtime: %{kernel: nil}} = branch, {:change, {from, _setup}}),
    do: drop(branch, %{from: from, refused: :rebuilding})

  defp handle(branch, {:change, {from, setup}}),
    do: branch |> message(&Runtime.change(&1, from, setup)) |> follow_tape()

  defp handle(%{runtime: %{kernel: nil} = runtime} = branch, {:call, _request, from}) do
    Runtime.reply(runtime, from, {:error, :rebuilding})
    branch
  end

  defp handle(branch, {:call, {:stop, entry}, from}), do: stop_now(branch, entry, from)

  # A fork that isn't done has a Run or a call open.
  defp handle(%{fork: %{}} = branch, {:call, {:rewind, entry}, from}) do
    reply =
      if Session.find_duplicate(branch.runtime.kernel.session, entry),
        do: :ok,
        else: {:error, :busy}

    Runtime.reply(branch.runtime, from, reply)
    branch
  end

  defp handle(branch, {:call, {:rewind, entry}, from}) do
    message(branch, fn runtime ->
      Runtime.look_back(runtime, entry, from, &answer(&1, from))
    end)
  end

  defp handle(branch, {:call, request, from}) do
    message(branch, fn runtime -> request(request, runtime, &answer(&1, from)) end)
  end

  # If the Session is being computed again, workers report once more after that.
  defp handle(%{runtime: %{kernel: %{}}} = branch, {:cast, {:result, pid, result}}),
    do: message(branch, &CallFlow.reported(&1, pid, result))

  defp handle(branch, {:info, :try_again}), do: update(branch, &Runtime.advance/1)
  defp handle(branch, {:info, :wake}), do: message(branch, &Runtime.advance/1)
  defp handle(branch, {:info, :ask_later}), do: message(branch, &Runtime.ask_again/1)

  # Nothing comes after what a fork has concluded with.
  defp handle(%{runtime: %{kernel: %{reported: reported}}} = branch, {:info, :advance})
       when reported != nil,
       do: follow_tape(put_in(branch.runtime.advancing?, false))

  defp handle(branch, {:info, :advance}),
    do: branch |> update(&step(%{&1 | advancing?: false})) |> follow_tape()

  # What the Run was about when that began may be over. Without one, nothing else would
  # have the plugins of a fork asked again.
  defp handle(branch, {:info, {:plugin_failed, plugin, run}}) do
    cond do
      run == nil and branch.fork != nil -> close(branch, {:error, {:plugin_crashed, plugin}})
      run == nil or run != Runtime.run_of(branch.runtime) -> branch
      true -> stop_now(branch, Entry.stop_failed(plugin), nil)
    end
  end

  defp handle(branch, {:info, {:gone, pid, reason}}),
    do: message(branch, &CallFlow.down(&1, pid, reason))

  defp handle(branch, {:info, {:rewind_ready, from}}),
    do: branch |> message(&Runtime.change(&1, from, :kept)) |> follow_tape()

  defp handle(branch, {:info, {:rewind_failed, id, reason}}),
    do: message(branch, &ModelRewind.failed(&1, id, reason))

  # From a round that was ended, or an adapter that ran into a timeout and got its
  # answer after that.
  defp handle(branch, _late), do: branch

  defp answer({reply, runtime}, from) do
    Runtime.reply(runtime, from, reply)
    %{runtime | replied: from}
  end

  defp request({:take, entry}, runtime, then), do: Runtime.take(runtime, entry, then)

  defp request({:start, entry}, runtime, then), do: CallFlow.request(runtime, entry, then)

  defp request({:background, call_id, meta}, runtime, then),
    do: CallFlow.background(runtime, call_id, meta, then)

  defp request(:ask_again, runtime, then), do: then.({:ok, Runtime.ask_again(runtime)})

  defp set_up(branch, %Setup{} = setup) do
    plugins =
      Map.new(setup.state.config.plugins, fn plugin ->
        id = PluginConfig.id(plugin)
        {id, processes(setup, id)}
      end)

    # The state at hand may be of another list.
    %{data: data} = setup
    other? = branch.runtime.kernel != nil and not match?({^data, _base}, branch.runtime.list)
    skipped = Map.keys(branch.runtime.initial.skipped)

    branch = %{
      branch
      | answered?: true,
        set_up?: true,
        brought: brought(setup),
        plugins: plugins,
        draining: setup.draining
    }

    branch = update(branch, &Runtime.set_up(&1, setup))

    # One that is asked again has missed what was written meanwhile.
    back? = skipped -- Map.keys(branch.runtime.initial.skipped) != []

    if other? or (back? and branch.runtime.kernel != nil),
      do: branch |> update(&read_tape/1) |> settle(),
      else: rebuild(branch)
  end

  # Reads the Tape, if that is what is to be done: once the plugins have said what
  # they bring, and there is an agent and what else is needed.
  defp rebuild(%{set_up?: true, runtime: %{kernel: nil, storing: nil, agent: pid}} = branch)
       when pid != nil do
    writer = Names.whereis({:tape_writer, Runtime.session_id(branch.runtime)})

    if writer && Enum.all?([:entry_pipelines, :tool_runners], &there?(branch.runtime, &1)) do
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

  defp there?(runtime, part), do: Names.whereis({part, Runtime.line(runtime)}) != nil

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
    announce(branch, {:plugin_processes_started, plugin})
  end

  defp happened(branch, plugin, :failed, reason),
    do: announce(branch, {:plugin_processes_failed, plugin, reason})

  defp happened(branch, plugin, :ended, _nothing),
    do: announce(branch, {:plugin_processes_stopped, plugin})

  # The supervisor of a plugin's own processes gives up after too many crashes.
  defp ended(branch, monitor) do
    {plugin, monitors} = Map.pop!(branch.monitors, monitor)
    plugin(%{branch | monitors: monitors}, plugin, :ended, nil)
  end

  # It may have been the last one that the others wait for.
  defp announce(branch, notice),
    do: branch |> update(&Runtime.notify(&1, notice)) |> ready() |> unhold()

  defp unhold(%{runtime: %{holding?: true}} = branch) do
    branch = hold(branch)
    if branch.runtime.holding?, do: branch, else: update(branch, &Runtime.advance/1)
  end

  defp unhold(branch), do: branch

  # What to do next. Calls come first: one that ends may be what a plugin waits
  # for.

  defp step(%{kernel: nil} = runtime), do: runtime

  # What is stopped ends without the plugins, so also before they are ready.
  defp step(%{starting?: starting?, holding?: holding?} = runtime) when starting? or holding? do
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
    entry =
      case runtime.kernel.session.run.failed do
        nil -> Entry.run_finished(:stopped)
        plugin -> Entry.run_finished(:plugin_failed, %{error: {:plugin_crashed, plugin}})
      end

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
