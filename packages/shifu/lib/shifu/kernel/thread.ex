defmodule Shifu.Kernel.Thread do
  @moduledoc """
  The process that holds one line of a Session, and decides what happens on it.

  It takes one message at a time, and never waits for a plugin. What asks plugins is a
  `Shifu.Kernel.Job`, which another process does: that of the open Run,
  `Shifu.Kernel.Run`, or a task. This one takes the next message meanwhile, and gets the
  group that came of the job. There is one job at a time, see `Shifu.Kernel.Groups`.

  What the application sends waits for its turn, and the sender gets an answer once its group
  is written. What to do next is decided from the state alone, once nobody waits any more:
  start the calls that were requested, write how others have ended, end the Run, or ask the
  plugins. This process looks at that with an `:advance` that it sends to itself. It lines up
  behind everything that has already arrived, so a stop that is waiting takes effect before
  the next call starts.

  A stop, another time limit and a question for the status don't wait for a job. A stop has
  the one that goes on come to nothing, and it is started again if it is still due.

  Plugins have to say what they bring, and their processes have to be there, before
  any of them is asked and a call starts. Until then jobs wait. Each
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
  `:fork_reported`, and keeps its processes. The line that opened it reads that on the Tape,
  like everything else of other lines. A fork that gets more to do goes on and reports again.
  Asked to stop, it stops what it has open and reports then. Asked to end for good, it has its
  own forks closed after that, writes `:fork_closed`, and takes nothing more. What the line
  above does about its forks is decided in `Shifu.Kernel.ForkFlow`.

  ## The other lines, and the application

  Applications send what is for a line to its process. The one of the main line answers
  for a line that has none, holds the subscribers, and has the whole Session end if its
  plugins can't be had or the storage doesn't work for a minute.

  A line hears of the others from its neighbours in the tree, see `Shifu.Kernel.News`. The
  processes of lines only cast to each other, so none ever waits for another one.

  ## The Tape

  This process writes its line by itself and waits for that, so it is up to the adapter
  how long a stop and a question for the status may take, see `Shifu.Tape`. A task reads,
  and no job starts until it has.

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
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.ForkFlow
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.Job
  alias Shifu.Kernel.LineForks
  alias Shifu.Kernel.LinePlugins
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.News
  alias Shifu.Kernel.Queue
  alias Shifu.Kernel.Replay
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.SessionSupervisor
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Status
  alias Shifu.Kernel.Storage
  alias Shifu.Kernel.Waiter
  alias Shifu.Plugin
  alias Shifu.Session

  typed_structor do
    @typedoc """
      * `answered?` - plugins have said what they bring, and don't have to start over
      * `plugins` - what this process knows of them
      * `asked` - the questions about what is gone that aren't answered yet
      * `fork` - the line that a fork is from and the arguments of the call that opens it
      * `word` - what a fork reports next instead of its conclusion, once it has stopped
      * `told?` - this fork was told what it is opened for, and hasn't reported on that yet
      * `unwanted` - the calls it is at work for that were stopped, while others still wait
      * `close` - why a fork is to end for good
      * `deadline` - the timer of its time limit, and since when that counts
      * `routed` - requests about lines below this one that came before the Tape was read
      * `look?` - something may be due, so plugins are asked what to do next once nothing else
        is
      * `waiter` - who waits until the plugins of the main line have said what they bring
      * `worked` - whether they have at least once, which the next process has to know, too
      * `given_up?` - this process has the Session end
    """

    field :runtime, Runtime.t(), enforce: true
    field :answered?, boolean(), default: false
    field :plugins, LinePlugins.t(), enforce: true
    field :asked, Closing.t(), enforce: true
    field :fork, %{parent: Names.line(), args: (-> map() | nil), first: LineForks.first()}
    field :word, outcome()
    field :told?, boolean(), default: false
    field :unwanted, [Entry.call_id()], default: []
    field :close, :closed | :rewound
    field :deadline, {reference(), DateTime.t()}
    field :routed, [{Entry.line(), term(), GenServer.from()}], default: []
    field :look?, boolean(), default: false
    field :waiter, pid()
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
    * `:max_run_restarts` - how often in a row a Run may be cut off by a crash
    * `:plugin_restart_delay` - milliseconds before each restart of a plugin
    * `:leftover_timeout` - milliseconds that what a killed process has left may take to end
    * `:hibernate_after` - milliseconds without a message

  For the main line also

    * `:given` - a function that returns the plugins the application has given, see
      `Shifu.Kernel.PluginList.given/1`
    * `:waiter` - a `Shifu.Kernel.Waiter` that is told how asking the plugins went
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
    # To write that it is closed, see `terminate/2`.
    Process.flag(:trap_exit, true)
    session_id = Keyword.fetch!(opts, :id)
    # Until it is known which there are.
    {:ok, config} = Config.new([])

    name = opts[:line]
    state = State.new(config, session_id, %{})

    fork_opts =
      Keyword.take(opts, [
        :tape,
        :snapshot_every,
        :max_proposals,
        :max_run_restarts,
        :plugin_restart_delay,
        :leftover_timeout,
        :hibernate_after
      ])

    runtime = %Runtime{
      line: name,
      initial: put_in(state.session.line, name),
      tape: Keyword.fetch!(opts, :tape),
      news: News.new(Keyword.fetch!(opts, :tape)),
      calls: %Calls{session_id: session_id, line: name, config: config},
      forks: %LineForks{session_id: session_id, line: name, opts: fork_opts},
      snapshot_every: Keyword.fetch!(opts, :snapshot_every),
      max_proposals: Keyword.fetch!(opts, :max_proposals),
      max_run_restarts: Keyword.fetch!(opts, :max_run_restarts),
      idle?: opts[:fork] == nil and not worked?(opts[:worked])
    }

    thread = %__MODULE__{
      fork: opts[:fork],
      runtime: runtime,
      plugins: LinePlugins.new(opts, worked?(opts[:worked])),
      asked: Closing.new(),
      waiter: opts[:waiter],
      worked: opts[:worked]
    }

    {:ok, thread, {:continue, :first}}
  end

  # What this fork was started for comes before what anybody sends to it from then on. Another
  # process after this one doesn't do that again.
  @impl GenServer
  def handle_continue(:first, %{fork: %{first: {once, requests}}} = thread) do
    requests = if :atomics.exchange(once, 1, 1) == 0, do: requests, else: []
    {:noreply, Enum.reduce(requests, thread, &take/2)}
  end

  def handle_continue(:first, thread), do: {:noreply, thread}

  defp take({request, from}, thread) do
    case handle_call(request, from, thread) do
      {:noreply, thread} ->
        thread

      {:reply, reply, thread} ->
        :ok = Runtime.reply(from, reply)
        thread
    end
  end

  # Of a fork nobody has to know here: it is on the Tape if it has worked.
  defp worked?(nil), do: false
  defp worked?(worked), do: :atomics.get(worked, 1) == 1

  # From outside.

  @impl GenServer
  def handle_call(:status, _from, thread) do
    status =
      cond do
        closed?(thread) -> {:rejected, :fork_closed}
        untold?(thread) -> Status.starting(LinePlugins.states(thread.plugins))
        true -> Status.of(thread.runtime, LinePlugins.states(thread.plugins))
      end

    {:reply, status, thread}
  end

  # A call and not a cast, so that a tool goes no faster than this process.
  def handle_call({:output, call_id, try, piece}, _from, thread) do
    %{runtime: %{line: line, calls: calls} = runtime} = thread

    if Calls.shown?(calls, call_id, try),
      do: Runtime.announce(runtime, line, {:output, call_id, piece})

    {:reply, :ok, thread}
  end

  # What only the main line is asked, but for what is passed on to a line below.

  def handle_call(:forks, _from, thread),
    do: {:reply, Runtime.open_forks(thread.runtime), thread}

  # That a line has no process, nobody knows before the Tape was read.
  def handle_call({:on, line, request}, from, %{fork: %{}, runtime: %{kernel: nil}} = thread),
    do: {:noreply, update_in(thread.routed, &[{line, request, from} | &1])}

  def handle_call({:on, line, request}, from, thread),
    do: {:noreply, update(thread, &ForkFlow.pass_on(&1, line, request, from))}

  def handle_call({:close_fork, _fork}, _from, %{runtime: %{down: down}} = thread)
      when down != nil,
      do: {:reply, {:error, :storage_down}, thread}

  def handle_call({:close_fork, _fork} = request, from, %{runtime: %{kernel: nil}} = thread)
      when thread.fork != nil,
      do: {:noreply, update_in(thread.routed, &[{thread.runtime.line, request, from} | &1])}

  def handle_call({:close_fork, fork}, from, thread),
    do: {:noreply, thread |> message(&ForkFlow.close_fork(&1, fork, from)) |> settle()}

  # Of any line. That takes the whole Tape, so somebody else goes through it.
  def handle_call({:call_state, id}, from, %{runtime: %{tape: tape, initial: initial}} = thread) do
    fun = fn -> GenServer.reply(from, Storage.call_state(tape, initial, id)) end
    # Monitored from the start, or one that has answered by then could look like a broken one.
    {_pid, monitor} = :proc_lib.spawn_opt(fn -> Crash.private(fun) end, [:monitor])
    {:noreply, update(thread, &Runtime.pass_on(&1, monitor, from))}
  end

  # With `:now` it wants of the lines that aren't in `seen` only what comes from now on.
  def handle_call({:subscribe, pid, seen, others}, from, thread),
    do: {:noreply, hear(thread, &Runtime.subscribe(&1, pid, seen, others, from))}

  # A stop before there is anything to stop waits, or it would be what opens the line.
  def handle_call({:stop, entry} = request, from, %{fork: %{}} = thread) do
    if thread.runtime.kernel == nil or untold?(thread),
      do: {:noreply, asked_for(thread, {:request, request}, from)},
      else: {:noreply, stop_now(thread, entry, from)}
  end

  def handle_call({:stop, entry}, from, thread),
    do: {:noreply, stop_now(thread, entry, from)}

  def handle_call({:set_timeout, id, timeout}, _from, thread),
    do: {:reply, CallFlow.set_timeout(thread.runtime, id, timeout), thread}

  # That is what a job may wait for.
  def handle_call(:ask_again, _from, thread),
    do: {:reply, :ok, message(thread, &(&1 |> Groups.retry_now() |> Runtime.advance()))}

  # The plugins are asked while this goes on.
  def handle_call({:configure, change}, from, thread),
    do: {:noreply, coordinate(thread, &LinePlugins.change(&1, from, change))}

  def handle_call({:push, entry}, from, thread) do
    thread = message(thread, &Runtime.push(&1, entry, from))
    # An open Run has nothing to do with it.
    due? = match?(%{kernel: %{session: %{run: nil}}}, thread.runtime)
    {:noreply, settle(%{thread | look?: thread.look? or due?})}
  end

  def handle_call({:rewind, entry}, from, thread),
    do: {:noreply, asked_for(thread, {:look_back, entry}, from)}

  def handle_call(request, from, thread),
    do: {:noreply, asked_for(thread, {:request, request}, from)}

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

  # From the line that opened this fork. What it is told before it has read the Tape it is told
  # again after that.
  def handle_cast({about, _what}, %{runtime: %{kernel: nil}} = thread)
      when about in [:stop_work, :close],
      do: {:noreply, thread}

  def handle_cast({:work, _id, _text}, %{runtime: %{kernel: nil}} = thread),
    do: {:noreply, thread}

  def handle_cast({:work, id, text}, thread) do
    if closed?(thread),
      do: {:noreply, thread},
      else: {:noreply, thread |> message(&Runtime.work(&1, id, text)) |> settle()}
  end

  def handle_cast({:stop_work, id}, thread), do: {:noreply, stop_work(thread, id)}

  def handle_cast({:close, reason}, thread),
    do: {:noreply, %{thread | close: reason} |> cover() |> settle()}

  # From a fork of this line.
  def handle_cast({:fork_ready, fork}, thread),
    do: {:noreply, thread |> update(&ForkFlow.ready(&1, fork)) |> settle()}

  def handle_cast({:fork_refused, id, outcome}, thread),
    do: {:noreply, thread |> message(&ForkFlow.refused(&1, id, outcome)) |> settle()}

  def handle_cast({:fork_failed, fork, reason}, thread),
    do: {:noreply, thread |> message(&ForkFlow.failed(&1, fork, reason)) |> settle()}

  # How calls have ended. That is noted at once, whatever goes on.

  def handle_cast({:plugin, _pid, _plugin, {:result, id, outcome}}, thread) do
    thread = message(thread, &CallFlow.result(&1, id, outcome))
    {:noreply, thread |> end_beside(id, outcome) |> settle()}
  end

  # Nobody could check the reason, so it isn't logged.
  def handle_cast(
        {:plugin, _pid, _plugin, {:retrying, {line, _number} = id, try, reason}},
        thread
      ) do
    thread = update(thread, &%{&1 | calls: Calls.retrying(&1.calls, id, try)})
    thread = update(thread, &Runtime.announce(&1, line, {:retrying, id, reason}))
    {:noreply, end_inner(thread, id)}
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
  def handle_cast({Replay, _id, _news} = message, thread), do: {:noreply, news(thread, message)}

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

  def handle_info({:fork_timeout, fork, what}, thread),
    do: {:noreply, thread |> update(&ForkFlow.timeout(&1, fork, what)) |> settle()}

  # The time limit of this fork.
  def handle_info({:time_limit, since}, %{deadline: {_timer, since}} = thread),
    do: {:noreply, stop_all_work(thread, {:error, :timeout})}

  def handle_info({:time_limit, _before}, thread), do: {:noreply, thread}

  def handle_info(:advance, thread), do: {:noreply, step(thread)}
  def handle_info(:try_again, thread), do: {:noreply, update(thread, &Runtime.advance/1)}
  def handle_info(:wake, thread), do: {:noreply, message(thread, &Runtime.advance/1)}

  def handle_info({:rewind_failed, id, reason}, thread),
    do: {:noreply, message(thread, &ModelRewind.failed(&1, id, reason))}

  # Of a task that reads something. Whatever it broke on, this process has no answer to it.
  def handle_info({:EXIT, _pid, :normal}, thread), do: {:noreply, thread}
  def handle_info({:EXIT, _pid, reason}, thread), do: {:stop, reason, thread}

  # Whoever still waits for an answer of a line below, or of a process that reads, gets none.
  # That line may have shared plugins as well, which has a monitor of its own. A process that
  # ends as usual has answered, and a second answer would stay in the mailbox of who asked.
  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{runtime: %{passed_on: passed_on}} = thread
      )
      when is_map_key(passed_on, monitor) do
    {from, passed_on} = Map.pop!(passed_on, monitor)
    answer = {:error, {:no_reply, Crash.without_args(reason)}}
    if reason != :normal, do: :ok = Runtime.reply(from, answer)
    {:noreply, put_in(thread.runtime.passed_on, passed_on)}
  end

  def handle_info(message, thread) do
    case LinePlugins.handle(thread.plugins, message) do
      :none -> {:noreply, asked(thread, message)}
      news -> {:noreply, heard(thread, news)}
    end
  end

  defp asked_for(thread, about, from),
    do: thread |> message(&Runtime.queue(&1, %Job{about: about, from: from})) |> settle()

  # What others have written is recorded as soon as nothing goes on that is computed without it.
  defp hear(thread, fun), do: thread |> update(fun) |> settle()

  # Goes on with what waited for the Tape or for a job.
  defp settle(thread) do
    thread
    |> update(&Runtime.absorb/1)
    |> follow_tape()
    |> ready()
    |> update(&Runtime.read_due/1)
    |> restart_run()
    |> refuse_waiting()
    |> end_stopped()
    |> pick()
    |> done_since(thread)
  end

  # A fork that has found nothing left to do reports.
  defp done_since(%{fork: %{}} = thread, before),
    do: if(done?(thread) and not done?(before), do: settle(thread), else: thread)

  defp done_since(thread, _before), do: thread

  defp done?(%{look?: look?, runtime: %{idle?: idle?}}), do: idle? and not look?

  # Looks at which list of plugins the Tape has, once the state is what is there. Each step
  # may begin something, and the others then have to wait.
  defp follow_tape(thread) do
    steps = [
      &route/1,
      &fail/1,
      &end_left/1,
      &ask_to_rewind/1,
      &conclude/1,
      &drain/1,
      &see_to_forks/1,
      &carry_on/1
    ]

    Enum.reduce(steps, thread, &if(still?(&2), do: &1.(&2), else: &2))
  end

  defp still?(%{runtime: %{group: nil, run: run} = runtime})
       when run == nil or elem(run, 0) != :broken,
       do: Runtime.current?(runtime)

  defp still?(_thread), do: false

  defp route(%{routed: []} = thread), do: thread

  defp route(%{routed: routed} = thread) do
    for {line, request, from} <- Enum.reverse(routed), reduce: %{thread | routed: []} do
      thread -> update(thread, &routed(&1, line, request, from))
    end
  end

  defp routed(%{line: line} = runtime, line, {:close_fork, fork}, from),
    do: ForkFlow.close_fork(runtime, fork, from)

  defp routed(runtime, line, request, from), do: ForkFlow.pass_on(runtime, line, request, from)

  defp see_to_forks(%{runtime: %{starting?: true}} = thread), do: thread
  defp see_to_forks(thread), do: update(thread, &ForkFlow.see_to/1)

  defp end_left(thread), do: stop_all(thread, ModelRewind.left(thread.runtime))

  # Nothing else goes on until the Run does.
  defp restart_run(%{runtime: %{group: nil, run: {:broken, _pid}}} = thread),
    do: update(thread, &Runtime.if_current(&1, fn runtime -> CallFlow.restart(runtime) end))

  defp restart_run(thread), do: thread

  # Has the Run fail for which a plugin was given up. What it was about when that began may
  # be over. Without one, nothing else would have the plugins of a fork asked again.
  defp fail(%{runtime: %{failing: {plugin, run}}} = thread) do
    thread = put_in(thread.runtime.failing, nil)

    cond do
      run == nil and at_work?(thread) ->
        stop_all_work(thread, {:error, {:plugin_crashed, plugin}})

      run == nil or run != Runtime.run_of(thread.runtime) ->
        thread

      true ->
        update(thread, &Runtime.fail_run(&1, {:plugin_crashed, plugin}))
    end
  end

  defp fail(thread), do: thread

  # The model of a fork changes no plugins, so there is nobody to ask.
  defp ask_to_rewind(
         %{fork: %{}, runtime: %{asking: {{{:call, _id}, _rewind} = from, _list}}} = thread
       ) do
    go_back(put_in(thread.runtime.asking, nil), from, :kept)
  end

  # The plugins that come back are got ready, one change at a time.
  defp ask_to_rewind(%{runtime: %{asking: {from, list}}} = thread) do
    thread = put_in(thread.runtime.asking, nil)
    coordinate(thread, &LinePlugins.change(&1, from, {:rewind, list}))
  end

  defp ask_to_rewind(thread), do: thread

  defp go_back(thread, {{:call, id}, rewind} = from, setup) do
    job = %Job{about: {:go_back, id, rewind, setup}, from: from}
    thread |> message(&Runtime.queue(&1, job)) |> settle()
  end

  defp conclude(%{runtime: %{change: %{} = change, kernel: kernel}} = thread) do
    thread = put_in(thread.runtime.change, nil)

    if written?(change, kernel.session),
      do: adopt(thread, change),
      else: drop(thread, change)
  end

  # A fork that isn't opened yet has no list on the Tape.
  defp conclude(%{answered?: true, runtime: %{list: {data, base}, kernel: kernel}} = thread) do
    cond do
      thread.fork != nil and unopened?(thread) ->
        thread

      kernel.session.configured in [data, base] ->
        thread

      # One that was written after the list was read.
      true ->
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

  # What a fork does of its own accord: open its line, have what it is told wait for its
  # first Run, and report once it is done. All else goes as on the main line.
  defp carry_on(%{fork: %{}, given_up?: false, runtime: %{starting?: false}} = thread) do
    %{runtime: runtime, word: word, close: close} = thread = forget_told(thread)

    cond do
      closed?(thread) -> refuse_all(thread)
      # Something is on its way.
      runtime.advancing? -> thread
      unopened?(thread) -> open(thread)
      word != nil or close != nil -> wind_down(thread)
      untold?(thread) -> tell(arm(thread))
      at_work?(thread) -> report_if_done(arm(thread))
      true -> rest(disarm(thread))
    end
  end

  defp carry_on(thread), do: thread

  defp how(%{runtime: %{kernel: %{lines: lines}, line: line}}), do: Lines.how(lines, line)

  # Whether the call that opens it is on the Tape is up to when that was read.
  defp unopened?(thread), do: how(thread) in [nil, :requested]

  defp closed?(%{runtime: %{kernel: nil}}), do: false
  defp closed?(thread), do: how(thread) == :closed

  defp asked(%{runtime: %{kernel: %{lines: lines}, line: line}}), do: Lines.asked(lines, line)

  # Whether this is a fork that has yet to report.
  defp at_work?(%{fork: nil}), do: false
  defp at_work?(thread), do: how(thread) == :running

  defp open(%{word: nil, close: nil} = thread) do
    %{from: from} = thread.fork.args.()
    begin(thread, %Job{about: {:open, from}})
  end

  # Nothing of it is on the Tape, and never will be.
  defp open(thread) do
    opening = Lines.opening(thread.runtime.line)
    refused = {:fork_refused, opening, thread.word || {:cancelled, nil}}
    update(%{thread | given_up?: true}, &Runtime.tell_parent(&1, refused))
  end

  defp tell(%{runtime: %{refused: nil}} = thread) do
    case thread.fork.args.() do
      %{text: text} ->
        told = Entry.input_received(told_id(thread), text, source: "parent")
        thread = update(thread, &%{&1 | queue: Queue.first(&1.queue, told)})
        %{thread | look?: true, told?: true}

      # The call that opened it has ended, so nobody wants that any more.
      nil ->
        wind_down(%{thread | word: {:cancelled, nil}})
    end
  end

  defp tell(thread),
    do: wind_down(%{put_in(thread.runtime.refused, nil) | word: thread.runtime.refused})

  # If it was stopped before its first Run began, it has reported and nobody wants that any more.
  defp forget_told(%{told?: true} = thread) do
    if Lines.opening(thread.runtime.line) in asked(thread) do
      thread
    else
      told = Entry.input_received(told_id(thread), nil)
      update(%{thread | told?: false}, &%{&1 | queue: Queue.drop(&1.queue, told)})
    end
  end

  defp forget_told(thread), do: thread

  defp told_id(thread), do: {:shifu_fork, Lines.opening(thread.runtime.line)}

  # Whether it is a fork that doesn't have what it is told first yet.
  defp untold?(%{fork: %{}, runtime: %{kernel: %{session: session}, line: line}} = thread) do
    (unopened?(thread) or Lines.opening(line) in asked(thread)) and
      not is_map_key(session.ids, {:input_received, told_id(thread)})
  end

  defp untold?(_thread), do: false

  # The time limit counts from when the line was opened, or from what it was given to do since,
  # also after a restart.
  defp arm(%{deadline: nil} = thread) do
    %{runtime: %{kernel: %{lines: lines, work_since: since}, line: line}} = thread

    case Lines.limit(lines, line) do
      limit when limit != nil and since != nil ->
        passed = DateTime.diff(Runtime.now(), since, :millisecond)
        timer = Process.send_after(self(), {:time_limit, since}, max(limit - passed, 0))
        %{thread | deadline: {timer, since}}

      _no_limit ->
        thread
    end
  end

  defp arm(thread), do: thread

  defp disarm(%{deadline: nil} = thread), do: thread

  defp disarm(%{deadline: {timer, _since}} = thread) do
    Process.cancel_timer(timer)
    %{thread | deadline: nil}
  end

  defp report_if_done(thread) do
    %{runtime: %{kernel: %{session: session} = kernel}} = thread

    # What it was told opened a Run, so there is one that ended last.
    if not open?(thread) and not waiting?(thread) and done?(thread),
      do: write_last(thread, [report(thread, conclusion(kernel, session.assigns))]),
      else: thread
  end

  # What the line that opened it has stopped, or its time limit, or what nobody wants any more.
  defp wind_down(%{close: close} = thread) do
    left = uncovered(thread.runtime.kernel.session)
    last_words = last_words(thread)

    cond do
      left != [] -> stop_all(thread, left)
      open?(thread) -> stop_forks(thread)
      close != nil and own_forks?(thread) -> update(thread, &ForkFlow.close_all(&1, close))
      last_words == [] -> settle(%{thread | word: nil})
      true -> write_last(thread, last_words)
    end
  end

  defp last_words(%{word: word, close: close} = thread) do
    reports =
      if how(thread) == :running, do: [report(thread, word || {:cancelled, nil})], else: []

    if close, do: Enum.concat(reports, [Entry.fork_closed(close)]), else: reports
  end

  # Those that no call waits for. The others were stopped with their calls.
  defp stop_forks(%{runtime: %{kernel: %{lines: lines}}} = thread) do
    update(thread, fn runtime ->
      for fork <- LineForks.lines(runtime.forks),
          Lines.how(lines, fork) == :running or Lines.running?(lines, fork),
          reduce: runtime,
          do: (runtime -> %{runtime | forks: LineForks.stop_work(runtime.forks, fork, :all)})
    end)
  end

  # Whether it has forks that aren't closed.
  defp own_forks?(%{runtime: %{kernel: %{lines: lines}, line: line}}),
    do: Lines.open_forks(lines, line) != []

  # Whether something goes on. A fork of its own that is idle doesn't count.
  defp open?(%{runtime: %{kernel: %{session: session, lines: lines}, line: line}}),
    do: Session.open?(session) or Lines.running?(lines, line)

  # Whether something is still to be done that doesn't wait for the fork to have its word.
  defp waiting?(thread), do: next_asked(thread) != nil or Queue.count(thread.runtime.queue) > 0

  # The last word is up to the Loop. If only calls were run since, that is of an earlier report.
  defp conclusion(%{last_run: last_run, model?: model?}, assigns) do
    case last_run do
      {:completed, _reason} -> {:ok, if(model?, do: assigns[:conclusion])}
      {:cancelled, _reason} -> {:cancelled, nil}
      {:failed, reason} -> {:error, reason}
      {:crashed, _reason} -> {:error, :crashed}
    end
  end

  defp report(%{runtime: %{line: line, kernel: kernel}} = thread, {outcome, value}) do
    meta = %{lost: Enum.reverse(kernel.lost)}
    Entry.fork_reported(line, outcome, value, calls: asked(thread), meta: meta)
  end

  # What came meanwhile has its turn after that. If it isn't written, `carry_on/1` tries again
  # once the Tape works.
  defp write_last(thread, entries) do
    case Runtime.force(thread.runtime, entries) do
      {:ok, runtime} -> settle(disarm(%{thread | runtime: runtime, word: nil}))
      {_error, runtime} -> %{thread | runtime: runtime}
    end
  end

  # An idle fork holds nothing of the line it is from. Before it goes on it has to know what is
  # there by then.
  defp rest(thread) do
    busy? =
      Queue.count(thread.runtime.queue) > 0 or
        Enum.any?(:queue.to_list(thread.runtime.asked), &(elem(&1.about, 0) != :change))

    cond do
      busy? -> coordinate(thread, &LinePlugins.claim/1)
      done?(thread) -> coordinate(thread, &LinePlugins.release/1)
      true -> thread
    end
  end

  # Whatever came too late.
  defp refuse_all(%{runtime: %{asked: asked}} = thread) do
    thread = update(thread, &Runtime.refuse_pushed(%{&1 | asked: :queue.new()}))

    for %{about: about, from: from} <- :queue.to_list(asked) do
      request = if elem(about, 0) == :request, do: elem(about, 1), else: about
      :ok = Runtime.reply(from, ForkFlow.closed(thread.runtime, thread.runtime.line, request))
    end

    thread
  end

  # The line above has stopped a call that has this fork do something.
  defp stop_work(thread, :all), do: stop_all_work(thread, {:cancelled, nil})

  defp stop_work(%{runtime: %{line: line}} = thread, id) do
    asked = asked(thread)
    unwanted = Enum.filter([id | thread.unwanted], &(&1 in asked))

    cond do
      id == Lines.opening(line) and unopened?(thread) ->
        stop_all_work(thread, {:cancelled, nil})

      id not in asked ->
        not_at_work(thread, id)

      asked -- unwanted == [] ->
        stop_all_work(thread, {:cancelled, nil})

      # Another call waits for the same.
      true ->
        refuse_work(%{thread | unwanted: unwanted}, id)
    end
  end

  # It is at something else, or was told to stop before it heard of it.
  defp not_at_work(%{runtime: %{queue: queue}} = thread, id) do
    told = Entry.input_received({:shifu_fork, id}, nil)

    thread
    |> update(&Groups.drop(%{&1 | queue: Queue.drop(queue, told)}))
    |> refuse_work(id)
    |> settle()
  end

  defp refuse_work(thread, id),
    do: update(thread, &Runtime.tell_parent(&1, {:fork_refused, id, {:cancelled, nil}}))

  defp stop_all_work(%{word: nil} = thread, word),
    do: %{thread | word: word} |> cover() |> settle()

  defp stop_all_work(thread, _word), do: thread

  # What goes on is stopped at once, also while nothing can be written.
  defp cover(thread),
    do: stop_all(thread, uncovered(Runtime.session(thread.runtime)))

  # What goes on that no stop covers yet. The foreground calls end with the Run.
  defp uncovered(%{run: run, calls: calls}) do
    background =
      for {id, %{mode: :background, outcome: nil, stopping: false}} <- calls, do: id

    if match?(%{stopping: false}, run), do: [:run | background], else: background
  end

  defp stop_all(thread, targets),
    do: Enum.reduce(targets, thread, &stop_now(&2, Entry.stop_requested(&1), nil))

  # What a try that failed has asked for from inside. The next one asks again.
  defp end_inner(thread, id) do
    asked? = &match?({:request, {:call_now, %{data: %{source: {:call, ^id}}}}}, &1.about)
    group = thread.runtime.group

    thread =
      if match?(%{job: %Job{}}, group) and asked?.(group.job),
        do: update(thread, &Groups.drop/1),
        else: thread

    thread = update_in(thread.runtime.asked, &:queue.filter(fn job -> not asked?.(job) end, &1))
    session = Runtime.session(thread.runtime)
    stop_all(thread, Session.inside(session, id))
  end

  # The Run of a call broke. What the call has asked for would go on beside what it asks for once
  # it runs again. In the foreground that has ended with the Run as well.
  defp end_beside(thread, id, {:interrupted, _failures, []}) do
    session = Runtime.session(thread.runtime)
    waits? = match?(%{^id => %{status: :interrupted}}, thread.runtime.calls.open)
    beside? = &(not waits? or session.calls[&1].mode == :background)
    stop_all(thread, Enum.filter(Session.inside(session, id), beside?))
  end

  defp end_beside(thread, _id, _outcome), do: thread

  # A stop doesn't wait for a job.
  defp stop_now(thread, entry, ref),
    do: thread |> message(&(&1 |> Groups.drop() |> Runtime.stop(entry, ref))) |> settle()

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

  defp happened(thread, {:not_set_up, reason}), do: cant_go_on(thread, reason)

  defp happened(%{fork: nil} = thread, {:give_up, reason}), do: give_up(thread, reason)

  defp happened(thread, {:give_up, reason}), do: cant_go_on(thread, reason)

  defp happened(thread, {:storage_failed, reason}),
    do: update(thread, &Runtime.storage_failed(&1, reason))

  defp happened(thread, {:gone, plugin, pid}),
    do: message(thread, &CallFlow.plugin_gone(&1, pid, plugin))

  defp happened(thread, {:notice, notice}), do: update(thread, &Runtime.notify(&1, notice))

  defp happened(thread, {:refused, from, reason}) do
    Runtime.reply(from, {:error, reason})
    thread
  end

  defp happened(thread, {:change, {{:call, _id}, _rewind} = from, setup}),
    do: go_back(thread, from, setup)

  defp happened(thread, {:change, from, setup}),
    do: asked_for(thread, {:change, {setup, match?({_from, %{}}, from)}}, from)

  defp happened(thread, :down),
    do: update(thread, &Groups.drop(%{&1 | starting?: true}))

  # A change that waits for its turn goes, too, and one that is about to be written.
  defp happened(thread, :over_again) do
    runtime = Groups.drop(%{thread.runtime | starting?: true})

    {changes, others} =
      runtime.asked
      |> :queue.to_list()
      |> Enum.split_with(&(elem(&1.about, 0) in [:change, :go_back]))

    writing = if runtime.change, do: [runtime.change.from], else: []

    for from <- writing ++ Enum.map(changes, & &1.from),
        do: Runtime.reply(from, {:error, :restarted})

    runtime = %{runtime | change: nil, asked: :queue.from_list(others)}
    %{thread | answered?: false, runtime: runtime}
  end

  # The line that opened this fork ends it then.
  defp cant_go_on(%{runtime: %{line: line}} = thread, reason) do
    failed = {:fork_failed, line, reason}
    update(%{thread | given_up?: true}, &Runtime.tell_parent(&1, failed))
  end

  # Whoever waits for `init` doesn't wait for the Tape.
  defp set_up(%{fork: nil} = thread) do
    :ok = Waiter.tell(thread.waiter, :ok)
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

  defp info(
         %{runtime: %{run: {pid, monitor}}} = thread,
         {:DOWN, monitor, :process, pid, _reason}
       ),
       do: ask(thread, {:run, pid})

  defp info(
         %{runtime: %{background: {pid, monitor}}} = thread,
         {:DOWN, monitor, :process, pid, _reason}
       ),
       do: ask(thread, {:background, pid})

  # It may have been a follower.
  defp info(thread, {:DOWN, monitor, :process, pid, reason}) do
    thread = update(thread, &%{&1 | news: News.unsubscribe(&1.news, pid)})

    if LineForks.find(thread.runtime.forks, pid),
      do: ask(thread, {:fork, pid, reason}),
      else: news(thread, {:DOWN, monitor, :process, pid, reason})
  end

  defp info(thread, message), do: news(thread, message)

  defp ask(thread, label) do
    session = {:session, Runtime.line(thread.runtime)}
    %{thread | asked: Closing.ask(thread.asked, session, label)}
  end

  defp broke(thread, {:lost, loss}), do: coordinate(thread, &LinePlugins.broke(&1, loss))

  defp broke(thread, {:fork, pid, reason}),
    do: thread |> message(&ForkFlow.gone(&1, pid, reason)) |> settle()

  defp broke(thread, {:run, pid}),
    do: thread |> message(&Runtime.run_broke(&1, pid)) |> settle()

  defp broke(thread, {:background, pid}) do
    thread = message(thread, &Runtime.background_broke(&1, pid))

    if length(thread.runtime.background_crashes) > 5,
      do: happened(thread, {:give_up, :background_run_crashed}),
      else: settle(thread)
  end

  # This process is the last one of the line to end. If the Session closes, that is written, so
  # that nobody takes it for a crash. One that is given up isn't closed.
  @impl GenServer
  def terminate(:shutdown, %{given_up?: false} = thread) do
    _closed = Runtime.close(thread.runtime)
    :ok
  end

  def terminate(_reason, _thread), do: :ok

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

  # What is to be done

  # About the job that goes on, or a leftover: from one that was dropped, or an adapter that
  # ran into a timeout and got its answer after that.
  defp news(thread, message) do
    case Crash.private(fn -> Groups.news(thread.runtime, message) end) do
      :none -> thread
      news -> settle(heard_of_job(thread, news))
    end
  end

  # Nothing can be written, and nobody knows for how long. What has begun waits for that.
  defp refuse_waiting(%{runtime: %{down: nil}} = thread), do: thread

  defp refuse_waiting(%{runtime: %{asked: asked}} = thread) do
    {begun, others} = Enum.split_with(:queue.to_list(asked), & &1.begun?)
    thread = put_in(thread.runtime.asked, :queue.from_list(begun))
    Enum.reduce(others, thread, &refuse(&2, &1))
  end

  defp refuse(thread, %{about: {kind, _what}, from: from}) when kind in [:request, :look_back] do
    Runtime.reply(from, {:error, :storage_down})
    thread
  end

  defp refuse(thread, %{from: from}), do: drop(thread, %{from: from, refused: :storage_down})

  # Something has happened, or an `:advance` that was sent for it has come.
  defp step(thread), do: settle(%{update(thread, &stop_waiting/1) | look?: true})

  defp stop_waiting(runtime) do
    if runtime.wake, do: Process.cancel_timer(runtime.wake)
    %{runtime | wake: nil, advancing?: false}
  end

  # It ends without the plugins, so also before they are ready.
  defp end_stopped(thread),
    do: if(still?(thread), do: update(thread, &CallFlow.end_stopped/1), else: thread)

  # Starts the next job, if one can start.
  defp pick(thread) do
    job = if still?(thread), do: next_asked(thread)

    cond do
      job != nil -> begin(take_out(thread, job), job)
      still?(thread) and thread.look? and not thread.runtime.advancing? -> work(thread)
      true -> thread
    end
  end

  # What somebody waits for, but what has to wait itself.
  defp next_asked(%{runtime: %{starting?: true}}), do: nil

  defp next_asked(thread) do
    jobs = :queue.to_list(thread.runtime.asked)

    if thread.runtime.kernel == nil or untold?(thread),
      do: Enum.find(jobs, &(not waits_for_word?(&1))),
      else: List.first(jobs)
  end

  # In a fork that has yet to take what it is told, what the application sends.
  defp waits_for_word?(%{about: about}), do: elem(about, 0) in [:request, :look_back]

  defp take_out(thread, job),
    do: update_in(thread.runtime.asked, &:queue.delete(job, &1))

  # A stop that came before there was anything to stop.
  defp begin(thread, %{about: {:request, {:stop, entry}}, from: from}),
    do: stop_now(thread, entry, from)

  defp begin(thread, job) do
    case Crash.private(fn -> Groups.start(thread.runtime, job) end) do
      {:ok, runtime} -> %{thread | runtime: runtime}
      done -> settle(heard_of_job(thread, done))
    end
  end

  # What is due if nobody waits for anything. Calls come first: one that ends may be what a
  # plugin waits for.
  defp work(thread) do
    thread = update(thread, &(&1 |> snapshot() |> start_calls()))
    %{runtime: runtime} = thread

    cond do
      # Something was written.
      runtime.advancing? or not Runtime.current?(runtime) -> thread
      closed?(thread) -> at_rest(thread)
      not ready?(runtime) -> finish_stopped(thread)
      true -> next_result(thread)
    end
  end

  defp snapshot(runtime), do: Runtime.snapshot(runtime)

  defp start_calls(runtime),
    do: if(ready?(runtime), do: Runtime.if_current(runtime, &CallFlow.start/1), else: runtime)

  # Until the processes of plugins that were changed are up, nothing starts either.
  defp ready?(%{starting?: starting?, holding?: holding?}), do: not starting? and not holding?

  defp next_result(thread) do
    case CallFlow.next_result(thread.runtime) do
      {nil, runtime} -> finish_stopped(%{thread | runtime: runtime})
      {job, runtime} -> begin(%{thread | runtime: runtime}, job)
    end
  end

  defp finish_stopped(%{runtime: %{kernel: %{session: session}} = runtime} = thread) do
    cond do
      Plugin.stopping?(session) -> at_rest(update(thread, &Runtime.finish_run/1))
      # Nothing new begins before a fork that is stopped has said so.
      thread.word != nil or thread.close != nil -> at_rest(thread)
      ready?(runtime) -> next_pushed(thread)
      true -> at_rest(thread)
    end
  end

  # What was pushed comes first, and if no Run is open it opens one.
  defp next_pushed(thread) do
    case Runtime.next_pushed(thread.runtime) do
      {nil, runtime} -> look(%{thread | runtime: runtime})
      {job, runtime} -> begin(%{thread | runtime: runtime}, job)
    end
  end

  # The next one would most likely break as well, so that takes somebody who wants it.
  defp look(
         %{runtime: %{kernel: %{session: %{run: nil}, last_run: {:crashed, _reason}}}} = thread
       ),
       do: at_rest(update(thread, &Runtime.at_rest/1))

  # None of them would get another answer than the one that was given up.
  defp look(%{runtime: %{gave_up?: true}} = thread),
    do: at_rest(update(thread, &Runtime.at_rest/1))

  defp look(%{runtime: %{steps: max, max_proposals: max}} = thread) do
    notice = {:too_many_steps, max}

    at_rest(
      update(thread, fn runtime ->
        runtime = %{runtime | idle: %{Runtime.idle() | wait: notice}}
        runtime |> Runtime.notify(notice) |> Runtime.at_rest()
      end)
    )
  end

  # What happens while they are asked is looked at after that.
  defp look(thread),
    do: begin(at_rest(put_in(thread.runtime.idle, Runtime.idle())), %Job{about: :look})

  # Until something happens.
  defp at_rest(thread), do: %{thread | look?: false}

  defp heard_of_job(thread, {:ok, runtime}), do: %{thread | runtime: runtime}

  defp heard_of_job(thread, {:done, :replay, {:ok, draft}, runtime}),
    do: update(%{thread | runtime: runtime}, &Runtime.advance(Runtime.keep(&1, draft)))

  # Whatever was to be done next can't be.
  defp heard_of_job(thread, {:done, :replay, {{:crash, _crash} = crash, _none}, runtime}) do
    thread = %{thread | runtime: runtime}

    with nil <- next_asked(thread),
         {nil, runtime} <- CallFlow.next_result(runtime),
         {nil, _runtime} <- Runtime.next_pushed(runtime) do
      at_rest(thread)
    else
      {job, runtime} -> update(thread, fn _before -> came_of(runtime, job, {crash, nil}) end)
      job -> update(take_out(thread, job), &came_of(&1, job, {crash, nil}))
    end
  end

  defp heard_of_job(thread, {:done, %{about: :look}, {answer, draft}, runtime}) do
    thread = %{thread | runtime: runtime}

    case answer do
      :write ->
        update(thread, &(%{&1 | steps: &1.steps + 1} |> Runtime.write(draft) |> elem(1)))

      {:fail, reason} ->
        update(thread, &(&1 |> Runtime.tell(draft) |> Runtime.fail_run(reason)))

      {:idle, idle} ->
        rest = &Runtime.at_rest(%{Runtime.tell(&1, draft) | idle: idle, crash: nil})
        update(thread, &wait(rest.(&1), idle.after))

      {:crash, _crash} ->
        update(thread, &Runtime.tell(&1, draft))
    end
  end

  defp heard_of_job(thread, {:done, job, result, runtime}),
    do: update(thread, fn _before -> came_of(runtime, job, result) end)

  defp wait(runtime, nil), do: runtime
  defp wait(runtime, ms), do: %{runtime | wake: Process.send_after(self(), :wake, ms)}

  # What came of a job other than the look at what to do next.

  defp came_of(runtime, %{about: {:push, entry, _kind}}, {answer, draft}) do
    {reply, runtime} =
      if answer == :ok,
        do: Runtime.write(runtime, draft),
        else: {Job.refusal(nil, answer), runtime}

    runtime |> Runtime.pushed(entry, reply) |> refused(entry, {answer, reply})
  end

  # Whoever asked waits for the outcome.
  defp came_of(runtime, %{about: {:request, {:call_now, _entry}}, from: from}, {:ok, draft}) do
    %{} = made = Enum.find(Draft.entries(draft), &(&1.type == :call_requested))

    case Runtime.write(runtime, draft) do
      {:ok, runtime} ->
        put_in(runtime.callers[Entry.position(made)], from)

      {error, runtime} ->
        Runtime.reply(from, error)
        runtime
    end
  end

  defp came_of(runtime, %{about: {:request, request}, from: from}, {answer, draft}) do
    {reply, runtime} =
      if answer == :ok,
        do: Runtime.write(runtime, draft),
        else: {Job.refusal(request, answer), runtime}

    Runtime.reply(from, reply)
    runtime
  end

  defp came_of(runtime, %{about: {:result, _entry, _added}}, {:ok, draft}),
    do: runtime |> Runtime.write(draft) |> elem(1)

  # The Run fails before anything else is done for it.
  defp came_of(runtime, %{about: {:result, entry, _added}}, {{:crash, crash}, _draft}),
    do: runtime |> CallFlow.unchecked(entry, crash) |> Runtime.advance()

  defp came_of(runtime, %{about: {:look_back, entry}, from: from}, {answer, _draft}) do
    case answer do
      {:ok, target} ->
        rewind = Map.merge(target, %{entry: entry, proof: entry})
        %{runtime | asking: {{from, rewind}, target.list}}

      reply ->
        Runtime.reply(from, if(reply == :written, do: :ok, else: reply))
        runtime
    end
  end

  defp came_of(runtime, %{about: {:change, {setup, _rewind?}}, from: from}, {answer, _draft}) do
    runtime = %{runtime | change: %{from: from, setup: setup, refused: nil}}

    case answer do
      :ok -> Runtime.put_change(runtime)
      {_error_or_crash, reason} -> Runtime.refuse(runtime, reason)
    end
  end

  defp came_of(runtime, %{about: {:rewind, id, wanted}}, {answer, _draft}) do
    case answer do
      {:ok, target} -> ModelRewind.looked(runtime, id, wanted, target)
      {:error, reason} -> ModelRewind.fail(runtime, id, reason)
    end
  end

  defp came_of(runtime, %{about: {:go_back, _id, _rewind, setup}, from: from}, {answer, draft}) do
    # A fork has asked nobody, so there is no change to note this on.
    change = if setup != :kept, do: %{from: from, setup: setup, refused: nil}
    ModelRewind.go_back(%{runtime | change: change}, from, answer, draft)
  end

  defp came_of(runtime, %{about: {:open, _from}}, {answer, _draft}) do
    case answer do
      {:ok, target} -> Runtime.open_line(runtime, target)
      {:error, reason} -> Runtime.cant_read(runtime, reason)
    end
  end

  # A fork that can't be told what to do has nothing to do. What it was to do besides, the line
  # that wants it hears. If nobody knows whether that is written, it waits once more.
  defp refused(%{line: line} = runtime, %{data: %{input_id: {:shifu_fork, id}}} = entry, outcome) do
    refuse = &Runtime.tell_parent(runtime, {:fork_refused, id, {:error, &1}})

    case {id == Lines.opening(line), outcome} do
      {_either, {:ok, :ok}} -> runtime
      {true, {{:rejected, _reason} = answer, _reply}} -> %{runtime | refused: {:error, answer}}
      {true, _tried_again} -> runtime
      {false, {:ok, _unsure}} -> %{runtime | queue: Queue.add(runtime.queue, entry, nil)}
      {false, {{:crash, crash}, _reply}} -> refuse.({:plugin_crashed, crash.plugin})
      {false, {{:rejected, _reason} = answer, _reply}} -> refuse.(answer)
    end
  end

  defp refused(runtime, _entry, _outcome), do: runtime

  # Gets ready if nothing is missing.
  defp ready(%{runtime: %{starting?: true} = runtime, answered?: true} = thread) do
    if Runtime.current?(runtime) and not LinePlugins.starting?(thread.plugins),
      do: update(thread, &open_background/1),
      else: thread
  end

  defp ready(%{runtime: %{starting?: false, background: nil}, given_up?: false} = thread),
    do: update(thread, &Runtime.open_background/1)

  defp ready(thread), do: thread

  # Its supervisor may not be there, and then it is tried again.
  defp open_background(runtime) do
    runtime = Runtime.open_background(runtime)
    if runtime.background, do: Runtime.advance(%{runtime | starting?: false}), else: runtime
  end

  defp unhold(%{runtime: %{holding?: true}} = thread) do
    thread = hold(thread)
    if thread.runtime.holding?, do: thread, else: update(thread, &Runtime.advance/1)
  end

  defp unhold(thread), do: thread

  # Something happened, so plugins may propose again as often as before, also after one was
  # given up.
  defp message(thread, fun), do: update(thread, &fun.(%{&1 | steps: 0, gave_up?: false}))

  defp update(thread, fun),
    do: %{thread | runtime: Crash.private(fn -> fun.(thread.runtime) end)}
end
