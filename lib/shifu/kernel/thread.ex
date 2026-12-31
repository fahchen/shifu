defmodule Shifu.Kernel.Thread do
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

  Once it is idle and has no open call, it writes what it has concluded with as
  `:fork_reported`, and takes nothing more. Then it reports that to the line that opened
  it, the way a plugin says how a call has ended, and that line writes it, too. If
  something breaks in between, the first one is on the Tape: a process that finds it there
  only reports. The fork is ended once the other line has it. Asked to end before, it
  stops what it has open and reports then.

  ## The other lines, and the application

  Applications send what is for a line to its process. The one of the main line answers
  for a line that has none, holds the subscribers, and has the whole Session end if its
  plugins can't be had or the storage doesn't work for a minute.

  A line hears of the others from its neighbours in the tree, see `Shifu.Kernel.News`. The
  processes of lines only cast to each other, so none ever waits for another one.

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

  require Logger

  alias Shifu.Entry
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
  alias Shifu.Kernel.News
  alias Shifu.Kernel.Replay
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.SessionSupervisor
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
      * `answered?` - plugins have said what they bring, and don't have to start over
      * `plugins` - what this process knows of them
      * `asked` - the questions about what is gone that aren't answered yet
      * `fork` - the line that a fork is opened for and the arguments of the call
      * `closing` - what a fork that is to end reports once it has
      * `reported` - what it has reported
      * `deadline` - the timer of its time limit, once that is known
      * `waiter` - who waits until the plugins of the main line have said what they bring
      * `worked` - whether they have at least once, which the next process has to know, too
      * `given_up?` - this process has the Session end
    """

    field :runtime, Runtime.t(), enforce: true
    field :put_off, :queue.queue(message()), default: :queue.new()
    field :answered?, boolean(), default: false
    field :plugins, LinePlugins.t(), enforce: true
    field :asked, Closing.t(), enforce: true
    field :fork, %{parent: Names.line(), args: (-> map())}
    field :closing, outcome()
    field :reported, outcome()
    field :deadline, reference()
    field :waiter, reference()
    field :worked, :atomics.atomics_ref()
    field :given_up?, boolean(), default: false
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

  For the main line also

    * `:given` - a function that returns the plugins the application has given, see
      `Shifu.Kernel.PluginList.given/1`
    * `:waiter` - an alias that is told how asking the plugins went
    * `:worked` - an `:atomics` with a 0, which outlives this process

  and for a fork `:fork`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :id)
    idle = Keyword.take(opts, [:hibernate_after])

    GenServer.start_link(
      __MODULE__,
      opts,
      [name: Names.via({:thread, Names.line(session_id, Keyword.fetch!(opts, :line))})] ++ idle
    )
  end

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :id)
    # Until it is known which there are.
    {:ok, config} = Config.new([])

    name = opts[:line]
    state = State.new(config, session_id, %{})
    fork_opts = Keyword.take(opts, [:tape, :snapshot_every, :max_proposals, :hibernate_after])

    runtime = %Runtime{
      line: name,
      initial: put_in(state.session.line, name),
      tape: Keyword.fetch!(opts, :tape),
      news: News.new(Keyword.fetch!(opts, :tape)),
      calls: %Calls{session_id: session_id, line: name, fork_opts: fork_opts, config: config},
      snapshot_every: Keyword.fetch!(opts, :snapshot_every),
      max_proposals: Keyword.fetch!(opts, :max_proposals)
    }

    thread = %__MODULE__{
      fork: opts[:fork],
      runtime: runtime,
      plugins: LinePlugins.new(opts, worked?(opts[:worked])),
      asked: Closing.new(),
      waiter: opts[:waiter],
      worked: opts[:worked]
    }

    {:ok, thread}
  end

  # Of a fork nobody has to know here: it is on the Tape if it has worked.
  defp worked?(nil), do: false
  defp worked?(worked), do: :atomics.get(worked, 1) == 1

  # From outside. None of the answers waits for a group.

  @impl GenServer
  def handle_call(:status, _from, %{reported: reported} = thread) when reported != nil,
    do: {:reply, {:rejected, :fork_finished}, thread}

  def handle_call(:status, _from, thread) do
    status =
      if untold?(thread),
        do: Status.starting(LinePlugins.states(thread.plugins)),
        else: Status.of(thread.runtime, LinePlugins.states(thread.plugins))

    {:reply, status, thread}
  end

  # A call and not a cast, so that a tool goes no faster than this process.
  def handle_call({:output, call_id, try, piece}, _from, thread) do
    %{runtime: %{line: line, calls: calls} = runtime} = thread

    if Calls.shown?(calls, call_id, try),
      do: Runtime.announce(runtime, line, {:output, call_id, piece})

    {:reply, :ok, thread}
  end

  # What only the main line is asked.

  def handle_call(:forks, _from, thread),
    do: {:reply, Runtime.open_forks(thread.runtime), thread}

  def handle_call({:on, line, request}, _from, thread),
    do: {:reply, Runtime.without_process(thread.runtime, line, request), thread}

  # With `:now` it wants of the lines that aren't in `seen` only what comes from now on.
  def handle_call({:subscribe, pid, seen, others}, from, thread),
    do: {:noreply, hear(thread, &Runtime.subscribe(&1, pid, seen, others, from))}

  # A fork that ends takes nothing more.
  def handle_call(request, _from, %{closing: closing, reported: reported} = thread)
      when closing != nil or reported != nil,
      do: {:reply, Runtime.fork_finished(thread.runtime, request), thread}

  # A stop before there is anything to stop waits, or it would be what opens the line.
  def handle_call({:stop, entry} = request, from, %{fork: %{}} = thread) do
    session = Runtime.session(thread.runtime)

    if session == nil or not told?(thread, session),
      do: {:noreply, arrived(thread, {:call, request, from})},
      else: {:noreply, stop_now(thread, entry, from)}
  end

  def handle_call({:stop, entry}, from, thread),
    do: {:noreply, stop_now(thread, entry, from)}

  def handle_call({:set_timeout, id, timeout}, _from, thread),
    do: {:reply, CallFlow.set_timeout(thread.runtime, id, timeout), thread}

  # That is what a group may wait for.
  def handle_call(:ask_again, from, thread) do
    GenServer.reply(from, :ok)
    :ok = Groups.retry_now(thread.runtime)
    {:noreply, message(thread, &Runtime.advance/1)}
  end

  # The plugins are asked while this goes on.
  def handle_call({:configure, change}, from, thread),
    do: {:noreply, coordinate(thread, &LinePlugins.change(&1, from, change))}

  def handle_call(request, from, thread),
    do: {:noreply, arrived(thread, {:call, request, from})}

  # From the other lines.

  @impl GenServer
  def handle_cast({:heard, last, entries}, thread),
    do: {:noreply, hear(thread, &Runtime.heard(&1, last, entries))}

  def handle_cast({:notice, line, notice}, thread),
    do: {:noreply, update(thread, &Runtime.announce(&1, line, notice))}

  def handle_cast({:storage_failed, reason}, thread) do
    {how, news} = News.storage_failed(thread.runtime.news)
    thread = put_in(thread.runtime.news, news)
    {:noreply, if(how == :over, do: give_up(thread, {:storage, reason}), else: thread)}
  end

  # The line that opened this fork, or its time limit, wants it to end.
  def handle_cast({:close, outcome}, thread), do: {:noreply, close(thread, outcome)}

  # How calls have ended. That is noted at once, whatever goes on.

  def handle_cast({:plugin, _pid, _plugin, {:result, id, outcome}}, thread),
    do: {:noreply, thread |> message(&CallFlow.result(&1, id, outcome)) |> settle()}

  def handle_cast({:fork, pid, outcome}, thread),
    do: {:noreply, thread |> message(&CallFlow.reported(&1, pid, outcome)) |> settle()}

  # Nobody could check the reason, so it isn't logged.
  def handle_cast(
        {:plugin, _pid, _plugin, {:retrying, {line, _number} = id, try, reason}},
        thread
      ) do
    thread = update(thread, &%{&1 | calls: Calls.retrying(&1.calls, id, try)})
    {:noreply, update(thread, &Runtime.announce(&1, line, {:retrying, id, reason}))}
  end

  # What concerns the plugins. None of it waits for a group, which may be waiting for the next
  # try of what broke.

  def handle_cast({:plugin, _pid, _plugin, {:crashed, crash}}, thread),
    do: {:noreply, update(thread, &Runtime.crashed(&1, crash))}

  def handle_cast({:plugin, _pid, _plugin, {:notice, notice}}, thread),
    do: {:noreply, update(thread, &Runtime.notify_once(&1, notice))}

  def handle_cast(:plugins_supervised, thread),
    do: {:noreply, coordinate(thread, &LinePlugins.supervised/1)}

  def handle_cast({:plugin, pid, plugin, news}, thread),
    do: {:noreply, heard(thread, LinePlugins.hear(thread.plugins, pid, plugin, news))}

  # From a fork of this line.
  def handle_cast({:share, fork}, thread),
    do: {:noreply, coordinate(thread, &LinePlugins.share(&1, fork))}

  def handle_cast({:shares, fork, plugins}, thread),
    do: {:noreply, coordinate(thread, &LinePlugins.shares(&1, fork, plugins))}

  # From the line this fork is from.
  def handle_cast({:shared, list, inherited}, thread),
    do: {:noreply, coordinate(thread, &LinePlugins.inherit(&1, list, inherited))}

  def handle_cast(:share_again, thread),
    do: {:noreply, coordinate(thread, &LinePlugins.share_again/1)}

  # From the task that has the plugins catch up. Some come too late.
  def handle_cast({Replay, _id, _news} = message, thread),
    do: {:noreply, arrived(thread, {:cast, message})}

  # Only the kernel casts to this, so that is a bug in it.
  def handle_cast(_unknown, thread), do: {:stop, {:bad_cast, __MODULE__}, thread}

  @impl GenServer
  # A while after the Tape has failed.
  def handle_info(:read_again, thread),
    do: {:noreply, settle(put_in(thread.runtime.down, :due))}

  def handle_info({ref, answer}, %{runtime: %{reading: {ref, about}}} = thread) do
    Process.demonitor(ref, [:flush])
    {:noreply, thread |> update(&Runtime.have_read(&1, about, answer)) |> settle()}
  end

  def handle_info({ref, answer}, %{runtime: %{news: %{reading: ref}}} = thread) do
    Process.demonitor(ref, [:flush])
    {:noreply, hear(thread, &Runtime.have_read_news(&1, answer))}
  end

  def handle_info(:read_news, thread), do: {:noreply, hear(thread, &Runtime.read_news/1)}

  def handle_info({:close_timeout, pid}, thread),
    do: {:noreply, thread |> update(&CallFlow.close_timeout(&1, pid)) |> settle()}

  def handle_info(:fork_timeout, thread),
    do: {:noreply, close(thread, {:error, :timeout})}

  # Otherwise it starts over once the Tape can be written.
  def handle_info(:resume_group, thread) do
    resume = &Runtime.if_current(&1, fn runtime -> Groups.resume(runtime) end)
    {:noreply, thread |> update(resume) |> settle()}
  end

  def handle_info(message, thread) do
    case LinePlugins.handle(thread.plugins, message) do
      :none -> {:noreply, asked(thread, message)}
      news -> {:noreply, heard(thread, news)}
    end
  end

  # What others have written is recorded as soon as nothing goes on that is computed without it.
  defp hear(thread, fun), do: thread |> update(fun) |> settle()

  # Goes on with what waited for the Tape or for a group.
  defp settle(thread),
    do: thread |> update(&Runtime.absorb/1) |> follow_tape() |> ready() |> catch_up()

  # Looks at which list of plugins the Tape has, once the state is what is there. Each step
  # may begin something, and the others then have to wait.
  defp follow_tape(thread) do
    steps = [&fail/1, &ask_to_rewind/1, &conclude/1, &drain/1, &carry_on/1]
    Enum.reduce(steps, thread, &if(still?(&2), do: &1.(&2), else: &2))
  end

  defp still?(%{runtime: runtime}), do: runtime.group == nil and Runtime.current?(runtime)

  # Has the Run fail for which a plugin was given up. What it was about when that began may
  # be over. Without one, nothing else would have the plugins of a fork asked again.
  defp fail(%{runtime: %{failing: {plugin, run}}} = thread) do
    thread = put_in(thread.runtime.failing, nil)

    cond do
      run == nil and thread.fork != nil -> close(thread, {:error, {:plugin_crashed, plugin}})
      run == nil or run != Runtime.run_of(thread.runtime) -> thread
      true -> update(thread, &Runtime.fail_run(&1, {:plugin_crashed, plugin}))
    end
  end

  defp fail(thread), do: thread

  # A fork changes no plugins, so there is nobody to ask.
  defp ask_to_rewind(
         %{fork: %{}, runtime: %{asking: {{{:call, _id}, _rewind} = from, _list}}} = thread
       ) do
    thread = put_in(thread.runtime.asking, nil)
    arrived(thread, {:info, {:rewind_ready, from}})
  end

  # The plugins that come back are got ready, one change at a time.
  defp ask_to_rewind(%{runtime: %{asking: {from, list}}} = thread) do
    thread = put_in(thread.runtime.asking, nil)
    coordinate(thread, &LinePlugins.change(&1, from, {:rewind, list}))
  end

  defp ask_to_rewind(thread), do: thread

  defp conclude(%{runtime: %{change: %{} = change, kernel: kernel}} = thread) do
    thread = put_in(thread.runtime.change, nil)

    if written?(change, kernel.session),
      do: adopt(thread, change),
      else: drop(thread, change)
  end

  # A fork that isn't opened yet has no list on the Tape.
  defp conclude(%{answered?: true, runtime: %{list: {data, base}, kernel: kernel}} = thread)
       when thread.fork == nil or kernel.forked_at != nil do
    case kernel.session.configured do
      on_tape when on_tape in [data, base] ->
        thread

      # One that was written after the list was read.
      _another ->
        thread = update(%{thread | answered?: false}, &%{&1 | starting?: true})
        coordinate(thread, &LinePlugins.outdated/1)
    end
  end

  defp conclude(thread), do: thread

  defp written?(%{from: {_from, %{} = rewind}}, session),
    do: Session.find_duplicate(session, rewind.proof) != nil

  defp written?(%{setup: setup}, session), do: session.configured == setup.data

  defp drop(thread, %{from: from, refused: reason}) do
    Runtime.reply(from, {:error, reason || :not_written})
    coordinate(thread, &LinePlugins.not_written(&1, from))
  end

  defp adopt(thread, %{from: from, setup: setup}) do
    setup = %{setup | base: setup.data}
    Runtime.reply(from, :ok)

    # The next change may be ready by then, and waits until the Tape is read.
    thread
    |> update(&%{Runtime.set_up(&1, setup) | crash: nil, outdated?: true})
    |> coordinate(&LinePlugins.written(&1, setup.data))
    |> hold()
    |> settle()
  end

  # Until new processes are up, nothing is proposed and no call starts.
  defp hold(thread),
    do: put_in(thread.runtime.holding?, LinePlugins.starting?(thread.plugins))

  # The processes of a plugin that is gone stay as long as one of its tools runs.
  defp drain(%{plugins: %{draining: []}} = thread), do: thread

  defp drain(thread),
    do: coordinate(thread, &LinePlugins.drain(&1, Calls.plugins(thread.runtime.calls)))

  # What a fork does of its own accord: open its line, take what it is told, and
  # report once it is done.
  defp carry_on(%{fork: %{}, reported: nil, runtime: %{starting?: false}} = thread) do
    %{runtime: %{kernel: %{forked_at: forked_at}} = runtime} = thread

    cond do
      runtime.kernel.reported != nil -> report(thread, runtime.kernel.reported)
      # Something is on its way.
      runtime.advancing? -> thread
      forked_at == nil -> open(thread)
      untold?(thread) -> tell(arm(thread))
      true -> end_if_done(arm(thread))
    end
  end

  defp carry_on(thread), do: thread

  defp open(%{closing: nil} = thread) do
    %{from: from} = thread.fork.args.()
    message(thread, &Runtime.open_line(&1, from))
  end

  defp open(thread), do: report(thread, thread.closing)

  defp tell(%{closing: nil, runtime: %{refused: nil}} = thread) do
    %{text: text} = thread.fork.args.()
    entry = Entry.input_received(told_id(thread), text)

    message(thread, &Runtime.take(&1, entry, fn result -> told(result) end))
  end

  # A plugin may have called something before the fork was told, which it ends first.
  defp tell(%{closing: nil} = thread),
    do: end_if_done(%{thread | closing: thread.runtime.refused})

  defp tell(thread), do: end_if_done(thread)

  defp told({:ok, runtime}), do: runtime

  # It can't be told, so there is nothing for it to do.
  defp told({{:rejected, reason}, runtime}),
    do: Runtime.advance(%{runtime | refused: {:error, {:rejected, reason}}})

  # The Tape failed, after which this is tried again, or a plugin was given up.
  defp told({{:error, _reason}, runtime}), do: runtime

  defp told_id(thread), do: {:shifu_fork, thread.runtime.line}

  # Whether it is a fork that doesn't have what it is told yet.
  defp untold?(%{fork: %{}, runtime: %{kernel: %{session: session}}} = thread),
    do: not told?(thread, session)

  defp untold?(_thread), do: false

  defp told?(thread, session), do: is_map_key(session.ids, {:input_received, told_id(thread)})

  # The time limit counts from when the line was opened, also after a restart.
  defp arm(%{deadline: nil} = thread) do
    case thread.fork.args.() do
      %{timeout: timeout} when is_integer(timeout) ->
        passed = DateTime.diff(Runtime.now(), thread.runtime.kernel.forked_at, :millisecond)
        timer = Process.send_after(self(), :fork_timeout, max(timeout - passed, 0))
        %{thread | deadline: timer}

      _no_limit ->
        thread
    end
  end

  defp arm(thread), do: thread

  defp end_if_done(thread) do
    %{runtime: %{kernel: %{session: session} = kernel, idle?: idle?}, closing: closing} = thread
    left = if closing, do: uncovered(session), else: []

    cond do
      left != [] ->
        stop_all(thread, left)

      session.run != nil or open?(session) or waiting?(thread) ->
        thread

      closing != nil ->
        write_report(thread, closing)

      # What it was told opened a Run, so there is one that ended last.
      idle? ->
        write_report(thread, conclusion(kernel.last_run, session.assigns))

      true ->
        thread
    end
  end

  # Whether something is still to be handled. Before a fork has its word, what the
  # application sends waits for that.
  defp waiting?(thread),
    do: Enum.any?(:queue.to_list(thread.put_off), &(not waits?(thread, &1)))

  # The last word is up to the Loop.
  defp conclusion({:completed, _reason}, assigns), do: {:ok, assigns[:conclusion]}
  defp conclusion({:cancelled, _reason}, _assigns), do: {:cancelled, nil}
  defp conclusion({:failed, reason}, _assigns), do: {:error, reason}

  # Whatever has come meanwhile is refused, so it reports before that has its turn. If it isn't
  # written, `carry_on/1` tries again once the Tape works.
  defp write_report(thread, {outcome, value}) do
    entry = Entry.fork_reported(thread.runtime.line, outcome, value)
    thread = message(thread, &elem(Runtime.force(&1, [entry]), 1))
    if still?(thread), do: report(thread, {outcome, value}), else: thread
  end

  defp report(thread, {kind, value} = outcome) do
    line = Runtime.line(thread.runtime)

    with supervisor when supervisor != nil <- Names.whereis({:session, line}) do
      report = {:fork, supervisor, {kind, value, []}}
      :ok = GenServer.cast(Names.via({:thread, thread.fork.parent}), report)
    end

    # It won't start a call, so it holds no processes of the line it is from.
    coordinate(%{thread | reported: outcome}, &LinePlugins.done/1)
  end

  defp close(%{reported: nil, closing: nil} = thread, outcome),
    do: %{thread | closing: outcome} |> cover() |> settle()

  defp close(thread, _outcome), do: thread

  # What goes on is stopped at once, also while nothing can be written.
  defp cover(thread) do
    case Runtime.session(thread.runtime) do
      nil -> thread
      session -> stop_all(thread, uncovered(session))
    end
  end

  defp open?(session), do: Enum.any?(session.calls, fn {_id, call} -> call.outcome == nil end)

  # What goes on that no stop covers yet. The foreground calls end with the Run.
  defp uncovered(%{run: run, calls: calls}) do
    background =
      for {id, %{mode: :background, outcome: nil, stopping: false}} <- calls, do: id

    if match?(%{stopping: false}, run), do: [:run | background], else: background
  end

  defp stop_all(thread, targets),
    do: Enum.reduce(targets, thread, &stop_now(&2, Entry.stop_requested(&1), nil))

  # A stop doesn't wait for a group.
  defp stop_now(thread, entry, ref),
    do: thread |> update(&Groups.stop(&1, entry, ref)) |> settle()

  # Whether something of a plugin broke, its supervisor has to say, see `asked/2`.
  defp heard(thread, {:lost, loss}), do: ask(thread, {:lost, loss})
  defp heard(thread, {:ok, plugins}), do: coordinate(thread, fn _before -> plugins end)

  # Has `Shifu.Kernel.LinePlugins` go on, and does what comes of it.
  defp coordinate(thread, fun) do
    {events, plugins} = thread.plugins |> fun.() |> LinePlugins.take_events()

    events
    |> Enum.reduce(%{thread | plugins: plugins}, &happened(&2, &1))
    |> ready()
    |> unhold()
  end

  defp happened(thread, {:setup, setup}) do
    thread = update(%{thread | answered?: true}, &Runtime.set_up(&1, setup))
    thread |> set_up() |> settle()
  end

  # A Session that never worked ends, and whoever waits for it hears why. A fork whose plugins
  # can't be had before it is opened ends with that.
  defp happened(%{fork: nil} = thread, {:not_set_up, reason}) do
    :ok = SessionSupervisor.give_up(Runtime.session_id(thread.runtime), thread.waiter, reason)
    %{thread | given_up?: true}
  end

  defp happened(thread, {:not_set_up, reason}), do: report(thread, {:error, reason})

  defp happened(%{fork: nil} = thread, {:give_up, reason}), do: give_up(thread, reason)

  defp happened(thread, {:give_up, reason}),
    do: report(thread, thread.reported || {:error, reason})

  defp happened(thread, {:storage_failed, reason}),
    do: update(thread, &Runtime.storage_failed(&1, reason))

  defp happened(thread, {:gone, plugin, pid}),
    do: message(thread, &CallFlow.plugin_gone(&1, pid, plugin))

  defp happened(thread, {:notice, notice}), do: update(thread, &Runtime.notify(&1, notice))

  defp happened(thread, {:refused, from, reason}) do
    Runtime.reply(from, {:error, reason})
    thread
  end

  defp happened(thread, {:change, from, setup}), do: arrived(thread, {:change, {from, setup}})

  defp happened(thread, :down),
    do: update(thread, &Groups.park(%{&1 | starting?: true}))

  # A change that waits for its turn goes, too, and one that is about to be written.
  defp happened(thread, :over_again) do
    {changes, others} =
      thread.put_off |> :queue.to_list() |> Enum.split_with(&match?({:change, _change}, &1))

    writing = if thread.runtime.change, do: [thread.runtime.change.from], else: []

    for from <- writing ++ for({:change, {from, _setup}} <- changes, do: from),
        do: Runtime.reply(from, {:error, :restarted})

    thread = %{thread | answered?: false, put_off: :queue.from_list(others)}
    update(thread, &Groups.park(%{&1 | starting?: true, change: nil}))
  end

  # Whoever waits for `init` doesn't wait for the Tape.
  defp set_up(%{fork: nil} = thread) do
    :ok = SessionSupervisor.set_up(thread.waiter)
    :ok = :atomics.put(thread.worked, 1, 1)
    %{thread | waiter: nil}
  end

  defp set_up(thread), do: thread

  # Whoever follows the Session hears of it before that ends. Once is enough, also if more
  # goes wrong while it does.
  defp give_up(%{given_up?: true} = thread, _reason), do: thread

  defp give_up(%{runtime: %{line: line} = runtime} = thread, reason) do
    session_id = Runtime.session_id(runtime)
    Logger.error("the shifu Session #{session_id} is given up: #{inspect(reason)}")
    _runtime = Runtime.announce(runtime, line, {:session_failed, reason})
    :ok = SessionSupervisor.give_up(session_id, thread.waiter, reason)
    %{thread | given_up?: true}
  end

  defp asked(thread, message) do
    case Closing.answer(thread.asked, message) do
      {:broke, label, asked} -> broke(%{thread | asked: asked}, label)
      {:closing, asked} -> %{thread | asked: asked}
      :none -> info(thread, message)
    end
  end

  # It may have been a follower.
  defp info(thread, {:DOWN, monitor, :process, pid, reason}) do
    thread = update(thread, &%{&1 | news: News.unsubscribe(&1.news, pid)})

    if Calls.find(thread.runtime.calls, pid),
      do: ask(thread, {:fork, pid, reason}),
      else: arrived(thread, {:info, {:DOWN, monitor, :process, pid, reason}})
  end

  defp info(thread, message), do: arrived(thread, {:info, message})

  defp ask(thread, label),
    do: %{thread | asked: Closing.ask(thread.asked, Runtime.line(thread.runtime), label)}

  defp broke(thread, {:lost, loss}), do: coordinate(thread, &LinePlugins.broke(&1, loss))

  defp broke(thread, {:fork, pid, reason}),
    do: thread |> message(&CallFlow.fork_gone(&1, pid, reason)) |> settle()

  # For the log, if this process breaks. The state holds the whole Session and the
  # options of the plugins. A message may be a result that no plugin has checked.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, thread} -> {:state, outline(thread.runtime)}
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

  defp arrived(%{runtime: runtime} = thread, message) do
    cond do
      runtime.down != nil and needs_plugins?(message) -> refuse(message, thread)
      not Runtime.current?(runtime) or waits?(thread, message) -> put_off(thread, message)
      runtime.starting? or runtime.group == nil -> thread |> handle(message) |> catch_up()
      true -> during_group(thread, message)
    end
  end

  defp during_group(thread, {:call, _request, _from} = message), do: put_off(thread, message)

  defp during_group(thread, {_kind, content} = message) do
    case Crash.private(fn -> Groups.news(thread.runtime, content) end) do
      {:ok, runtime} -> settle(%{thread | runtime: runtime})
      :none -> put_off(thread, message)
    end
  end

  # Nothing can be written, and nobody knows for how long.
  defp refuse({:call, _request, from}, thread) do
    Runtime.reply(from, {:error, :storage_down})
    thread
  end

  defp refuse({:change, {from, _setup}}, thread),
    do: drop(thread, %{from: from, refused: :storage_down})

  # While the Session isn't ready, what may ask a plugin. In a fork that has yet
  # to take what it is told, what the application sends.
  defp waits?(%{runtime: %{starting?: true}} = thread, message),
    do: needs_plugins?(message) or waits_for_word?(thread, message)

  defp waits?(thread, message), do: waits_for_word?(thread, message)

  defp waits_for_word?(thread, {:call, _request, _from}), do: untold?(thread)
  defp waits_for_word?(_thread, _message), do: false

  # What may end in asking a plugin.
  defp needs_plugins?({:call, _request, _from}), do: true
  defp needs_plugins?({:change, _change}), do: true
  defp needs_plugins?(_other), do: false

  defp put_off(thread, message), do: %{thread | put_off: :queue.in(message, thread.put_off)}

  # Until one of them has plugins asked, or the Tape read, again. While the Session isn't
  # ready, only what needs no plugin is taken up.
  defp catch_up(thread) do
    thread = update(thread, &Runtime.read_due/1)
    %{runtime: %{down: down, starting?: starting?, group: group} = runtime} = thread

    cond do
      down != nil -> refuse_waiting(thread)
      not Runtime.current?(runtime) -> thread
      starting? or (group == nil and untold?(thread)) -> take_any(thread)
      group == nil -> take_next(thread)
      true -> thread
    end
  end

  defp refuse_waiting(thread) do
    {refused, others} = Enum.split_with(:queue.to_list(thread.put_off), &needs_plugins?/1)
    Enum.reduce(refused, %{thread | put_off: :queue.from_list(others)}, &refuse/2)
  end

  defp take_next(thread) do
    case :queue.out(thread.put_off) do
      {{:value, message}, left} -> %{thread | put_off: left} |> handle(message) |> catch_up()
      {:empty, _nothing} -> thread
    end
  end

  # The first that doesn't have to wait.
  defp take_any(thread) do
    waiting = :queue.to_list(thread.put_off)

    case Enum.split_while(waiting, &waits?(thread, &1)) do
      {_all, []} ->
        thread

      {before, [message | later]} ->
        thread = %{thread | put_off: :queue.from_list(before ++ later)}
        thread |> handle(message) |> catch_up()
    end
  end

  # What came while the last entry of a fork was being written.
  defp handle(%{reported: reported, runtime: %{kernel: kernel}} = thread, {:call, request, from})
       when reported != nil or kernel.reported != nil do
    Runtime.reply(from, Runtime.fork_finished(thread.runtime, request))
    thread
  end

  defp handle(thread, {:change, {from, setup}}),
    do: thread |> message(&Runtime.change(&1, from, setup)) |> follow_tape()

  defp handle(thread, {:call, {:stop, entry}, from}), do: stop_now(thread, entry, from)

  # A fork that isn't done has a Run or a call open.
  defp handle(%{fork: %{}} = thread, {:call, {:rewind, entry}, from}) do
    reply =
      if Session.find_duplicate(thread.runtime.kernel.session, entry),
        do: :ok,
        else: {:error, :busy}

    Runtime.reply(from, reply)
    thread
  end

  defp handle(thread, {:call, {:rewind, entry}, from}),
    do: message(thread, &Runtime.look_back(&1, entry, from))

  defp handle(thread, {:call, request, from}) do
    message(thread, fn runtime -> request(request, runtime, &answer(&1, from)) end)
  end

  defp handle(thread, {:info, :try_again}), do: update(thread, &Runtime.advance/1)
  defp handle(thread, {:info, :wake}), do: message(thread, &Runtime.advance/1)

  # Nothing comes after what a fork has concluded with.
  defp handle(%{runtime: %{kernel: %{reported: reported}}} = thread, {:info, :advance})
       when reported != nil,
       do: follow_tape(put_in(thread.runtime.advancing?, false))

  defp handle(thread, {:info, :advance}),
    do: thread |> update(&step(Runtime.snapshot(%{&1 | advancing?: false}))) |> follow_tape()

  defp handle(thread, {:info, {:rewind_ready, from}}),
    do: thread |> message(&Runtime.change(&1, from, :kept)) |> follow_tape()

  defp handle(thread, {:info, {:rewind_failed, id, reason}}),
    do: message(thread, &ModelRewind.failed(&1, id, reason))

  # From a group that was ended, or an adapter that ran into a timeout and got its
  # answer after that.
  defp handle(thread, _late), do: thread

  defp answer({reply, runtime}, from) do
    Runtime.reply(from, reply)
    runtime
  end

  defp request({:take, entry}, runtime, then), do: Runtime.take(runtime, entry, then)

  defp request({:start, entry}, runtime, then), do: CallFlow.request(runtime, entry, then)

  defp request({:background, call_id, meta}, runtime, then),
    do: CallFlow.background(runtime, call_id, meta, then)

  # Gets ready if nothing is missing.
  defp ready(%{runtime: %{starting?: true} = runtime, answered?: true} = thread) do
    if Runtime.current?(runtime) and not LinePlugins.starting?(thread.plugins) do
      thread
      |> update(&(%{&1 | starting?: false} |> Groups.resume() |> Runtime.advance()))
      |> catch_up()
    else
      thread
    end
  end

  defp ready(thread), do: thread

  defp unhold(%{runtime: %{holding?: true}} = thread) do
    thread = hold(thread)
    if thread.runtime.holding?, do: thread, else: update(thread, &Runtime.advance/1)
  end

  defp unhold(thread), do: thread

  # What to do next. Calls come first: one that ends may be what a plugin waits
  # for.

  # What is stopped ends without the plugins, so also before they are ready.
  defp step(%{starting?: starting?, holding?: holding?} = runtime) when starting? or holding? do
    runtime
    |> stop_waiting()
    |> CallFlow.end_stopped()
    |> Runtime.if_current(fn runtime ->
      if not runtime.advancing? and Plugin.stopping?(runtime.kernel.session),
        do: Runtime.finish_run(runtime),
        else: runtime
    end)
  end

  defp step(runtime), do: runtime |> stop_waiting() |> CallFlow.work(&decide/1)

  # If something was written, an :advance is on its way.
  defp decide(runtime) do
    cond do
      runtime.advancing? or not Runtime.current?(runtime) -> runtime
      Plugin.stopping?(runtime.kernel.session) -> Runtime.finish_run(runtime)
      true -> ask_plugins(runtime)
    end
  end

  # None of them would get another answer than the one that was given up.
  defp ask_plugins(%{gave_up?: true} = runtime), do: Runtime.at_rest(runtime)

  defp ask_plugins(%{steps: max, max_proposals: max} = runtime) do
    notice = {:too_many_steps, max}
    runtime = %{runtime | idle: %{Runtime.idle() | wait: notice}}
    runtime |> Runtime.notify(notice) |> Runtime.at_rest()
  end

  defp ask_plugins(runtime) do
    # Without a Run nothing is written unless a plugin proposes it.
    asked = if runtime.kernel.session.run, do: [:propose, :apply_entry], else: [:propose]

    Groups.run(%{runtime | idle: Runtime.idle()}, asked, &Group.next/1, fn
      {:write, draft, runtime} ->
        %{runtime | steps: runtime.steps + 1} |> Runtime.write(draft) |> elem(1)

      {{:fail, reason}, _draft, runtime} ->
        Runtime.fail_run(runtime, reason)

      {{:idle, idle}, _draft, runtime} ->
        wait(Runtime.at_rest(%{runtime | idle: idle}), idle.after)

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
  defp message(thread, fun), do: update(thread, &fun.(%{&1 | steps: 0, gave_up?: false}))

  defp update(thread, fun),
    do: %{thread | runtime: Crash.private(fn -> fun.(thread.runtime) end)}
end
