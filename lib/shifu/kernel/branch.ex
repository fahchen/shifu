defmodule Shifu.Kernel.Branch do
  @moduledoc """
  The process that holds one line of a Session, and decides what happens on it.

  It takes one message at a time. Each one leads to at most one group of
  entries, and the sender gets an answer once that group is written. What to do
  next is decided afterwards, with an `:advance` that this process sends to
  itself: it lines up behind everything that has already arrived, so a stop that
  is waiting takes effect before the next call starts.

  Plugins run in another process, see `Shifu.Kernel.Groups`. While they are being
  asked, this one puts off whatever arrives and takes it up in the same order once
  they have answered. That takes a while if one breaks and is tried again. It doesn't put
  off a stop, another time limit, a question for the status, a wish to have that try now, or
  how a call has ended, which it keeps until its turn comes.

  Plugins have to say what they bring, and their processes have to be there, before
  any of them is asked and a call starts. Until then what needs them is put off. Each
  plugin has a `Shifu.Kernel.Plugin` that does both. This process says when, and keeps
  what came of it in a `Shifu.Kernel.LinePlugins`. If one of those processes breaks, this
  one starts it again after a while, and asks no plugin until it is back.

  ## A change of the plugins

  The plugins say what the new list brings while everything else goes on. This process
  then writes the list between two groups. Once the Tape has it, it takes over what they
  brought and computes the Session again, as after a restart. Calls that run go on.
  Until the processes of new plugins are up, none proposes and no call starts.

  Whatever fails on the way, the Tape says which list counts: this process looks at it
  once it is clear what is there.

  A process of a plugin or a fork that is gone may have broken, or the line is
  closing, and the reason doesn't tell. So this process finds that out first, see
  `Shifu.Kernel.Closing`. Until then, and if it is closing, nothing is written about them.

  ## Forks

  A fork is held by a process of this kind too, started for the call that opens it.
  It first writes its own `:fork_started` group, and then what it is told, as an input.
  After that it works as the main line does, with a list of plugins of its own, see
  `Shifu.Kernel.LinePlugins`.

  Once it has no Run and no open call, it writes what it has concluded with as
  `:fork_reported`, and takes nothing more. Then it reports that to the line that opened
  it, the way a plugin says how a call has ended, and that line writes it, too. If
  something breaks in between, the first one is on the Tape: a process that finds it there
  only reports. The fork is ended once the other line has it. Asked to end before, it
  stops what it has open and reports then.

  ## The agent

  What comes from outside arrives from the `Shifu.Kernel.Agent`, and the answer
  goes back to it. It is told what was written, too. This process says hello to the
  agent when it starts, and again to the next one if the agent is gone. Neither
  ever waits for the other, so the agent goes on while this process is busy.

  ## The Tape

  This process writes its line by itself and waits for that, so it is up to the adapter
  how long a stop and a question for the status may take, see `Shifu.Tape`. A task reads.
  While one does, this process puts off whatever arrives, as during a group, and takes a stop
  and a question for the status all the same.

  When the Tape can't be written, this process goes on, see `Shifu.Kernel.Runtime`: calls
  run on, and it finds out what was written as soon as the Tape can be read. Until then
  whatever comes from outside is refused. After a crash of this process nothing else is left of
  the line: its plugins, tools and forks have ended with it.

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
  alias Shifu.Kernel.Closing
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Group
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.LinePlugins
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Replay
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Status
  alias Shifu.Plugin
  alias Shifu.Session

  @typep message ::
           {:call, term(), Runtime.from()}
           | {:cast, term()}
           | {:info, term()}
           | {:change, {Runtime.from(), Setup.t()}}

  typed_structor do
    @typedoc """
      * `put_off` - what arrived while plugins were being asked, or weren't ready, or
        the Tape was read
      * `monitor` - of the agent
      * `answered?` - plugins have said what they bring, and don't have to start over
      * `plugins` - what this process knows of them
      * `asked` - the questions about what is gone that aren't answered yet
      * `fork` - the line that a fork is opened for and the arguments of the call
      * `closing` - what a fork that is to end reports once it has
      * `reported` - what it has reported
      * `deadline` - the timer of its time limit, once that is known
    """

    field :runtime, Runtime.t(), enforce: true
    field :put_off, :queue.queue(message()), default: :queue.new()
    field :monitor, reference()
    field :answered?, boolean(), default: false
    field :plugins, LinePlugins.t(), enforce: true
    field :asked, Closing.t(), enforce: true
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
    * `:tape` - where the entries are
    * `:line` - `"main"`, or the name of a fork
    * `:snapshot_every` - number of entries between two snapshots
    * `:max_proposals` - how many in a row, without a message in between
    * `:hibernate_after` - milliseconds without a message

  For the main line also `:given`, a function that returns the plugins the application has
  given, see `Shifu.Kernel.PluginList.given/1`, and for a fork `:fork`.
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
    # Until it is known which there are.
    {:ok, config} = Config.new([])

    name = opts[:line]
    state = State.new(config, session_id, %{})
    branch_opts = Keyword.take(opts, [:tape, :snapshot_every, :max_proposals, :hibernate_after])

    runtime = %Runtime{
      line: name,
      initial: put_in(state.session.line, name),
      tape: Keyword.fetch!(opts, :tape),
      calls: %Calls{session_id: session_id, line: name, branch_opts: branch_opts, config: config},
      snapshot_every: Keyword.fetch!(opts, :snapshot_every),
      max_proposals: Keyword.fetch!(opts, :max_proposals)
    }

    branch = %__MODULE__{
      fork: opts[:fork],
      runtime: runtime,
      plugins: LinePlugins.new(opts),
      asked: Closing.new()
    }

    {:ok, attach(branch)}
  end

  # What the agent hands over. None of the answers waits for a group.

  @impl GenServer
  def handle_cast({:request, ref, :status}, branch) do
    status =
      if untold?(branch),
        do: Status.starting(LinePlugins.states(branch.plugins)),
        else: Status.of(branch.runtime, LinePlugins.states(branch.plugins))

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
    session = Runtime.session(branch.runtime)

    if session == nil or not told?(branch, session),
      do: {:noreply, arrived(branch, {:call, request, ref})},
      else: {:noreply, stop_now(branch, entry, ref)}
  end

  # The line that opened this fork, or its time limit, wants it to end.
  def handle_cast({:close, outcome}, branch), do: {:noreply, close(branch, outcome)}

  def handle_cast({:request, ref, {:stop, entry}}, branch),
    do: {:noreply, stop_now(branch, entry, ref)}

  def handle_cast({:request, ref, {:set_timeout, id, timeout}}, branch) do
    :ok = Runtime.reply(branch.runtime, ref, CallFlow.set_timeout(branch.runtime, id, timeout))
    {:noreply, branch}
  end

  # That is what a group may wait for.
  def handle_cast({:request, ref, :ask_again}, branch) do
    Runtime.reply(branch.runtime, ref, :ok)
    :ok = Groups.retry_now(branch.runtime)
    {:noreply, message(branch, &Runtime.advance/1)}
  end

  # The plugins are asked while this goes on.
  def handle_cast({:request, ref, {:configure, change}}, branch),
    do: {:noreply, coordinate(branch, &LinePlugins.change(&1, ref, change))}

  def handle_cast({:request, ref, request}, branch),
    do: {:noreply, arrived(branch, {:call, request, ref})}

  # How calls have ended. That is noted at once, whatever goes on.

  def handle_cast({:plugin, _pid, _plugin, {:result, id, outcome}}, branch),
    do: {:noreply, branch |> message(&CallFlow.result(&1, id, outcome)) |> settle()}

  def handle_cast({:fork, pid, outcome}, branch),
    do: {:noreply, branch |> message(&CallFlow.reported(&1, pid, outcome)) |> settle()}

  # What concerns the plugins. None of it waits for a group, which may be waiting for the next
  # try of what broke.

  def handle_cast({:plugin, _pid, _plugin, {:crashed, crash}}, branch),
    do: {:noreply, update(branch, &Runtime.crashed(&1, crash))}

  def handle_cast({:plugin, _pid, _plugin, {:notice, notice}}, branch),
    do: {:noreply, update(branch, &Runtime.notify_once(&1, notice))}

  def handle_cast(:plugins_supervised, branch),
    do: {:noreply, coordinate(branch, &LinePlugins.supervised/1)}

  def handle_cast({:plugin, pid, plugin, news}, branch),
    do: {:noreply, heard(branch, LinePlugins.hear(branch.plugins, pid, plugin, news))}

  # From the agent: the plugins can't be had, but the Session has worked before.
  def handle_cast(:retry, branch), do: {:noreply, coordinate(branch, &LinePlugins.retry/1)}

  # From a fork of this line.
  def handle_cast({:share, fork}, branch),
    do: {:noreply, coordinate(branch, &LinePlugins.share(&1, fork))}

  def handle_cast({:shares, fork, plugins}, branch),
    do: {:noreply, coordinate(branch, &LinePlugins.shares(&1, fork, plugins))}

  # From the line this fork is from.
  def handle_cast({:shared, list, inherited}, branch),
    do: {:noreply, coordinate(branch, &LinePlugins.inherit(&1, list, inherited))}

  def handle_cast(:share_again, branch),
    do: {:noreply, coordinate(branch, &LinePlugins.share_again/1)}

  # From the task that has the plugins catch up. Some come too late.
  def handle_cast({Replay, _id, _news} = message, branch),
    do: {:noreply, arrived(branch, {:cast, message})}

  # Only the kernel casts to this, so that is a bug in it.
  def handle_cast(_unknown, branch), do: {:stop, {:bad_cast, __MODULE__}, branch}

  @impl GenServer
  def handle_info(:attach, branch), do: {:noreply, attach(branch)}

  # A while after the Tape has failed.
  def handle_info(:read_again, branch),
    do: {:noreply, settle(put_in(branch.runtime.down, :due))}

  def handle_info({ref, answer}, %{runtime: %{reading: {ref, about}}} = branch) do
    Process.demonitor(ref, [:flush])
    {:noreply, branch |> update(&Runtime.have_read(&1, about, answer)) |> settle()}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{monitor: monitor} = branch) do
    branch = update(branch, &Runtime.agent_gone/1)
    put_off = :queue.filter(&(not match?({:call, _request, _from}, &1)), branch.put_off)
    {:noreply, attach(%{branch | monitor: nil, put_off: put_off})}
  end

  def handle_info({Agent, :entries, entries}, branch),
    do: {:noreply, branch |> update(&Runtime.heard(&1, entries)) |> settle()}

  def handle_info({:close_timeout, pid}, branch),
    do: {:noreply, branch |> update(&CallFlow.close_timeout(&1, pid)) |> settle()}

  def handle_info(:fork_timeout, branch),
    do: {:noreply, close(branch, {:error, :timeout})}

  # Otherwise it starts over once the Tape can be written.
  def handle_info(:resume_group, branch) do
    resume = &Runtime.if_current(&1, fn runtime -> Groups.resume(runtime) end)
    {:noreply, branch |> update(resume) |> settle()}
  end

  def handle_info(message, branch) do
    case LinePlugins.handle(branch.plugins, message) do
      :none -> {:noreply, asked(branch, message)}
      news -> {:noreply, heard(branch, news)}
    end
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
        :ok = tell_agent(branch, LinePlugins.outcome(branch.plugins))
        settle(put_in(%{branch | monitor: monitor}.runtime.agent, agent))
    end
  end

  # The agent goes by the plugins of the main line. Without that there is no Session, so it
  # is for the agent to end.
  defp tell_agent(%{fork: nil} = branch, outcome) do
    message =
      case outcome do
        {:ok, _setup} -> :set_up
        {:error, reason} -> {:not_set_up, reason}
        {:gone, reason} -> {:give_up, reason}
        nil -> nil
      end

    if message, do: cast_agent(branch, message), else: :ok
  end

  defp tell_agent(_of_a_fork, _outcome), do: :ok

  defp cast_agent(branch, message),
    do: GenServer.cast(Names.via({:agent, Runtime.session_id(branch.runtime)}), message)

  # Goes on with what waited for the Tape or for a group.
  defp settle(branch),
    do: branch |> update(&Runtime.absorb/1) |> follow_tape() |> ready() |> catch_up()

  # Looks at which list of plugins the Tape has, once the state is what is there. Each step
  # may begin something, and the others then have to wait.
  defp follow_tape(branch) do
    steps = [&fail/1, &ask_to_rewind/1, &conclude/1, &drain/1, &carry_on/1]
    Enum.reduce(steps, branch, &if(still?(&2), do: &1.(&2), else: &2))
  end

  defp still?(%{runtime: runtime}), do: runtime.group == nil and Runtime.current?(runtime)

  # Has the Run fail for which a plugin was given up. What it was about when that began may
  # be over. Without one, nothing else would have the plugins of a fork asked again.
  defp fail(%{runtime: %{failing: {plugin, run}}} = branch) do
    branch = put_in(branch.runtime.failing, nil)

    cond do
      run == nil and branch.fork != nil -> close(branch, {:error, {:plugin_crashed, plugin}})
      run == nil or run != Runtime.run_of(branch.runtime) -> branch
      true -> stop_now(branch, Entry.stop_failed(plugin), nil)
    end
  end

  defp fail(branch), do: branch

  # A fork changes no plugins, so there is nobody to ask.
  defp ask_to_rewind(
         %{fork: %{}, runtime: %{asking: {{{:call, _id}, _rewind} = from, _list}}} = branch
       ) do
    branch = put_in(branch.runtime.asking, nil)
    arrived(branch, {:info, {:rewind_ready, from}})
  end

  # The plugins that come back are got ready, one change at a time.
  defp ask_to_rewind(%{runtime: %{asking: {from, list}}} = branch) do
    branch = put_in(branch.runtime.asking, nil)
    coordinate(branch, &LinePlugins.change(&1, from, {:rewind, list}))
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

      # One that was written after the list was read.
      _another ->
        branch = update(%{branch | answered?: false}, &%{&1 | starting?: true})
        coordinate(branch, &LinePlugins.outdated/1)
    end
  end

  defp conclude(branch), do: branch

  defp written?(%{from: {_ref, rewind}}, session),
    do: Session.find_duplicate(session, rewind.proof) != nil

  defp written?(%{setup: setup}, session), do: session.configured == setup.data

  defp drop(branch, %{from: from, refused: reason}) do
    Runtime.reply(branch.runtime, from, {:error, reason || :not_written})
    coordinate(branch, &LinePlugins.not_written(&1, from))
  end

  defp adopt(branch, %{from: from, setup: setup}) do
    setup = %{setup | base: setup.data}
    Runtime.reply(branch.runtime, from, :ok)

    # The next change may be ready by then, and waits until the Tape is read.
    branch
    |> update(&%{Runtime.set_up(&1, setup) | crash: nil, outdated?: true})
    |> coordinate(&LinePlugins.written(&1, setup.data))
    |> hold()
    |> settle()
  end

  # Until new processes are up, nothing is proposed and no call starts.
  defp hold(branch),
    do: put_in(branch.runtime.holding?, LinePlugins.starting?(branch.plugins))

  # The processes of a plugin that is gone stay as long as one of its tools runs.
  defp drain(%{plugins: %{draining: []}} = branch), do: branch

  defp drain(branch),
    do: coordinate(branch, &LinePlugins.drain(&1, Calls.plugins(branch.runtime.calls)))

  # What a fork does of its own accord: open its line, take what it is told, and
  # report once it is done.
  defp carry_on(%{fork: %{}, reported: nil, runtime: %{starting?: false}} = branch) do
    %{runtime: %{kernel: %{forked_at: forked_at}} = runtime} = branch

    cond do
      runtime.kernel.reported != nil -> report(branch, runtime.kernel.reported)
      # Something is on its way.
      runtime.advancing? -> branch
      forked_at == nil -> open(branch)
      untold?(branch) -> tell(arm(branch))
      true -> end_if_done(arm(branch))
    end
  end

  defp carry_on(branch), do: branch

  defp open(%{closing: nil} = branch) do
    %{from: from} = branch.fork.args.()
    message(branch, &Runtime.open_line(&1, from))
  end

  defp open(branch), do: report(branch, branch.closing)

  defp tell(%{closing: nil, runtime: %{refused: nil}} = branch) do
    %{text: text} = branch.fork.args.()
    entry = Entry.input_received(told_id(branch), text)

    message(branch, &Runtime.take(&1, entry, fn result -> told(result) end))
  end

  # A plugin may have called something before the fork was told, which it ends first.
  defp tell(%{closing: nil} = branch),
    do: end_if_done(%{branch | closing: branch.runtime.refused})

  defp tell(branch), do: end_if_done(branch)

  defp told({:ok, runtime}), do: runtime

  # It can't be told, so there is nothing for it to do.
  defp told({{:rejected, reason}, runtime}),
    do: Runtime.advance(%{runtime | refused: {:error, {:rejected, reason}}})

  # The Tape failed, after which this is tried again, or a plugin was given up.
  defp told({{:error, _reason}, runtime}), do: runtime

  defp told_id(branch), do: {:shifu_fork, branch.runtime.line}

  # Whether it is a fork that doesn't have what it is told yet.
  defp untold?(%{fork: %{}, runtime: %{kernel: %{session: session}}} = branch),
    do: not told?(branch, session)

  defp untold?(_branch), do: false

  defp told?(branch, session), do: is_map_key(session.ids, {:input_received, told_id(branch)})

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

  # Whatever has come meanwhile is refused, so it reports before that has its turn. If it isn't
  # written, `carry_on/1` tries again once the Tape works.
  defp write_report(branch, {outcome, value}) do
    entry = Entry.fork_reported(branch.runtime.line, outcome, value)
    branch = message(branch, &elem(Runtime.force(&1, [entry]), 1))
    if still?(branch), do: report(branch, {outcome, value}), else: branch
  end

  defp report(branch, {kind, value} = outcome) do
    line = Runtime.line(branch.runtime)

    with supervisor when supervisor != nil <- Names.whereis({:branch_supervisor, line}) do
      report = {:fork, supervisor, {kind, value, []}}
      :ok = GenServer.cast(Names.via({:branch, branch.fork.parent}), report)
    end

    # It won't start a call, so it holds no processes of the line it is from.
    coordinate(%{branch | reported: outcome}, &LinePlugins.done/1)
  end

  defp close(%{reported: nil, closing: nil} = branch, outcome),
    do: %{branch | closing: outcome} |> cover() |> settle()

  defp close(branch, _outcome), do: branch

  # What goes on is stopped at once, also while nothing can be written.
  defp cover(branch) do
    with %Session{} = session <- Runtime.session(branch.runtime),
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

  # A stop doesn't wait for a group.
  defp stop_now(branch, entry, ref),
    do: branch |> update(&Groups.stop(&1, entry, ref)) |> settle()

  # Whether something of a plugin broke, its supervisor has to say, see `asked/2`.
  defp heard(branch, {:lost, loss}), do: ask(branch, {:lost, loss})
  defp heard(branch, {:ok, plugins}), do: coordinate(branch, fn _before -> plugins end)

  # Has `Shifu.Kernel.LinePlugins` go on, and does what comes of it.
  defp coordinate(branch, fun) do
    {events, plugins} = branch.plugins |> fun.() |> LinePlugins.take_events()

    events
    |> Enum.reduce(%{branch | plugins: plugins}, &happened(&2, &1))
    |> ready()
    |> unhold()
  end

  defp happened(branch, {:setup, setup}) do
    branch = update(%{branch | answered?: true}, &Runtime.set_up(&1, setup))
    :ok = tell_agent(branch, {:ok, setup})
    settle(branch)
  end

  # The agent decides what comes of that. A fork whose plugins can't be had before it is
  # opened ends with that.
  defp happened(%{fork: nil} = branch, {:not_set_up, reason}) do
    :ok = tell_agent(branch, {:error, reason})
    branch
  end

  defp happened(branch, {:not_set_up, reason}), do: report(branch, {:error, reason})

  # Whoever follows the Session hears first what broke. Whatever runs is ended with it.
  defp happened(%{fork: nil} = branch, {:give_up, reason}) do
    :ok = tell_agent(branch, {:gone, reason})
    branch
  end

  defp happened(branch, {:give_up, reason}),
    do: report(branch, branch.reported || {:error, reason})

  defp happened(branch, {:storage_failed, _reason} = message) do
    :ok = cast_agent(branch, message)
    branch
  end

  defp happened(branch, {:gone, plugin, pid}),
    do: message(branch, &CallFlow.plugin_gone(&1, pid, plugin))

  defp happened(branch, {:notice, notice}), do: update(branch, &Runtime.notify(&1, notice))

  defp happened(branch, {:refused, from, reason}) do
    Runtime.reply(branch.runtime, from, {:error, reason})
    branch
  end

  defp happened(branch, {:change, from, setup}), do: arrived(branch, {:change, {from, setup}})

  defp happened(branch, :down),
    do: update(branch, &Groups.park(%{&1 | starting?: true}))

  # A change that waits for its turn goes, too, and one that is about to be written.
  defp happened(branch, :over_again) do
    {changes, others} =
      branch.put_off |> :queue.to_list() |> Enum.split_with(&match?({:change, _change}, &1))

    writing = if branch.runtime.change, do: [branch.runtime.change.from], else: []

    for from <- writing ++ for({:change, {from, _setup}} <- changes, do: from),
        do: Runtime.reply(branch.runtime, from, {:error, :restarted})

    branch = %{branch | answered?: false, put_off: :queue.from_list(others)}
    update(branch, &Groups.park(%{&1 | starting?: true, change: nil}))
  end

  defp asked(branch, message) do
    case Closing.answer(branch.asked, message) do
      {:broke, label, asked} -> broke(%{branch | asked: asked}, label)
      {:closing, asked} -> %{branch | asked: asked}
      :none -> info(branch, message)
    end
  end

  defp info(branch, {:DOWN, monitor, :process, pid, reason}) do
    if Calls.find(branch.runtime.calls, pid),
      do: ask(branch, {:fork, pid, reason}),
      else: arrived(branch, {:info, {:DOWN, monitor, :process, pid, reason}})
  end

  defp info(branch, message), do: arrived(branch, {:info, message})

  defp ask(branch, label),
    do: %{branch | asked: Closing.ask(branch.asked, Runtime.line(branch.runtime), label)}

  defp broke(branch, {:lost, loss}), do: coordinate(branch, &LinePlugins.broke(&1, loss))

  defp broke(branch, {:fork, pid, reason}),
    do: branch |> message(&CallFlow.fork_gone(&1, pid, reason)) |> settle()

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
      number: runtime.kernel && runtime.kernel.session.number,
      open_calls: Map.keys(runtime.calls.open),
      asking_plugins?: runtime.group != nil
    }
  end

  defp arrived(%{runtime: runtime} = branch, message) do
    cond do
      runtime.down != nil and needs_plugins?(message) -> refuse(message, branch)
      not Runtime.current?(runtime) or waits?(branch, message) -> put_off(branch, message)
      runtime.starting? or runtime.group == nil -> branch |> handle(message) |> catch_up()
      true -> during_group(branch, message)
    end
  end

  defp during_group(branch, {:call, _request, _from} = message), do: put_off(branch, message)

  defp during_group(branch, {_kind, content} = message) do
    case Crash.private(fn -> Groups.news(branch.runtime, content) end) do
      {:ok, runtime} -> settle(%{branch | runtime: runtime})
      :none -> put_off(branch, message)
    end
  end

  # Nothing can be written, and nobody knows for how long.
  defp refuse({:call, _request, from}, branch) do
    Runtime.reply(branch.runtime, from, {:error, :storage_down})
    branch
  end

  defp refuse({:change, {from, _setup}}, branch),
    do: drop(branch, %{from: from, refused: :storage_down})

  # While the Session isn't ready, what may ask a plugin. In a fork that has yet
  # to take what it is told, what the application sends.
  defp waits?(%{runtime: %{starting?: true}} = branch, message),
    do: needs_plugins?(message) or waits_for_word?(branch, message)

  defp waits?(branch, message), do: waits_for_word?(branch, message)

  defp waits_for_word?(branch, {:call, _request, _from}), do: untold?(branch)
  defp waits_for_word?(_branch, _message), do: false

  # What may end in asking a plugin.
  defp needs_plugins?({:call, _request, _from}), do: true
  defp needs_plugins?({:change, _change}), do: true
  defp needs_plugins?(_other), do: false

  defp put_off(branch, message), do: %{branch | put_off: :queue.in(message, branch.put_off)}

  # Until one of them has plugins asked, or the Tape read, again. While the Session isn't
  # ready, only what needs no plugin is taken up.
  defp catch_up(branch) do
    branch = update(branch, &Runtime.read_due/1)
    %{runtime: %{down: down, starting?: starting?, group: group} = runtime} = branch

    cond do
      down != nil -> refuse_waiting(branch)
      not Runtime.current?(runtime) -> branch
      starting? or (group == nil and untold?(branch)) -> take_any(branch)
      group == nil -> take_next(branch)
      true -> branch
    end
  end

  defp refuse_waiting(branch) do
    {refused, others} = Enum.split_with(:queue.to_list(branch.put_off), &needs_plugins?/1)
    Enum.reduce(refused, %{branch | put_off: :queue.from_list(others)}, &refuse/2)
  end

  defp take_next(branch) do
    case :queue.out(branch.put_off) do
      {{:value, message}, left} -> %{branch | put_off: left} |> handle(message) |> catch_up()
      {:empty, _nothing} -> branch
    end
  end

  # The first that doesn't have to wait.
  defp take_any(branch) do
    waiting = :queue.to_list(branch.put_off)

    case Enum.split_while(waiting, &waits?(branch, &1)) do
      {_all, []} ->
        branch

      {before, [message | later]} ->
        branch = %{branch | put_off: :queue.from_list(before ++ later)}
        branch |> handle(message) |> catch_up()
    end
  end

  # What came while the last entry of a fork was being written.
  defp handle(%{reported: reported} = branch, {:call, _request, from}) when reported != nil do
    Runtime.reply(branch.runtime, from, {:rejected, :fork_finished})
    branch
  end

  defp handle(branch, {:change, {from, setup}}),
    do: branch |> message(&Runtime.change(&1, from, setup)) |> follow_tape()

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

  defp handle(branch, {:call, {:rewind, entry}, from}),
    do: message(branch, &Runtime.look_back(&1, entry, from))

  defp handle(branch, {:call, request, from}) do
    message(branch, fn runtime -> request(request, runtime, &answer(&1, from)) end)
  end

  defp handle(branch, {:info, :try_again}), do: update(branch, &Runtime.advance/1)
  defp handle(branch, {:info, :wake}), do: message(branch, &Runtime.advance/1)

  # Nothing comes after what a fork has concluded with.
  defp handle(%{runtime: %{kernel: %{reported: reported}}} = branch, {:info, :advance})
       when reported != nil,
       do: follow_tape(put_in(branch.runtime.advancing?, false))

  defp handle(branch, {:info, :advance}),
    do: branch |> update(&step(Runtime.snapshot(%{&1 | advancing?: false}))) |> follow_tape()

  defp handle(branch, {:info, {:rewind_ready, from}}),
    do: branch |> message(&Runtime.change(&1, from, :kept)) |> follow_tape()

  defp handle(branch, {:info, {:rewind_failed, id, reason}}),
    do: message(branch, &ModelRewind.failed(&1, id, reason))

  # From a group that was ended, or an adapter that ran into a timeout and got its
  # answer after that.
  defp handle(branch, _late), do: branch

  defp answer({reply, runtime}, from) do
    Runtime.reply(runtime, from, reply)
    runtime
  end

  defp request({:take, entry}, runtime, then), do: Runtime.take(runtime, entry, then)

  defp request({:start, entry}, runtime, then), do: CallFlow.request(runtime, entry, then)

  defp request({:background, call_id, meta}, runtime, then),
    do: CallFlow.background(runtime, call_id, meta, then)

  # Gets ready if nothing is missing.
  defp ready(%{runtime: %{starting?: true} = runtime, answered?: true} = branch) do
    if Runtime.current?(runtime) and not LinePlugins.starting?(branch.plugins) do
      branch
      |> update(&(%{&1 | starting?: false} |> Groups.resume() |> Runtime.advance()))
      |> catch_up()
    else
      branch
    end
  end

  defp ready(branch), do: branch

  defp unhold(%{runtime: %{holding?: true}} = branch) do
    branch = hold(branch)
    if branch.runtime.holding?, do: branch, else: update(branch, &Runtime.advance/1)
  end

  defp unhold(branch), do: branch

  # What to do next. Calls come first: one that ends may be what a plugin waits
  # for.

  # What is stopped ends without the plugins, so also before they are ready.
  defp step(%{starting?: starting?, holding?: holding?} = runtime) when starting? or holding? do
    runtime
    |> stop_waiting()
    |> CallFlow.end_stopped()
    |> Runtime.if_current(fn runtime ->
      if not runtime.advancing? and Plugin.stopping?(runtime.kernel.session),
        do: finish_stopped(runtime),
        else: runtime
    end)
  end

  defp step(runtime), do: runtime |> stop_waiting() |> CallFlow.work(&decide/1)

  # If something was written, an :advance is on its way.
  defp decide(runtime) do
    cond do
      runtime.advancing? or not Runtime.current?(runtime) -> runtime
      Plugin.stopping?(runtime.kernel.session) -> finish_stopped(runtime)
      true -> ask_plugins(runtime)
    end
  end

  # Nothing starts in a Run that is being stopped. It ends here, whatever plugins do,
  # once its calls have ended.
  defp finish_stopped(runtime) do
    entry =
      case runtime.kernel.session.run.failed do
        nil -> Entry.run_finished(:stopped)
        plugin -> Entry.run_finished(:plugin_failed, %{error: {:plugin_crashed, plugin}})
      end

    case Rules.check(runtime.kernel.session, entry) do
      :ok -> runtime |> Runtime.force([entry]) |> elem(1)
      {:error, :busy} -> runtime
    end
  end

  # None of them would get another answer than the one that was given up.
  defp ask_plugins(%{gave_up?: true} = runtime), do: runtime

  defp ask_plugins(%{steps: max, max_proposals: max} = runtime) do
    notice = {:too_many_steps, max}
    Runtime.notify(%{runtime | idle: %{Runtime.idle() | wait: notice}}, notice)
  end

  defp ask_plugins(runtime) do
    Groups.run(%{runtime | idle: Runtime.idle()}, [:propose], &Group.next/1, fn
      {:write, draft, runtime} ->
        %{runtime | steps: runtime.steps + 1} |> Runtime.write(draft) |> elem(1)

      {{:idle, idle}, _draft, runtime} ->
        wait(%{runtime | idle: idle}, idle.after)

      {{:crash, _crash}, _draft, runtime} ->
        runtime
    end)
  end

  defp wait(runtime, nil), do: runtime
  defp wait(runtime, ms), do: %{runtime | wake: Process.send_after(self(), :wake, ms)}

  defp stop_waiting(%{wake: nil} = runtime), do: runtime

  defp stop_waiting(runtime) do
    Process.cancel_timer(runtime.wake)
    %{runtime | wake: nil}
  end

  # Something happened, so plugins may propose again as often as before, also after one was
  # given up.
  defp message(branch, fun), do: update(branch, &fun.(%{&1 | steps: 0, gave_up?: false}))

  defp update(branch, fun),
    do: %{branch | runtime: Crash.private(fn -> fun.(branch.runtime) end)}
end
