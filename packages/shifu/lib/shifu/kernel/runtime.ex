defmodule Shifu.Kernel.Runtime do
  @moduledoc """
  What the thread holds of its line, and the steps every message has in common.

  Entries go to the Tape first and to the state and the calls after that. A line writes
  its own part of the Tape, in its own process, which waits for that. Then it tells its
  neighbours in the tree, the line it was opened from and its forks. Each passes that on to
  its other neighbours, and the main line to the subscribers, see `Shifu.Kernel.News`.

  What a line hears of the others waits in
  `inbox` while plugins are asked or the Tape is read, and are recorded after that. They
  change nothing of the Session: they are there for what the lines are to each other, and
  for plugins that see the whole Tape.

  Reading takes long, so a task does that, one at a time, and `reading` says what about.
  Until it is done the thread puts everything off but a stop and a question for the status.
  A stop ends what it covers at once and is written next.

  ## The Tape may fail

  If a group can't be written, nobody knows whether it is there. So the line is `down`: it
  writes nothing, and after a while it looks at what the Tape has after the last entry it
  knows of. If that is the group, `unsure`, it counts as written. If there is nothing, the
  group doesn't exist, and whatever it was about is computed again. Anything else was
  written by somebody else, and the state is read anew. The state at hand stays meanwhile,
  tools go on, and what comes from outside is refused.

  Until then nothing is certain but the last state, so a stop ends what it covers, but
  whoever asked for it hears that it isn't written yet.

  ## Plugins may lag behind

  What the kernel knows of the Session is always as of the last entry. A stop, and
  whatever else nobody can prevent, is written without asking a plugin, so what
  plugins keep on the Session may be older. `behind` says from where they have to
  catch up. The next group starts with that. After a restart that is the whole
  Tape, and a stop doesn't have to wait for it.

  A plugin that breaks on that is tried again after a while, too, up to 5 times. Nothing but
  a stop is written meanwhile. What is being stopped waits for no plugin: until that has
  ended, whatever is about to be asked comes to nothing right away.

  ## Plugins may break

  A callback that breaks is tried again by the process of its plugin, up to 5 times, and
  the group waits. If it breaks then too, the application is told, and `:on_crash` of the
  plugin says what comes next: it is skipped from here on, or the Run fails. Nobody is asked
  what to do next after that until something happens, whether or not there was a Run.
  """

  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.CallFlow
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Group
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.Job
  alias Shifu.Kernel.LineForks
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.News
  alias Shifu.Kernel.PluginConfig
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Queue
  alias Shifu.Kernel.Rules
  alias Shifu.Kernel.Run
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.Kernel.Subscribers
  alias Shifu.Plugin
  alias Shifu.PluginCrash
  alias Shifu.Session
  alias Shifu.Tape

  @main Lines.main()
  @max_delay 5_000
  # Until a plugin that broke is asked again, twice as long each time.
  @first_retry 200
  # After the first crash.
  @retries 5
  @idle %{held: [], wait: nil, after: nil}

  typed_structor do
    @typedoc """
      * `line` - the name of the line
      * `news` - how far this has heard of all lines, and who follows
      * `inbox` - entries of other lines that are not recorded yet, newest first
      * `refused` - why what a fork is told can't be written
      * `initial` - the state for an empty Tape, without what plugins bring until
        they have said that
      * `set_up?` - they have said it at least once
      * `starting?` - plugins aren't ready, so none is asked
      * `holding?` - processes of plugins that were changed aren't up yet, so none
        proposes and no call starts
      * `list` - the list of plugins and the one on the Tape that it replaces, see
        `Shifu.Kernel.Setup`
      * `change` - of the list of plugins, or a rewind, see `put_change/1`
      * `asking` - a rewind whose plugins have yet to be got ready, see
        `Shifu.Kernel.LinePlugins`
      * `rewinding` - the call whose rewind goes on, `nil` if none
      * `forks` - the processes of the forks that this line has opened
      * `passed_on` - who waits for the answer of another process, such as a fork that was
        started for that, by the monitor of that process
      * `kernel` - the state as of the last entry this knows of, `nil` until the Tape was
        read once
      * `behind` - `nil`, or the state plugins have last seen and the entries since
      * `replays` - how often in a row plugins broke as they were to catch up with that
      * `crash` - how a plugin broke last, `nil` once a group has worked
      * `gave_up?` - a plugin was given up that can't be left out, and nothing has happened
        since, so none is asked what to do next
      * `failing` - that plugin, and the Run that is to fail for it, `nil` if none was open,
        until the thread has seen to that
      * `queue` - what was pushed and waits for the next Run
      * `callers` - who waits for the outcome of a call that was made from inside
      * `asked` - the jobs that somebody waits for, in the order they came
      * `group` - the job that goes on, `nil` if none does
      * `own_run` - the open Run, if this process has started it or had it go on. Any other
        was cut off with a process before this one.
      * `run` - the process of the open Run and its monitor, `nil` until that has something to
        do, `{:broken, pid}` until the Run goes on without it
      * `background` - the permanent background Run and its monitor
      * `background_crashes` - when that Run broke in the last five seconds
      * `wake` - a timer, until plugins are asked again because one wanted that
      * `idle` - why nothing was written the last time plugins were asked
      * `steps` - proposals since the last message
      * `idle?` - nothing was left to do the last time that was looked at, and no Run has
        started since. If a process before this one broke, or the line is a fork, nobody knows
        whether that was told, so one that had a Run is asked first. A Session that is opened
        again tells nobody what it told before it was closed.
      * `failed` - how the open Run is to end if it can't go on, and why. It isn't on the Tape: if this
        process breaks before the Run has ended, the next one computes that again.
      * `advancing?` - an `:advance` is on its way
      * `told` - notices that are sent only once
      * `stops` - what to write first, with who waits for each to be written
      * `reading` - what is being read of the Tape, `nil` if nothing is
      * `outdated?` - the state is to be read anew
      * `down` - `:pause` after the Tape failed, `:due` once it is time to look at it
        again, `nil` while it works
      * `unsure` - the group that may be on the Tape or not
      * `failures` - of the storage, since the last group that was written
      * `snapshot_at` - the number of the line at which the last snapshot was made
    """

    field :tape, Tape.t(), enforce: true
    field :line, Entry.line(), enforce: true
    field :news, News.t(), enforce: true
    field :inbox, [Entry.t()], default: []
    field :refused, term()

    field :initial, State.t(), enforce: true
    field :kernel, State.t()
    field :set_up?, boolean(), default: false
    field :starting?, boolean(), default: true
    field :holding?, boolean(), default: false
    field :list, {PluginList.t(), PluginList.t() | nil}
    field :change, change()
    field :asking, {from(), PluginList.t() | nil}
    field :rewinding, Entry.call_id()
    field :calls, Calls.t(), enforce: true
    field :forks, LineForks.t(), enforce: true
    field :passed_on, %{optional(reference()) => GenServer.from()}, default: %{}
    field :snapshot_every, pos_integer(), enforce: true
    field :max_proposals, pos_integer() | :infinity, enforce: true
    field :max_run_restarts, non_neg_integer(), enforce: true
    field :behind, {State.t(), [Entry.t()]}
    field :replays, non_neg_integer(), default: 0
    field :crash, PluginCrash.t()
    field :gave_up?, boolean(), default: false
    field :failing, {Plugin.id(), Entry.position() | nil}
    field :queue, Queue.t(), default: %Queue{}
    field :callers, %{optional(Entry.call_id()) => GenServer.from()}, default: %{}
    field :asked, :queue.queue(Job.t()), default: :queue.new()
    field :group, Groups.t()
    field :own_run, Entry.position()
    field :run, {pid(), reference()} | {:broken, pid()}
    field :background, {pid(), reference()}
    field :background_crashes, [integer()], default: []
    field :wake, reference()
    field :snapshot_at, non_neg_integer(), default: 0
    field :idle, Group.idle(), default: @idle
    field :idle?, boolean(), default: true
    field :failed, {:failed | :crashed, reason :: term()}
    field :steps, non_neg_integer(), default: 0
    field :advancing?, boolean(), default: false
    field :told, MapSet.t(), default: MapSet.new()
    field :stops, [{Entry.t(), [from()]}], default: []
    field :reading, {Task.ref(), about()}
    field :outdated?, boolean(), default: true
    field :down, :pause | :due
    field :unsure, group()
    field :failures, non_neg_integer(), default: 0
  end

  @typedoc """
  Who waits for an answer, `nil` for nobody: somebody outside, or the call that
  asked for a rewind. With a rewind it also says what that is about, and gets it back
  once the plugins are ready.
  """
  @type from ::
          GenServer.from() | {GenServer.from() | {:call, Entry.call_id()}, rewind()} | nil

  @typedoc """
  A rewind: the entry that writes it, the one on the Tape that shows it is written,
  and what is open at the position it goes back to.
  """
  @type rewind :: %{
          entry: Entry.t(),
          proof: Entry.t(),
          from: Entry.from(),
          run: Entry.position() | nil,
          calls: [Entry.call_id()],
          list: PluginList.t() | nil
        }

  @typedoc "What is read of the Tape."
  @type about :: :load | :look

  @typedoc """
  A group to write: that of a draft, one nobody can prevent, or one that has the line go on
  from elsewhere, so that the state at hand is not that of its path.
  """
  @type group ::
          {:draft, Draft.t()} | {:forced, [Entry.t(), ...]} | {:elsewhere, [Entry.t(), ...]}

  @typedoc "`refused` says why it can't be written."
  @type change :: %{from: from(), setup: Setup.t(), refused: term()}

  @typedoc "Whether it is written. An error means that nobody knows."
  @type written :: :ok | {:error, term()}

  @doc "Nothing to report from the plugins."
  @spec idle() :: Group.idle()
  def idle, do: @idle

  @doc "The ID of the Session."
  @spec session_id(t()) :: String.t()
  def session_id(%__MODULE__{} = runtime), do: runtime.initial.session.id

  @doc "What the processes of the line are registered under."
  @spec line(t()) :: Names.line()
  def line(%__MODULE__{line: line} = runtime), do: Names.line(session_id(runtime), line)

  @doc "The time to write entries with."
  @spec now() :: DateTime.t()
  def now, do: DateTime.utc_now()

  @doc "Sends an `:advance` to this process, unless one is on its way."
  @spec advance(t()) :: t()
  def advance(%__MODULE__{advancing?: true} = runtime), do: runtime

  def advance(%__MODULE__{} = runtime) do
    send(self(), :advance)
    %{runtime | advancing?: true}
  end

  @doc "Answers whoever waits for that."
  @spec reply(from(), term()) :: :ok

  # What the kernel does of its own accord has nobody to answer.
  def reply(nil, _reply), do: :ok

  # The one who waits is a call, which goes on by itself once the rewind is written.
  def reply({:call, _id}, :ok), do: :ok

  # Whatever kept it from being written has the state computed again, and the call
  # still has its result to try once more with.
  def reply({:call, _id}, {:error, reason}) when reason in [:not_written, :storage_down],
    do: :ok

  def reply({:call, id}, {:error, reason}) do
    send(self(), {:rewind_failed, id, reason})
    :ok
  end

  def reply({from, %{}}, reply), do: reply(from, reply)
  def reply(from, reply), do: GenServer.reply(from, reply)

  # The other lines, and who follows

  # To a line that has no process right now this does nothing. The next one tells how far it
  # has read, and hears of the rest from the Tape.
  defp cast(runtime, line, message) do
    thread = {:thread, Names.line(session_id(runtime), line)}
    :ok = GenServer.cast(Names.via(thread), message)
    runtime
  end

  @doc """
  Takes note of what a neighbour in the tree tells: entries, and the last numbers of their
  lines. See `Shifu.Kernel.News`.
  """
  @spec heard(t(), News.last(), [Entry.t()]) :: t()
  def heard(%__MODULE__{} = runtime, last, entries),
    do: spread(runtime, News.heard(runtime.news, last, entries))

  @doc "Has a process follow the Session, see `Shifu.Kernel.News.subscribe/5`."
  @spec subscribe(t(), pid(), Subscribers.seen(), :start | :now, GenServer.from()) :: t()
  def subscribe(%__MODULE__{} = runtime, pid, seen, others, from),
    do: spread(runtime, News.subscribe(runtime.news, pid, seen, others, from))

  @doc "Goes on with what was read because somebody lacked it."
  @spec have_read_news(t(), {:ok, [Entry.t()]} | {:error, term()}) :: t()
  def have_read_news(%__MODULE__{} = runtime, answer) do
    runtime = spread(runtime, News.have_read(runtime.news, answer))
    with {:error, reason} <- answer, do: storage_failed(runtime, reason)
    runtime
  end

  @doc "Reads that again after it failed."
  @spec read_news(t()) :: t()
  def read_news(%__MODULE__{} = runtime), do: spread(runtime, News.read_again(runtime.news))

  @doc "Has the main line, which may be this one, know that the storage failed."
  @spec storage_failed(t(), term()) :: t()
  def storage_failed(%__MODULE__{} = runtime, reason),
    do: cast(runtime, @main, {:storage_failed, reason})

  # What is new goes on to the neighbours, but not back to where it is from. What others have
  # written waits in `inbox`.
  defp spread(runtime, {fresh, news}) do
    :ok = pass_on(runtime, fresh)
    others = Enum.reject(fresh, &(&1.line == runtime.line))
    %{runtime | news: news, inbox: Enum.reverse(others, runtime.inbox)}
  end

  defp pass_on(_runtime, []), do: :ok

  defp pass_on(%{line: line} = runtime, entries) do
    for to <- neighbours(runtime),
        new = Enum.reject(entries, &(Lines.toward(line, &1.line) == to)),
        new != [],
        do: cast(runtime, to, {:heard, News.last(new), new})

    :ok
  end

  defp neighbours(%{line: @main} = runtime), do: LineForks.lines(runtime.forks)

  defp neighbours(%{line: line} = runtime),
    do: [Lines.parent(line) | LineForks.lines(runtime.forks)]

  # A line above may lack what this one or one below it wrote before it broke. And it has to
  # tell this one again what it is to do.
  defp say_hello(%{line: @main} = runtime, _last), do: runtime

  defp say_hello(%{line: line} = runtime, last),
    do:
      runtime
      |> cast(Lines.parent(line), {:heard, last, []})
      |> tell_parent({:fork_ready, line})

  @doc "Tells the line that this fork is from."
  @spec tell_parent(t(), term()) :: t()
  def tell_parent(%__MODULE__{line: line} = runtime, message),
    do: cast(runtime, Lines.parent(line), message)

  @doc "The forks that aren't closed."
  @spec open_forks(t()) :: [Entry.line()]
  def open_forks(%__MODULE__{kernel: nil}), do: []

  def open_forks(%__MODULE__{} = runtime),
    do: runtime |> lines() |> Lines.open_forks() |> Enum.sort()

  # With what isn't recorded yet.
  defp lines(%{kernel: %{lines: lines}} = runtime), do: Lines.add_all(lines, unrecorded(runtime))

  @doc "Whether the state is what the Tape has. Otherwise nothing can be written now."
  @spec current?(t()) :: boolean()
  def current?(%__MODULE__{reading: nil, down: nil, outdated?: outdated?}), do: not outdated?
  def current?(%__MODULE__{}), do: false

  @doc "Whether the state is what the Tape has, with all that was heard of other lines."
  @spec recorded?(t()) :: boolean()
  def recorded?(%__MODULE__{} = runtime), do: current?(runtime) and unrecorded(runtime) == []

  @doc "Goes on with the function, unless something has to be read first."
  @spec if_current(t(), (t() -> t())) :: t()
  def if_current(%__MODULE__{} = runtime, fun),
    do: if(current?(runtime), do: fun.(runtime), else: runtime)

  @doc """
  Takes over what plugins brought.

  A state that is there already keeps what it got from the Tape. A plugin that is
  skipped stays so, unless it is configured in another way now, or it was `init` or the
  process of the plugin that broke. What broke before counts from the start again.

  The state is read anew if the list is another one, if a plugin is back, which has missed
  what was written meanwhile, or if one is left out, which has brought nothing.
  """
  @spec set_up(t(), Setup.t()) :: t()
  def set_up(%__MODULE__{} = runtime, %Setup{state: state, data: data, base: base}) do
    %{config: %{plugins: before}, skipped: skipped} = runtime.initial

    kept =
      for plugin <- state.config.plugins,
          plugin in before,
          %{callback: callback} = crash when callback not in [nil, :init] <-
            [skipped[PluginConfig.id(plugin)]],
          into: state.skipped,
          do: {crash.plugin, crash}

    state = %{put_in(state.session.line, runtime.line) | skipped: kept}

    kernel =
      with %State{session: session} = kernel <- runtime.kernel do
        session = %{session | tools: state.session.tools}
        %{kernel | config: state.config, skipped: kept, session: session}
      end

    calls = %{runtime.calls | config: state.config}
    list = data && {data, base}
    same? = match?({^data, _base}, runtime.list) and Map.keys(kept) == Map.keys(skipped)
    runtime = %{runtime | initial: state, kernel: kernel, calls: calls, list: list}
    outdated? = runtime.outdated? or not same?
    %{runtime | set_up?: true, gave_up?: false, replays: 0, outdated?: outdated?}
  end

  @doc """
  Writes the list of plugins of a setup, for whoever waits for that. For a rewind it writes
  that instead, with the list.

  `change` stays until the thread has seen what the Tape has: a write that failed may
  be there all the same. Nothing is written if the plugins had to start over meanwhile, and
  whoever asked has been told.
  """
  @spec put_change(t()) :: t()
  def put_change(%__MODULE__{change: %{from: from, setup: setup}} = runtime) do
    cond do
      runtime.kernel.session.configured != setup.base -> runtime
      match?({_from, %{}}, from) -> put_rewind(runtime, elem(from, 1), setup)
      true -> runtime |> force([Entry.plugins_changed(setup.data)]) |> elem(1)
    end
  end

  # Another with the same ID may have been first.
  defp put_rewind(runtime, rewind, setup) do
    if Session.find_duplicate(runtime.kernel.session, rewind.entry),
      do: runtime,
      else: go_back(runtime, group(rewind, setup.data, :rewound))
  end

  # What is open where the line goes on from is laid down, so nothing is done twice.
  # The list is written if the path doesn't have it: it has none, or the application
  # has given another one since.
  @doc """
  The entries that have a line go on from elsewhere, for the reason `why`. `list` is the
  one that counts from there.
  """
  @spec group(map(), PluginList.t() | nil, :forked | :rewound) :: [Entry.t(), ...]
  def group(%{entry: entry, calls: calls, run: run} = rewind, list, why) do
    cancelled = for id <- calls, do: Entry.call_finished(id, :cancelled, why)
    finished = if run, do: [Entry.run_finished(run, :cancelled, why)], else: []
    changed = if rewind.list == list, do: [], else: [Entry.plugins_changed(list)]
    Enum.concat([[entry], cancelled, finished, changed])
  end

  @doc """
  Writes a group that has a line go on from elsewhere.

  Nothing of the state at hand is of the new path, so none of the group is recorded
  on it: the state is read anew.
  """
  @spec go_back(t(), [Entry.t(), ...]) :: t()
  def go_back(%__MODULE__{} = runtime, group),
    do: runtime |> put({:elsewhere, place(runtime, group)}) |> elem(1)

  @doc """
  Writes the group that opens a fork, with what the line has that it goes on from: what is
  open there is laid down as by a rewind.
  """
  @spec open_line(t(), map()) :: t()
  def open_line(%__MODULE__{} = runtime, target) do
    list = with {data, _base} <- runtime.list, do: data
    opening = Map.put(target, :entry, Entry.fork_started(target.from))
    go_back(runtime, group(opening, list || target.list, :forked))
  end

  @doc "Notes why a change of the plugins or a rewind can't be written."
  @spec refuse(t(), term()) :: t()
  def refuse(%__MODULE__{} = runtime, reason),
    do: %{runtime | change: runtime.change && %{runtime.change | refused: reason}}

  # What waits for the next Run

  @doc """
  Has something wait for the next Run, and whoever sent it hears once it is written. What is
  on the Tape already doesn't wait, and nor does anybody for a Tape that doesn't work.
  """
  @spec push(t(), Entry.t(), GenServer.from()) :: t()
  def push(%__MODULE__{down: down, kernel: kernel} = runtime, entry, from) do
    cond do
      # Not if nobody knows yet whether it is there.
      kernel != nil and Session.find_duplicate(kernel.session, entry) != nil ->
        answer(runtime, from, :ok)

      down != nil ->
        answer(runtime, from, {:error, :storage_down})

      true ->
        %{runtime | queue: Queue.add(runtime.queue, entry, from)}
    end
  end

  defp answer(runtime, from, reply) do
    :ok = reply(from, reply)
    runtime
  end

  @doc "The job of writing what the Run has taken, or a new one takes now, `nil` if there is none."
  @spec next_pushed(t()) :: {Job.t() | nil, t()}
  def next_pushed(%__MODULE__{queue: queue, kernel: %{session: %{run: run}}} = runtime) do
    queue = if run == nil, do: Queue.take(queue), else: queue
    job = with %Entry{} = entry <- Queue.next(queue), do: %Job{about: {:push, entry, queue.kind}}
    {job, %{runtime | queue: queue}}
  end

  @doc "Tells whoever sent it what became of what was pushed."
  @spec pushed(t(), Entry.t(), term()) :: t()
  def pushed(%__MODULE__{} = runtime, entry, reply) do
    {froms, queue} = Queue.done(runtime.queue, entry)
    Enum.each(froms, &reply(&1, reply))
    advance(%{runtime | queue: queue})
  end

  @doc "Has something wait that the line this fork is from wants done, for the call `id`."
  @spec work(t(), Entry.call_id(), String.t()) :: t()
  def work(%__MODULE__{kernel: %{session: session}} = runtime, id, text) do
    entry = Entry.input_received({:shifu_fork, id}, text, source: "parent")

    if Session.find_duplicate(session, entry) || Queue.has?(runtime.queue, entry),
      do: runtime,
      else: advance(%{runtime | queue: Queue.add(runtime.queue, entry, nil)})
  end

  @doc "Refuses whatever waits, because the fork is closed."
  @spec refuse_pushed(t()) :: t()
  def refuse_pushed(%__MODULE__{} = runtime) do
    {items, queue} = Queue.empty(runtime.queue)
    for {_entry, froms} <- items, from <- froms, do: reply(from, {:rejected, :fork_closed})
    %{runtime | queue: queue}
  end

  # Jobs

  @doc "Has a job wait for its turn, after those that somebody else waits for."
  @spec queue(t(), Job.t()) :: t()
  def queue(%__MODULE__{} = runtime, %Job{} = job),
    do: %{runtime | asked: :queue.in(job, runtime.asked)}

  @doc "Has it wait to be the next, if somebody waits for it. Any other is found again."
  @spec put_back(t(), Job.t() | :replay) :: t()
  def put_back(%__MODULE__{} = runtime, :replay), do: runtime

  def put_back(%__MODULE__{} = runtime, %Job{} = job) do
    cond do
      Job.asked?(job) -> %{runtime | asked: :queue.in_r(job, runtime.asked)}
      match?({:rewind, _id, _wanted}, job.about) -> %{runtime | rewinding: nil}
      true -> runtime
    end
  end

  @doc "Has this process look again shortly for what to do."
  @spec try_again(t()) :: t()
  def try_again(%__MODULE__{} = runtime) do
    Process.send_after(self(), :try_again, 10)
    runtime
  end

  @doc "Has a task read something. The answer goes to `have_read/3`."
  @spec read(t(), about(), (-> term())) :: t()
  def read(%__MODULE__{reading: nil} = runtime, about, fun) do
    %Task{ref: ref} = Task.async(fn -> Crash.private(fun) end)
    %{runtime | reading: {ref, about}}
  end

  @doc """
  Reads what has to be known before the line goes on, once the plugins have said what they
  bring.

  What goes on is about a state that isn't there any more, so it comes to nothing.
  """
  @spec read_due(t()) :: t()
  def read_due(%__MODULE__{reading: nil, down: down, unsure: {_kind, _group}} = runtime)
      when down != :pause do
    %{tape: tape, line: line, kernel: %{lines: %{last: last}}} = runtime
    read(runtime, :look, fn -> Storage.after_last(tape, line, last) end)
  end

  def read_due(%__MODULE__{reading: nil, down: down, outdated?: true, set_up?: true} = runtime)
      when down != :pause do
    %{tape: tape, initial: initial} = runtime
    runtime = Groups.drop(%{runtime | outdated?: false})
    read(runtime, :load, fn -> Storage.load(tape, initial) end)
  end

  def read_due(%__MODULE__{} = runtime), do: runtime

  @doc "Goes on with what was read."
  @spec have_read(t(), about(), answer :: term()) :: t()
  def have_read(%__MODULE__{} = runtime, about, answer),
    do: found(%{runtime | reading: nil}, about, answer)

  defp found(runtime, :load, {:ok, state, steps, _last}) do
    first? = runtime.kernel == nil
    state = current(state, runtime.initial)
    runtime = %{runtime | kernel: state, behind: nil, idle: @idle, steps: 0}
    runtime = lag(%{runtime | snapshot_at: state.session.number}, steps)
    %{session: %{run: run}, last_run: last_run} = runtime.kernel
    idle? = run == nil and (runtime.idle? or (first? and last_run == nil))
    runtime = %{runtime | idle?: idle?}
    runtime |> mark_failed() |> loaded(runtime.kernel.lines.last) |> up()
  end

  defp found(%{unsure: group} = runtime, :look, {:ok, entries}) do
    runtime = %{runtime | unsure: nil}

    cond do
      entries == [] -> up(runtime)
      entries == entries(group) -> up(taken(runtime, group))
      # Somebody else has written there.
      true -> %{runtime | outdated?: true, down: nil}
    end
  end

  defp found(runtime, about, {:error, reason}) when about in [:load, :look],
    do: cant_read(runtime, reason)

  @doc "Has the line look at the Tape again after a while, because it couldn't be read."
  @spec cant_read(t(), term()) :: t()
  def cant_read(%__MODULE__{} = runtime, reason),
    do: failed(runtime, "read the Tape", reason, :storage_down)

  defp loaded(%{news: %{last: nil} = news} = runtime, last),
    do: runtime |> spread(News.start(news, last)) |> say_hello(last)

  # Somebody else may have written.
  defp loaded(runtime, last), do: heard(runtime, last, [])

  # The Tape works, and the state is what it has. What had to wait comes first, each part
  # only if the one before could be written.
  defp up(runtime) do
    %{runtime | down: nil, rewinding: nil}
    |> if_current(&write_list/1)
    |> write_stops()
    |> if_current(&answer_written/1)
    |> if_current(&CallFlow.resume/1)
    |> advance()
  end

  # What was pushed before the Tape was read may have been there all along. It would wait for
  # the next Run otherwise, while the one that has taken it goes on.
  defp answer_written(%{kernel: %{session: session}} = runtime) do
    {written, queue} = Queue.written(runtime.queue, &Session.find_duplicate(session, &1))
    for {_entry, froms} <- written, from <- froms, do: reply(from, :ok)
    %{runtime | queue: queue}
  end

  # Before anything else, also before a stop: on a new Tape it comes first.
  defp write_list(%{list: {data, base}, kernel: %{session: %{configured: base}}} = runtime)
       when data != base,
       do: runtime |> force([Entry.plugins_changed(data)]) |> elem(1)

  defp write_list(runtime), do: runtime

  # What plugins brought may be newer than what a request was sent with.
  defp current(state, %State{config: config, session: %{tools: tools}}),
    do: %{state | config: config, session: %{state.session | tools: tools}}

  @doc """
  Requests a stop. Nobody can prevent it, and asking twice does no harm.

  What it covers is told to end at once. Whoever asked, `from`, gets the answer once it is
  written, or as soon as it is clear that it can't be for now. Then it is written once the
  Tape works again.
  """
  @spec stop(t(), Entry.t(), from()) :: t()
  def stop(%__MODULE__{} = runtime, entry, from) do
    runtime = end_covered(runtime, entry)

    case not_now(runtime) do
      nil ->
        runtime |> queue_stop(entry, [from]) |> write_stops()

      reason ->
        :ok = reply(from, {:error, reason})
        queue_stop(runtime, entry, [])
    end
  end

  # Why nobody knows when it is written. What is being read is soon there.
  defp not_now(%{down: down}) when down != nil, do: :storage_down
  defp not_now(%{kernel: nil, reading: nil}), do: :starting
  defp not_now(_runtime), do: nil

  @doc "Has a call end, without waiting for it, see `Shifu.Kernel.Calls.stop/2`."
  @spec stop_call(t(), Entry.call_id()) :: t()
  def stop_call(%__MODULE__{calls: %{open: open}} = runtime, id) do
    case open do
      # Nothing takes that back, and it is soon over.
      %{^id => %{status: :running, line: fork} = call} when fork != nil ->
        calls = Calls.put(runtime.calls, %{call | stop?: true})
        %{runtime | calls: calls, forks: LineForks.stop_work(runtime.forks, fork, id)}

      _of_a_tool ->
        %{runtime | calls: Calls.stop(runtime.calls, id)}
    end
  end

  # Before the Tape was read for the first time, nothing runs yet.
  defp end_covered(runtime, entry) do
    with %Session{} = session <- session(runtime),
         :ok <- Rules.check(session, entry) do
      Enum.reduce(covered(session, entry.data), runtime, &stop_call(&2, &1))
    else
      _nothing_to_end -> runtime
    end
  end

  @doc """
  The Session with the group that may be written or not, `nil` if the Tape wasn't read yet.
  So a call that was to move to the background doesn't count as one of the Run any more.
  """
  @spec session(t()) :: Session.t() | nil
  def session(%__MODULE__{kernel: nil}), do: nil

  def session(%__MODULE__{kernel: kernel, unsure: unsure}) do
    Enum.reduce(on_path(unsure), kernel, &State.record(&2, &1)).session
  end

  defp on_path(nil), do: []
  defp on_path({:elsewhere, _entries}), do: []
  defp on_path(group), do: entries(group)

  defp entries({:draft, draft}), do: Draft.entries(draft)
  defp entries({_kind, entries}), do: entries

  # One that is there already is written once, and everybody who asked is answered.
  defp queue_stop(%{stops: stops} = runtime, entry, froms) do
    case Enum.split_while(stops, fn {queued, _froms} -> queued != entry end) do
      {_all, []} ->
        %{runtime | stops: Enum.concat(stops, [{entry, froms}])}

      {before, [{^entry, earlier} | later]} ->
        merged = {entry, Enum.concat(earlier, froms)}
        %{runtime | stops: Enum.concat(before, [merged | later])}
    end
  end

  defp covered(session, %{target: :run}),
    do: for({id, %{mode: :foreground, outcome: nil}} <- session.calls, do: id)

  defp covered(_session, %{target: call_id}), do: [call_id]

  # One stays first until it is written, so they keep their order.
  defp write_stops(%{stops: []} = runtime), do: runtime
  defp write_stops(runtime), do: if_current(runtime, &write_stop/1)

  # Nothing comes after the end of a fork.
  defp write_stop(%{kernel: %{lines: lines}, line: line} = runtime) do
    if Lines.how(lines, line) == :closed,
      do: runtime |> stopped({:rejected, :fork_closed}) |> write_stops(),
      else: write_first_stop(runtime)
  end

  # A Run that is about to fail is stopped now.
  defp write_first_stop(%{stops: [{entry, _froms} | _later]} = runtime) do
    case Rules.check(runtime.kernel.session, entry) do
      :ok ->
        runtime = if entry.data.target == :run, do: %{runtime | failed: nil}, else: runtime

        case force(runtime, [entry]) do
          {:ok, runtime} -> runtime |> stopped(:ok) |> write_stops()
          {_error, runtime} -> runtime
        end

      {:error, :not_open} ->
        runtime |> stopped({:rejected, :not_open}) |> write_stops()

      {:error, _there_already} ->
        runtime |> stopped(:ok) |> write_stops()
    end
  end

  defp stopped(%{stops: [{_entry, froms} | later]} = runtime, reply) do
    Enum.each(froms, &reply(&1, reply))
    %{runtime | stops: later}
  end

  @doc """
  Has the open Run end as failed, or as crashed: what goes on in it is told to end at once,
  and `finish_run/1` comes after that.
  """
  @spec fail_run(t(), term(), :failed | :crashed) :: t()
  def fail_run(%__MODULE__{} = runtime, reason, status \\ :failed) do
    foreground = covered(runtime.kernel.session, %{target: :run})
    runtime = Enum.reduce(foreground, runtime, &stop_call(&2, &1))
    advance(mark_failed(%{runtime | failed: {status, reason}}))
  end

  # The Tape doesn't have it, so every state that comes from there lacks it.
  defp mark_failed(%{failed: nil} = runtime), do: runtime
  defp mark_failed(runtime), do: update_in(runtime.kernel.session, &Session.stop_run/1)

  @doc "Ends the Run that is stopped or has failed, once its calls have ended."
  @spec finish_run(t()) :: t()
  def finish_run(%__MODULE__{kernel: %{session: %{run: run} = session}} = runtime) do
    entry =
      case runtime.failed do
        nil -> Entry.run_finished(run.id, :cancelled, :stopped)
        {status, reason} -> Entry.run_finished(run.id, status, reason)
      end

    if Plugin.busy?(session), do: runtime, else: runtime |> force([entry]) |> elem(1)
  end

  @doc """
  Takes note that nothing is left to do for now. Without a Run the line is idle then, which
  the subscribers hear once.
  """
  @spec at_rest(t()) :: t()
  def at_rest(%__MODULE__{idle?: false, kernel: %{session: %{run: nil}}} = runtime),
    do: announce(%{runtime | idle?: true}, runtime.line, {:idle, runtime.line})

  def at_rest(%__MODULE__{} = runtime), do: runtime

  @doc """
  Writes entries nobody can prevent: a stop, and what the kernel itself writes.

  The caller has checked them against the rules.
  """
  @spec force(t(), [Entry.t(), ...]) :: {written(), t()}
  def force(%__MODULE__{} = runtime, entries),
    do: put(runtime, {:forced, place(runtime, entries)})

  @doc "Writes the group of a draft and takes over its state."
  @spec write(t(), Draft.t()) :: {written(), t()}
  def write(%__MODULE__{} = runtime, %Draft{} = draft), do: put(runtime, {:draft, draft})

  @doc """
  Writes the last entry of a fork that has no process, which only the line it is from can do
  then. If nobody knows whether it is there, the state is read anew.
  """
  @spec close_fork(t(), Entry.line(), Entry.t()) :: t()
  def close_fork(%__MODULE__{kernel: %{lines: lines}} = runtime, fork, entry) do
    last = Lines.last(lines, fork)
    entry = Entry.put_position(entry, {fork, last + 1}, now())

    case Storage.append(runtime.tape, fork, last, [entry]) do
      :ok -> advance(heard(runtime, %{fork => last + 1}, [entry]))
      {:error, reason} -> failed(runtime, "write to the Tape", reason, :storage_down)
    end
  end

  defp put(%{tape: tape, line: line} = runtime, group) do
    case Storage.append(tape, line, number(runtime), entries(group)) do
      :ok ->
        {:ok, taken(runtime, group)}

      {:error, reason} = error ->
        runtime = %{runtime | unsure: group}
        {error, failed(runtime, "write to the Tape", reason, reason)}
    end
  end

  # What is written is told before anything comes of it.
  defp taken(runtime, group) do
    entries = entries(group)
    last = number(runtime) + length(entries)
    runtime = heard(runtime, %{runtime.line => last}, entries)
    runtime = Enum.reduce(entries, %{runtime | failures: 0}, &run_changed(&2, &1))
    advance(take_over(runtime, group))
  end

  defp run_changed(runtime, %{type: :run_started} = entry),
    do: %{runtime | idle?: false, own_run: Entry.position(entry)}

  defp run_changed(runtime, %{type: :run_restarted, data: %{run: run, again: again}}),
    do: %{runtime | own_run: run, run: nil, calls: Calls.again(runtime.calls, again)}

  defp run_changed(runtime, %{type: :call_deferred, data: %{call_id: id}}),
    do: transfer(runtime, id, :background)

  defp run_changed(runtime, %{type: :call_awaited, data: %{call_id: id}}),
    do: transfer(runtime, id, :foreground)

  defp run_changed(runtime, %{type: :run_finished}),
    do: %{end_run(runtime) | failed: nil, own_run: nil, queue: Queue.give_back(runtime.queue)}

  # Whoever has asked for it from inside.
  defp run_changed(runtime, %{type: :call_finished, data: %{call_id: id} = data}) do
    {from, callers} = Map.pop(runtime.callers, id)
    :ok = reply(from, {:ok, {data.outcome, data.value}})
    %{runtime | callers: callers}
  end

  defp run_changed(runtime, _entry), do: runtime

  # A move and the end of the former Run may be in the same group.
  defp transfer(runtime, id, mode) do
    case runtime.calls.open do
      %{^id => %{status: :running, plugin: {_pid, _plugin}}} ->
        {pid, runtime} = with_run(runtime, mode)
        :ok = Calls.transfer(runtime.calls, id, {pid, mode})
        runtime

      _not_running ->
        runtime
    end
  end

  @doc """
  The process of the open Run, which is started if there is none yet. Exits if its supervisor
  isn't there.
  """
  @spec with_run(t(), :foreground | :background) :: {pid(), t()}
  def with_run(%__MODULE__{run: {:broken, pid}} = runtime, :foreground), do: {pid, runtime}

  def with_run(%__MODULE__{run: {pid, _monitor}} = runtime, :foreground), do: {pid, runtime}

  def with_run(%__MODULE__{background: {pid, _monitor}} = runtime, :background),
    do: {pid, runtime}

  def with_run(%__MODULE__{run: nil} = runtime, :foreground) do
    {:ok, pid} = Run.start(Names.via({:workers, line(runtime)}), self())
    {pid, %{runtime | run: {pid, Process.monitor(pid)}}}
  end

  def with_run(%__MODULE__{background: nil} = runtime, :background) do
    {:ok, pid} = Run.start(Names.via({:workers, line(runtime)}), self())
    {pid, %{runtime | background: {pid, Process.monitor(pid)}}}
  end

  @doc "Whether the open Run has a process that works, as far as anybody can know."
  @spec run_alive?(t()) :: boolean()
  def run_alive?(%__MODULE__{run: {pid, _monitor}}) when is_pid(pid), do: Process.alive?(pid)
  def run_alive?(%__MODULE__{}), do: false

  @doc "Keeps the background Run alive, also when there is nothing to do."
  @spec open_background(t()) :: t()
  def open_background(%__MODULE__{} = runtime) do
    {_pid, runtime} = with_run(runtime, :background)
    runtime
  catch
    :exit, _not_there -> try_again(runtime)
  end

  @doc """
  Takes note that the process of the Run is gone. What it was at comes to nothing, and the
  Run goes on once its calls have ended, see `Shifu.Kernel.CallFlow.restart/1`.
  """
  @spec run_broke(t(), pid()) :: t()
  def run_broke(%__MODULE__{run: {pid, _monitor}} = runtime, pid) do
    runtime = drop_group(runtime, pid)
    advance(%{runtime | run: {:broken, pid}})
  end

  def run_broke(%__MODULE__{} = runtime, _another), do: runtime

  @doc "The background Run broke. The open foreground Run is unaffected."
  @spec background_broke(t(), pid()) :: t()
  def background_broke(%__MODULE__{background: {pid, _monitor}} = runtime, pid) do
    now = System.monotonic_time(:millisecond)
    crashes = [now | Enum.filter(runtime.background_crashes, &(now - &1 < 5_000))]
    runtime = drop_group(runtime, pid)
    advance(%{runtime | background: nil, background_crashes: crashes})
  end

  defp drop_group(runtime, pid) do
    case runtime.group do
      %{by: {^pid, _ref}} = group -> Groups.drop(%{runtime | group: %{group | by: nil}})
      _nothing_of_it -> runtime
    end
  end

  @doc "Ends the process of the Run, which has nothing more to do."
  @spec end_run(t()) :: t()
  def end_run(%__MODULE__{run: run} = runtime) when run == nil or elem(run, 0) == :broken,
    do: %{runtime | run: nil}

  def end_run(%__MODULE__{run: {pid, monitor}} = runtime) do
    Process.demonitor(monitor, [:flush])
    :ok = Run.stop(pid)
    %{runtime | run: nil}
  end

  defp take_over(runtime, {:draft, draft}) do
    draft = %{draft | state: current(draft.state, runtime.initial)}
    runtime |> keep(draft) |> written(Draft.entries(draft), draft.requests)
  end

  defp take_over(runtime, {:forced, entries}),
    do: runtime |> lag(entries) |> written(entries, %{})

  defp take_over(runtime, {:elsewhere, _entries}), do: %{runtime | outdated?: true}

  # The positions the group gets at the end of the line.
  defp place(runtime, entries) do
    now = now()

    for {entry, number} <- Enum.with_index(entries, number(runtime) + 1),
        do: Entry.put_position(entry, {runtime.line, number}, now)
  end

  # The kernel goes ahead, plugins see these entries in the next group.
  defp lag(runtime, []), do: runtime

  defp lag(%{kernel: kernel} = runtime, entries) do
    {seen, earlier} = runtime.behind || {kernel, []}
    kernel = Enum.reduce(entries, kernel, &State.record(&2, &1))
    %{runtime | kernel: kernel, behind: {seen, earlier ++ entries}}
  end

  @doc "Records what other lines have written, if nothing goes on that was computed without it."
  @spec absorb(t()) :: t()
  def absorb(%__MODULE__{inbox: [_newest | _older], group: nil} = runtime) do
    if_current(runtime, fn runtime ->
      off = Enum.map(unrecorded(runtime), &{:off, &1})
      record_off(%{runtime | inbox: []}, off)
    end)
  end

  def absorb(%__MODULE__{} = runtime), do: runtime

  # If no plugin is shown the other lines, there is nothing to catch up with.
  defp record_off(%{behind: nil, kernel: %{config: %{whole_tape: []}} = kernel} = runtime, off),
    do: %{runtime | kernel: Enum.reduce(off, kernel, &State.record(&2, &1))}

  defp record_off(runtime, off), do: lag(runtime, off)

  # Some of it may have been there already when this line read the Tape.
  defp unrecorded(%{inbox: inbox, kernel: %{lines: known}}),
    do: inbox |> Enum.reverse() |> Enum.reject(&(&1.number <= Lines.last(known, &1.line)))

  defp written(runtime, entries, requests),
    do: %{runtime | calls: Calls.written(runtime.calls, entries, requests)}

  @doc """
  Takes over the state of a draft. Its entries are written, or there are none.

  Plugins have seen everything then.
  """
  @spec keep(t(), Draft.t()) :: t()
  def keep(%__MODULE__{} = runtime, %Draft{} = draft) do
    runtime = %{runtime | kernel: draft.state, behind: nil, replays: 0, crash: nil}
    runtime = runtime |> mark_failed() |> tell(draft)

    # A call that runs again has waited for that.
    case Calls.sessions(runtime.calls, draft.requests) do
      {:ok, calls} -> advance(%{runtime | calls: calls})
      :none -> runtime
    end
  end

  @doc "Tells the application what a draft has to say, written or not."
  @spec tell(t(), Draft.t()) :: t()
  def tell(%__MODULE__{} = runtime, %Draft{notices: notices}),
    do: notices |> Enum.reverse() |> Enum.reduce(runtime, &notify(&2, &1))

  @doc "Takes note that a try of a callback has failed. There may be another."
  @spec crashed(t(), PluginCrash.t()) :: t()
  def crashed(%__MODULE__{} = runtime, %PluginCrash{} = crash),
    do: notify(%{runtime | crash: crash}, {:plugin_crashed, crash})

  @doc """
  Takes note that a plugin broke on what is on the Tape. Says after how many milliseconds
  they are to try again to catch up, and that they stay behind once a plugin is given up that
  can't be left out.

  After that there is one try for whatever happens, and nobody waits for more. That goes
  as well while something is being stopped, and such a try isn't counted.
  """
  @spec replay_broke(t(), PluginCrash.t()) ::
          {:again, delay :: non_neg_integer(), t()} | {:over, t()}
  def replay_broke(%__MODULE__{replays: broke} = runtime, %PluginCrash{} = crash) do
    runtime = crashed(runtime, crash)

    cond do
      broke > @retries or stops?(runtime.kernel.session) -> {:over, runtime}
      broke < @retries -> {:again, pause(broke + 1), %{runtime | replays: broke + 1}}
      true -> given_up(give_up(%{runtime | replays: broke + 1}, crash))
    end
  end

  # The others have all of their tries.
  defp given_up({:without, runtime}), do: {:again, 0, runtime}
  defp given_up({:failed, runtime}), do: {:over, runtime}

  # Whether the Run or a call is about to end because of a stop.
  defp stops?(%Session{calls: calls} = session) do
    Plugin.stopping?(session) or
      Enum.any?(calls, fn {_id, call} -> call.stopping and call.outcome == nil end)
  end

  defp pause(count), do: @first_retry * Integer.pow(2, count - 1)

  @doc """
  Writes that the Session is closed, if something is left to do, with how what is cut off
  has ended. Plugins aren't asked: they are gone by now. If it can't be written, what comes
  next takes this for a crash.
  """
  @spec close(t()) :: t()
  def close(%__MODULE__{kernel: %State{session: session}} = runtime) do
    if current?(runtime) and Session.open?(session),
      do:
        runtime
        |> force(Enum.concat(CallFlow.cut_off(runtime), [Entry.session_closed()]))
        |> elem(1),
      else: runtime
  end

  def close(%__MODULE__{} = runtime), do: runtime

  # Whether there is a Run that can fail.
  defp fails?(%{kernel: %{session: %{run: %{stopping: false}}}}), do: true
  defp fails?(_runtime), do: false

  @doc """
  Gives a plugin up that broke with every try. The line goes on `:without` it, or its Run is
  to fail, which the thread sees to.
  """
  @spec give_up(t(), PluginCrash.t()) :: {:without | :failed, t()}
  def give_up(%__MODULE__{} = runtime, %PluginCrash{plugin: id} = crash) do
    runtime = notify(runtime, {:plugin_failed, id})
    config = Enum.find(runtime.initial.config.plugins, &(PluginConfig.id(&1) == id))

    case config.on_crash do
      :skip -> {:without, without(runtime, crash)}
      :fail_run -> {:failed, %{runtime | gave_up?: true, failing: {id, run_of(runtime)}}}
    end
  end

  @doc """
  What tells the open Run from another one, `nil` if there is none that isn't being
  stopped.
  """
  @spec run_of(t()) :: Entry.position() | nil
  def run_of(%__MODULE__{} = runtime),
    do: if(fails?(runtime), do: runtime.kernel.session.run.id)

  # Also when the state is computed again, as long as the plugin is configured this way.
  defp without(%{initial: initial, kernel: kernel} = runtime, crash) do
    behind = with {seen, entries} <- runtime.behind, do: {State.skip(seen, crash), entries}
    initial = State.skip(initial, crash)
    kernel = State.skip(kernel, crash)
    %{runtime | initial: initial, kernel: kernel, behind: behind, replays: 0, crash: nil}
  end

  @doc "Tells the subscribers something that is not on the Tape."
  @spec notify(t(), term()) :: t()
  def notify(%__MODULE__{} = runtime, notice) do
    log(runtime, notice)
    announce(runtime, runtime.line, notice)
  end

  @doc "Has whoever waits hear of it if the process that is to answer ends before it has."
  @spec pass_on(t(), pid(), GenServer.from()) :: t()
  def pass_on(%__MODULE__{} = runtime, pid, from),
    do: put_in(runtime.passed_on[Process.monitor(pid)], from)

  @doc """
  The same for a notice of any line, without the log. The followers are at the main line, so
  that goes up the way of the entries, and comes in their order.
  """
  @spec announce(t(), Entry.line(), term()) :: t()
  def announce(%__MODULE__{line: @main, news: news} = runtime, line, notice) do
    :ok = News.notice(news, line, notice)
    runtime
  end

  def announce(%__MODULE__{} = runtime, line, notice),
    do: cast(runtime, Lines.parent(runtime.line), {:notice, line, notice})

  @doc "The same, unless they have been told already. Once for a plugin is enough."
  @spec notify_once(t(), term()) :: t()
  def notify_once(%__MODULE__{told: told} = runtime, notice) do
    key = key(notice)

    if key in told,
      do: runtime,
      else: notify(%{runtime | told: MapSet.put(told, key)}, notice)
  end

  # Whichever fields it changed first.
  defp key({:ignored_change, plugin, _fields}), do: {:ignored_change, plugin}
  defp key(notice), do: notice

  # The Tape is looked at right away after the first failure, then less and less often. Only
  # a group that was written shows that things work again. Nobody knows when the stops are
  # written, so whoever waits for one hears that now.
  defp failed(runtime, what, reason, answer) do
    warn(runtime, "can't #{what}", reason)
    # It gives the Session up if that goes on for too long.
    runtime = storage_failed(runtime, reason)
    Process.send_after(self(), :read_again, delay(runtime.failures))

    for {_entry, froms} <- runtime.stops,
        from <- froms,
        do: reply(from, {:error, answer})

    stops = Enum.map(runtime.stops, fn {entry, _froms} -> {entry, []} end)
    outdated? = runtime.outdated? or runtime.unsure == nil
    failures = runtime.failures + 1
    %{runtime | stops: stops, down: :pause, failures: failures, outdated?: outdated?}
  end

  defp delay(0), do: 0
  defp delay(failures), do: min(50 * Integer.pow(2, min(failures, 10)), @max_delay)

  @doc """
  Saves a snapshot now and then. Nothing is lost if that fails: if the storage is broken,
  the next group finds that out.

  Only of the main line, and only once the plugins have seen everything. A call that is to
  run again after a restart sees the Session of its request, and that comes from the Tape,
  so there is no snapshot after it for now. One in the background doesn't run again, but it may
  be moved to the foreground later.
  """
  @spec snapshot(t()) :: t()
  def snapshot(%__MODULE__{line: @main, behind: nil} = runtime) do
    if number(runtime) - runtime.snapshot_at >= runtime.snapshot_every and
         not resends?(runtime) do
      with {:error, reason} <- Storage.save_snapshot(runtime.tape, runtime.kernel),
           do: warn(runtime, "can't save a snapshot", reason)

      %{runtime | snapshot_at: number(runtime)}
    else
      runtime
    end
  end

  def snapshot(%__MODULE__{} = runtime), do: runtime

  defp resends?(%{kernel: %{config: config, session: %{calls: calls}}}) do
    Enum.any?(calls, fn {_id, call} ->
      call.outcome == nil and Config.again?(config, call, true)
    end)
  end

  defp log(runtime, {:plugin_crashed, %PluginCrash{} = crash}) do
    what = if crash.callback, do: ".#{crash.callback}", else: "'s process"

    Logger.error(fn ->
      "#{inspect(crash.plugin)}#{what} broke in the Session #{session_id(runtime)}: " <>
        broken(crash.reason) <> "\n" <> Exception.format_stacktrace(stacktrace(crash))
    end)
  end

  defp log(runtime, {:plugin_processes_failed, plugin, reason}) do
    Logger.warning(
      "shifu Session #{session_id(runtime)}: {:plugin_processes_failed, #{inspect(plugin)}, " <>
        Crash.shown(reason) <> "}\n" <> Exception.format_stacktrace(Crash.stacktrace(reason))
    )
  end

  # The entry may hold anything.
  defp log(runtime, {:invalid_proposal, plugin, reason, _entry}),
    do: log(runtime, {:invalid_proposal, plugin, reason})

  # Nobody could check whether it may be seen.
  defp log(runtime, {:unchecked_result, call_id, _result}),
    do: log(runtime, {:unchecked_result, call_id})

  defp log(runtime, {:plugin_processes_started, _plugin} = notice),
    do: Logger.debug("shifu Session #{session_id(runtime)}: #{inspect(notice)}")

  defp log(runtime, notice),
    do: Logger.warning("shifu Session #{session_id(runtime)}: #{inspect(notice)}")

  defp broken({kind, reason}) when kind in [:exit, :throw], do: Crash.text(kind, reason)
  defp broken(reason), do: Crash.shown(reason)

  # A process that ended has it in the reason.
  defp stacktrace(%{stacktrace: [], reason: reason}), do: Crash.stacktrace(reason)
  defp stacktrace(%{stacktrace: stacktrace}), do: stacktrace

  defp warn(runtime, what, reason),
    do: Logger.warning("shifu #{what} of #{session_id(runtime)}: #{Crash.shown(reason)}")

  defp number(runtime), do: runtime.kernel.session.number
end
