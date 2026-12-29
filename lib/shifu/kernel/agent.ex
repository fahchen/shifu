defmodule Shifu.Kernel.Agent do
  @moduledoc """
  The process an application talks to, and the only one to write to the Tape of a
  Session.

  It coordinates the Session: what comes from outside it hands to the
  `Shifu.Kernel.Branch`, which holds the Session and decides what happens. The agent
  orders what is written, gives it to the `Shifu.Kernel.TapeWriter` one group at a
  time, and sends it to the subscribers before the branch hears of it. It holds only
  the `Shifu.Kernel.Index` of the Tape and who follows.

  It never waits for another process inside a function, and none of the code of
  plugins and tools runs here, so it always answers.

  ## The lines

  The main line and every branch are each held by a branch process of their own. One
  says hello to the agent, which then forwards what it gets for that line. Until one
  has, that waits here. If it goes down, whatever was handed to it and not answered
  fails at once: nobody else knows about it.

  What a request is for is in it: `{:on, name, request}` is for a branch.

  ## The Tape

  A group is only written if it was computed from the last entry of its line. The
  agent gives it its positions, at the end of the Tape, and sends it to every other
  line before it answers the one that wrote. So each line hears of all entries, in
  the order of the Tape. After any error the index is forgotten, and read again when
  a line asks for the position. `Shifu.Kernel.Limits` ends a writer that takes too
  long, for whoever asked it.

  The lines try again by themselves. If that goes on for a minute, this process tells
  the subscribers `{:session_failed, reason}` and has the whole Session end. It does the
  same if the manager of plugins can't get the plugins of the main line to work.
  """

  use GenServer
  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Index
  alias Shifu.Kernel.Limits
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Requests
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Subscribers
  alias Shifu.Kernel.TapeWriter
  alias Shifu.Session

  @typep job ::
           {:write, Entry.branch(), reference(), non_neg_integer(), [Entry.t()]}
           | {:subscribe, pid(), Entry.position(), GenServer.from()}
           | {:route, String.t(), term(), GenServer.from()}

  @typep busy ::
           {:write, Entry.branch(), reference(), [Entry.t()]}
           | {:read, GenServer.from() | nil}
           | :index

  # In milliseconds. The storage has worked again if nothing failed for so long.
  @quiet 15_000
  # Then a Session whose storage doesn't work is given up.
  @given_up_after 60_000

  typed_structor do
    @typedoc """
      * `initial` - the state for an empty Tape, which the index is computed with
      * `waiter` - who waits until the plugins have said what they bring
      * `answered?` - they have, to the manager that runs now
      * `set_up?` - they have at least once
      * `lines` - the process of each line that said hello last, and its monitor
      * `handed` - who waits for the answer to each request, and of which line
      * `held` - requests that wait for the process of their line
      * `index` - of the Tape, `nil` if nobody knows
      * `positions` - the references with which lines ask for the position
      * `busy` - what the writer does for this process
      * `jobs` - what waits for that
      * `down` - since when the storage doesn't work, and when it failed last, in
        monotonic milliseconds
      * `given_up?` - this process has the Session end
    """

    field :initial, State.t(), enforce: true
    field :waiter, reference()
    field :answered?, boolean(), default: false
    field :set_up?, boolean(), default: false
    field :lines, %{optional(Entry.branch()) => {pid(), reference()}}, default: %{}

    field :handed, %{optional(reference()) => {GenServer.from(), Entry.branch()}}, default: %{}

    field :held, :queue.queue({Entry.branch(), reference(), term()}), default: :queue.new()
    field :subscribers, Subscribers.t(), enforce: true
    field :index, Index.t()
    field :positions, [{Entry.branch(), reference()}], default: []
    field :busy, busy()
    field :jobs, :queue.queue(job()), default: :queue.new()
    field :requests, Requests.t(), enforce: true
    field :down, {integer(), integer()}
    field :given_up?, boolean(), default: false
    field :limits, Limits.t(), enforce: true
  end

  @doc """
  Starts the process.

    * `:id` - of the Session
    * `:storage_timeout` - milliseconds the storage has for one request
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
    # Until the manager of plugins says which there are.
    {:ok, config} = Config.new([])

    agent = %__MODULE__{
      initial: State.new(config, session_id, %{}),
      waiter: opts[:waiter],
      subscribers: Subscribers.new(session_id),
      requests: Requests.new(session_id),
      limits: Limits.new(session_id, Keyword.fetch!(opts, :storage_timeout))
    }

    # A manager that is there already doesn't say hello again.
    with pid when pid != nil <- Names.whereis({:plugin_manager, session_id}),
         do: GenServer.cast(pid, :tell_agent)

    {:ok, agent}
  end

  # A message may be a result that no plugin has checked, and the state holds the
  # options of the plugins. Neither belongs into a stacktrace.

  @impl GenServer
  def handle_call(request, from, agent),
    do: Crash.private(fn -> call(request, from, agent) end)

  @impl GenServer
  def handle_cast(message, agent), do: Crash.private(fn -> cast(message, agent) end)

  @impl GenServer
  def handle_info(message, agent), do: Crash.private(fn -> info(message, agent) end)

  defp call(:branches, _from, %{index: index} = agent) do
    open = if index, do: for({name, :open} <- index.lines.branches, do: name), else: []
    {:reply, Enum.sort(open), agent}
  end

  defp call({:subscribe, pid, position}, from, agent),
    do: {:noreply, job(agent, {:subscribe, pid, position, from})}

  # A call and not a cast, so that a tool goes no faster than this process.
  defp call({:output, key, chunk}, _from, agent) do
    if agent.index != nil and Index.open?(agent.index, key) do
      {branch, call_id} = with id when is_integer(id) <- key, do: {nil, id}
      notify(agent, branch, {:output, call_id, chunk})
    end

    {:reply, :ok, agent}
  end

  # A stop never waits: not for the Tape, which may be out of reach, nor for what is
  # being written.
  defp call({:on, branch, {:stop, _entry} = request}, from, agent)
       when is_map_key(agent.lines, branch),
       do: {:noreply, hand_over(agent, branch, request, from)}

  # Whether there is such a branch is on the Tape.
  defp call({:on, branch, request}, from, agent),
    do: {:noreply, job(agent, {:route, branch, request, from})}

  defp call(request, from, agent), do: {:noreply, hand_over(agent, nil, request, from)}

  # From the manager of plugins.

  defp cast({:plugin_manager, _pid}, agent), do: {:noreply, %{agent | answered?: false}}

  # The index is computed with what a snapshot of the branch was made with.
  defp cast({:list, initial}, agent), do: {:noreply, %{agent | initial: initial}}

  # An agent that started again may be told twice.
  defp cast({:setup, _manager, _result, _again?}, %{answered?: true} = agent),
    do: {:noreply, agent}

  defp cast({:setup, _manager, {:ok, setup}, _again?}, agent) do
    # Whoever waits for init doesn't wait for the Tape.
    if agent.waiter, do: send(agent.waiter, {agent.waiter, :ok})
    {:noreply, %{agent | initial: setup.state, answered?: true, set_up?: true}}
  end

  # A Session that never worked ends. One that did stays, and asks again.
  defp cast({:setup, manager, {:error, reason}, again?}, agent) do
    if agent.set_up? or again?,
      do: GenServer.cast(manager, :retry),
      else: give_up(agent, reason)

    {:noreply, agent}
  end

  # Its plugins can't be had with the last try either.
  defp cast({:give_up, reason}, agent), do: {:noreply, session_failed(agent, reason)}

  # From a line, or a manager of plugins, that couldn't read or write.
  defp cast({:storage_failed, reason}, agent), do: {:noreply, down(agent, reason)}

  # From the branch.

  defp cast({:branch, branch, pid}, agent) do
    # One that is replaced before its end was heard of.
    agent = if agent.lines[branch], do: line_down(agent, branch, :restarted), else: agent
    agent = put_in(agent.lines[branch], {pid, Process.monitor(pid)})

    mine? = &match?({^branch, _ref, _request}, &1)
    mine = :queue.filter(mine?, agent.held)
    held = :queue.filter(&(not mine?.(&1)), agent.held)

    Enum.each(:queue.to_list(mine), fn {_branch, ref, request} ->
      forward(pid, ref, request)
    end)

    {:noreply, %{agent | held: held}}
  end

  defp cast({:reply, ref, reply}, agent) do
    {handed_by, handed} = Map.pop(agent.handed, ref)
    with {from, _branch} <- handed_by, do: GenServer.reply(from, reply)
    {:noreply, %{agent | handed: handed}}
  end

  defp cast({:write, branch, ref, tip, entries}, agent),
    do: {:noreply, job(agent, {:write, branch, ref, tip, entries})}

  defp cast({:position, branch, ref}, agent),
    do: {:noreply, next(%{agent | positions: [{branch, ref} | agent.positions]})}

  # What a line read ends elsewhere, so the index is out of date.
  defp cast({:not_the_end, position}, agent) do
    if agent.index != nil and agent.index.position != position,
      do: {:noreply, %{agent | index: nil}},
      else: {:noreply, agent}
  end

  defp cast({:notice, branch, notice}, agent) do
    notify(agent, branch, notice)
    {:noreply, agent}
  end

  defp cast({:close_output, key}, agent) do
    index = agent.index && Index.close(agent.index, key)
    {:noreply, %{agent | index: index}}
  end

  defp info({TapeWriter, :at_work, writer}, agent),
    do: {:noreply, %{agent | limits: Limits.at_work(agent.limits, writer)}}

  defp info({TapeWriter, :idle, _writer}, agent),
    do: {:noreply, %{agent | limits: Limits.idle(agent.limits)}}

  defp info({:timeout, timer, Limits}, agent),
    do: {:noreply, %{agent | limits: Limits.expired(agent.limits, timer)}}

  # The pause of the storage may be over.
  defp info(:next, agent), do: {:noreply, next(agent)}

  defp info({:DOWN, monitor, :process, _pid, reason} = message, agent) do
    case Enum.find(agent.lines, &match?({_branch, {_pid, ^monitor}}, &1)) do
      {branch, _line} -> {:noreply, line_down(agent, branch, Crash.without_args(reason))}
      nil -> answered(message, agent)
    end
  end

  defp info(message, agent), do: answered(message, agent)

  defp answered(message, agent) do
    case Requests.answer(agent.requests, message) do
      {:ok, :job, answer, requests} ->
        busy = agent.busy
        agent = %{agent | requests: requests, busy: nil}
        {:noreply, next(done(agent, busy, timed_out(agent.limits, answer)))}

      :none ->
        {:noreply, gone(agent, message)}
    end
  end

  # Of a subscriber. That of a request has been taken as its answer before.
  defp gone(agent, {:DOWN, _monitor, :process, pid, _reason}),
    do: %{agent | subscribers: Subscribers.remove(agent.subscribers, pid)}

  defp gone(agent, _late), do: agent

  # For the log, if this process breaks. The state holds the options of the plugins,
  # and a message may be entries, or a result that no plugin has checked.
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, agent} -> {:state, outline(agent)}
      {:message, _message} -> {:message, :hidden}
      {:log, _events} -> {:log, []}
      {:reason, reason} -> {:reason, Crash.without_args(reason)}
    end)
  end

  defp outline(%{index: nil} = agent),
    do: %{session_id: agent.initial.session.id, position: :rebuilding}

  defp outline(%{index: index} = agent) do
    %{
      session_id: agent.initial.session.id,
      position: index.position,
      open_calls: MapSet.to_list(index.open)
    }
  end

  defp timed_out(%{expired?: true}, {:error, _killed}), do: {:error, :storage_timeout}
  defp timed_out(_limits, answer), do: answer

  # Who is still there hears of it before that ends. Once is enough, also if more goes
  # wrong while it does.
  defp session_failed(%{given_up?: true} = agent, _reason), do: agent

  defp session_failed(agent, reason) do
    Logger.error("the shifu Session #{agent.initial.session.id} is given up: #{inspect(reason)}")

    notify(agent, nil, {:session_failed, reason})
    give_up(agent, reason)
    %{agent | given_up?: true}
  end

  # The lines try again and again. This process knows of all of them, so it is the one
  # that says when it is enough. A group that was written shows that it works again, and
  # so does a while without an error, not counting how long one request may take.
  defp down(agent, reason) do
    now = System.monotonic_time(:millisecond)

    since =
      case agent.down do
        {since, last} -> if now - last < quiet(agent.limits.timeout), do: since, else: now
        nil -> now
      end

    agent = %{agent | down: {since, now}}
    if now - since >= @given_up_after, do: session_failed(agent, {:storage, reason}), else: agent
  end

  defp quiet(:infinity), do: @quiet
  defp quiet(timeout), do: @quiet + timeout

  defp give_up(agent, reason) do
    if agent.waiter, do: send(agent.waiter, {agent.waiter, {:error, reason}})
    # A supervisor can't stop while its child is what stops it.
    session = Names.whereis({:session, agent.initial.session.id})
    {:ok, _pid} = Task.start(Supervisor, :stop, [session, :shutdown])
  end

  # The lines

  defp notify(agent, nil, notice),
    do: :ok = Subscribers.send_notice(agent.subscribers, notice)

  defp notify(agent, branch, notice),
    do: :ok = Subscribers.send_branch_notice(agent.subscribers, branch, notice)

  defp hand_over(agent, branch, request, from) do
    ref = make_ref()
    agent = put_in(agent.handed[ref], {from, branch})

    case agent.lines do
      %{^branch => {pid, _monitor}} ->
        forward(pid, ref, request)
        agent

      _not_yet ->
        %{agent | held: :queue.in({branch, ref, request}, agent.held)}
    end
  end

  defp forward(pid, ref, request), do: :ok = GenServer.cast(pid, {:request, ref, request})

  # A request for a branch, once it is clear what that is.
  defp route(agent, branch, request, from) do
    case agent.index.lines.branches do
      %{^branch => :open} ->
        hand_over(agent, branch, request, from)

      %{^branch => :finished} ->
        GenServer.reply(from, finished(agent.index, request))
        agent

      _no_such_one ->
        GenServer.reply(from, {:error, {:no_such_branch, branch}})
        agent
    end
  end

  # What was written before it finished needn't be refused when it is sent again.
  defp finished(index, {op, entry}) when op in [:take, :start] do
    if is_map_key(index.ids, Session.id_key(entry)),
      do: :ok,
      else: {:rejected, :branch_finished}
  end

  defp finished(_index, _request), do: {:rejected, :branch_finished}

  # What it handed over and wasn't written yet is dropped. What is being written goes on.
  defp line_down(agent, branch, reason) do
    {{_pid, monitor}, lines} = Map.pop!(agent.lines, branch)
    Process.demonitor(monitor, [:flush])

    {mine, handed} =
      Enum.split_with(agent.handed, fn {_ref, {_from, line}} -> line == branch end)

    Enum.each(mine, fn {_ref, {from, _line}} -> GenServer.reply(from, {:error, reason}) end)
    jobs = :queue.filter(&(not match?({:write, ^branch, _ref, _tip, _entries}, &1)), agent.jobs)

    %{
      agent
      | lines: lines,
        handed: Map.new(handed),
        held: :queue.filter(&(not match?({^branch, _ref, _request}, &1)), agent.held),
        jobs: jobs,
        positions: Enum.reject(agent.positions, &match?({^branch, _ref}, &1))
    }
  end

  # What waits for a branch that is finished now gets its answer.
  defp refuse_finished(agent) do
    finished? = fn {branch, _ref, _request} -> agent.index.lines.branches[branch] == :finished end
    {gone, held} = agent.held |> :queue.to_list() |> Enum.split_with(finished?)

    handed =
      Enum.reduce(gone, agent.handed, fn {_branch, ref, request}, handed ->
        {{from, _line}, handed} = Map.pop!(handed, ref)
        GenServer.reply(from, finished(agent.index, request))
        handed
      end)

    %{agent | held: :queue.from_list(held), handed: handed}
  end

  # One that is gone by now doesn't care, and another one doesn't know the reference.
  defp answer_line(agent, branch, ref, answer) do
    with %{^branch => {pid, _monitor}} <- agent.lines, do: send(pid, {__MODULE__, ref, answer})
    :ok
  end

  # Every line but `writer` hears of what is written.
  defp pass_on(agent, writer, entries) do
    for {branch, {pid, _monitor}} <- agent.lines,
        branch != writer,
        do: send(pid, {__MODULE__, :entries, entries})

    :ok
  end

  # The Tape, one request at a time

  defp job(agent, job), do: next(%{agent | jobs: :queue.in(job, agent.jobs)})

  # Subscribers that are behind come first, then the lines that ask for the
  # position, then what waits in line.
  defp next(%{busy: nil} = agent) do
    cond do
      behind = behind(agent) -> read(agent, behind, nil)
      agent.positions != [] and Limits.pause(agent.limits) == 0 -> position(agent)
      true -> take(agent)
    end
  end

  defp next(agent), do: agent

  defp take(agent) do
    case :queue.out(agent.jobs) do
      {{:value, job}, jobs} -> %{agent | jobs: jobs} |> start(job) |> next()
      {:empty, _jobs} -> look_after_pause(agent)
    end
  end

  defp look_after_pause(%{positions: []} = agent), do: agent

  defp look_after_pause(agent) do
    Process.send_after(self(), :next, Limits.pause(agent.limits))
    agent
  end

  defp position(%{index: nil} = agent), do: ask(agent, {:index, agent.initial}, :index)

  defp position(agent) do
    Enum.each(agent.positions, fn {branch, ref} ->
      answer_line(agent, branch, ref, {:position, agent.index.position})
    end)

    next(%{agent | positions: []})
  end

  defp start(agent, {:subscribe, pid, position, from}) do
    agent = %{agent | subscribers: Subscribers.add(agent.subscribers, pid, position)}

    case behind(agent) do
      nil ->
        GenServer.reply(from, :ok)
        agent

      behind ->
        read(agent, behind, from)
    end
  end

  # The index is needed first, then it is this one's turn.
  defp start(%{index: nil} = agent, {:route, _branch, _request, _from} = job) do
    agent = %{agent | jobs: :queue.in_r(job, agent.jobs)}
    ask(agent, {:index, agent.initial}, :index)
  end

  defp start(agent, {:route, branch, request, from}), do: route(agent, branch, request, from)

  defp start(%{index: nil} = agent, {:write, branch, ref, _tip, _entries}) do
    answer_line(agent, branch, ref, {:error, :rebuilding})
    agent
  end

  # Another line may have written meanwhile, which is fine unless it has used an ID
  # that the group has too.
  defp start(%{index: index} = agent, {:write, branch, ref, tip, entries}) do
    # One of a branch that is finished is about to end, and may not leave a call open.
    if index.lines.branches[branch] != :finished and Lines.tip(index.lines, branch) == tip and
         not Enum.any?(entries, &used?(index, &1)) do
      entries =
        entries
        |> Enum.with_index(index.position + 1)
        |> Enum.map(fn {entry, position} -> %{entry | position: position} end)

      ask(agent, {:append, index.position, entries}, {:write, branch, ref, entries})
    else
      answer_line(agent, branch, ref, {:stale, index.position})
      agent
    end
  end

  defp used?(index, entry) do
    key = Session.id_key(entry)
    key != nil and is_map_key(index.ids, key)
  end

  defp behind(%{index: nil}), do: nil
  defp behind(agent), do: Subscribers.behind(agent.subscribers, agent.index.position)

  defp read(agent, from, subscriber), do: ask(agent, {:read, from}, {:read, subscriber})

  defp ask(agent, request, busy),
    do: %{agent | requests: Requests.ask(agent.requests, request, :job), busy: busy}

  # The subscribers get the entries before the lines hear that they are written.
  defp done(agent, {:write, branch, ref, entries}, :ok) do
    # The numbers as the Tape has them now.
    {entries, _lines} = Lines.fill(agent.index.lines, entries)
    subscribers = Subscribers.send_entries(agent.subscribers, entries)
    agent = %{agent | subscribers: subscribers, index: Index.add(agent.index, entries)}
    pass_on(agent, branch, entries)
    answer_line(agent, branch, ref, {:ok, hd(entries).position})
    refuse_finished(%{agent | down: nil})
  end

  # They may be on the Tape in spite of the error.
  defp done(agent, {:write, branch, ref, _entries}, {:error, reason}) do
    answer_line(agent, branch, ref, {:error, reason})

    for {line, {pid, _monitor}} <- agent.lines,
        line != branch,
        do: GenServer.cast(pid, {:storage_failed, reason})

    down(%{agent | index: nil}, reason)
  end

  # The index was forgotten meanwhile, so nobody can number them. The subscriber is
  # still behind, and gets them once it is there again.
  defp done(%{index: nil} = agent, {:read, from}, {:ok, _entries}) do
    if from, do: GenServer.reply(from, :ok)
    agent
  end

  defp done(agent, {:read, from}, {:ok, entries}) do
    {entries, _lines} = Lines.fill(agent.index.lines, entries)
    subscribers = Subscribers.send_entries(agent.subscribers, entries)
    if from, do: GenServer.reply(from, :ok)
    %{agent | subscribers: subscribers}
  end

  # The subscriber gets its entries once the Tape can be read again.
  defp done(agent, {:read, from}, {:error, reason}) do
    if from, do: GenServer.reply(from, :ok)
    failed(%{agent | index: nil}, reason)
  end

  defp done(agent, :index, {:ok, index}), do: refuse_finished(%{agent | index: index})
  defp done(agent, :index, {:error, reason}), do: failed(agent, reason)

  # A line that waits for the position hears it there, any other one has to learn
  # that the storage doesn't work. So does who asked for a branch.
  defp failed(agent, reason) do
    waiting = Map.new(agent.positions)

    for {branch, {pid, _monitor}} <- agent.lines do
      case waiting do
        %{^branch => ref} -> answer_line(agent, branch, ref, {:error, reason})
        _not_waiting -> GenServer.cast(pid, {:storage_failed, reason})
      end
    end

    {routed, jobs} =
      agent.jobs
      |> :queue.to_list()
      |> Enum.split_with(&match?({:route, _branch, _request, _from}, &1))

    Enum.each(routed, fn {:route, _branch, _request, from} ->
      GenServer.reply(from, {:error, reason})
    end)

    down(%{agent | positions: [], jobs: :queue.from_list(jobs)}, reason)
  end
end
