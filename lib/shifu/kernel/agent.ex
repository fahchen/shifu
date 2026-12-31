defmodule Shifu.Kernel.Agent do
  @moduledoc """
  The process an application talks to, and the only one to write to the Tape of a
  Session.

  It coordinates the Session: what comes from outside it hands to the
  `Shifu.Kernel.Branch`, which holds the Session and decides what happens. The agent
  orders what is written, gives it to the `Shifu.Kernel.TapeWriter` one group at a
  time, and sends it to the subscribers before the line hears of it. It holds only
  the `Shifu.Kernel.Index` of the Tape and who follows.

  It never waits for another process inside a function, and none of the code of
  plugins and tools runs here, so it always answers.

  ## The lines

  The main line and every fork are each held by a `Shifu.Kernel.Branch` of their own. One
  says hello to the agent, which then forwards what it gets for that line. Until one
  has, that waits here. If it goes down, whatever was handed to it and not answered
  fails at once: nobody else knows about it.

  What a request is for is in it: `{:on, name, request}` is for a fork.

  ## The Tape

  A group is only written if it was computed from the last entry of its line. The
  agent sends it to every other line before it answers the one that wrote. So each line
  hears of all entries. After any error the index is forgotten, and read again when
  a line asks for its number.

  The lines try again by themselves. If that goes on for a minute, this process tells
  the subscribers `{:session_failed, reason}` and has the whole Session end. It does the
  same if the main line can't get its plugins to work.
  """

  use GenServer
  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Config
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Index
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Requests
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Subscribers

  @typep job ::
           {:write, Entry.line(), reference(), non_neg_integer(), [Entry.t()]}
           | {:subscribe, pid(), Subscribers.seen(), :start | :now, GenServer.from()}
           | {:route, String.t(), term(), GenServer.from()}

  @typep busy ::
           {:write, Entry.line(), reference(), [Entry.t()]}
           | {:read, GenServer.from() | nil}
           | :index

  # In milliseconds. The storage has worked again if nothing failed for so long, not
  # counting how long one request may take.
  @quiet 15_000
  # Then a Session whose storage doesn't work is given up.
  @given_up_after 60_000

  @main Lines.main()

  typed_structor do
    @typedoc """
      * `initial` - the state for an empty Tape, which the index is computed with
      * `waiter` - who waits until the plugins have said what they bring
      * `worked` - whether they have at least once, which the next agent has to know, too
      * `lines` - the process of each line that said hello last, and its monitor
      * `handed` - who waits for the answer to each request, and of which line
      * `held` - requests that wait for the process of their line
      * `index` - of the Tape, `nil` if nobody knows
      * `numbers` - the references with which lines ask for their last number
      * `busy` - what the writer does for this process
      * `jobs` - what waits for that
      * `down` - since when the storage doesn't work, and when it failed last, in
        monotonic milliseconds
      * `given_up?` - this process has the Session end
      * `request_timeout` - how long the storage may take for one request
    """

    field :initial, State.t(), enforce: true
    field :waiter, reference()
    field :worked, :atomics.atomics_ref(), enforce: true
    field :lines, %{optional(Entry.line()) => {pid(), reference()}}, default: %{}

    field :handed, %{optional(reference()) => {GenServer.from(), Entry.line()}}, default: %{}

    field :held, :queue.queue({Entry.line(), reference(), term()}), default: :queue.new()
    field :subscribers, Subscribers.t(), enforce: true
    field :index, Index.t()
    field :numbers, [{Entry.line(), reference()}], default: []
    field :busy, busy()
    field :jobs, :queue.queue(job()), default: :queue.new()
    field :requests, Requests.t(), enforce: true
    field :down, {integer(), integer()}
    field :given_up?, boolean(), default: false
    field :request_timeout, timeout(), enforce: true
  end

  @doc """
  Starts the process.

    * `:id` - of the Session
    * `:request_timeout` - how many milliseconds the storage may take for one request
    * `:waiter` - an alias that is told how asking the plugins went
    * `:worked` - an `:atomics` with a 0, which outlives this process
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
    # Until the main line says which there are.
    {:ok, config} = Config.new([])

    agent = %__MODULE__{
      initial: State.new(config, session_id, %{}),
      waiter: opts[:waiter],
      worked: Keyword.fetch!(opts, :worked),
      subscribers: Subscribers.new(session_id),
      requests: Requests.new(session_id),
      request_timeout: Keyword.fetch!(opts, :request_timeout)
    }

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

  defp call(:forks, _from, %{index: index} = agent) do
    open = if index, do: for({name, :open} <- index.lines.forks, do: name), else: []
    {:reply, Enum.sort(open), agent}
  end

  # With `:now` it wants of the lines that aren't in `seen` only what comes from now on.
  defp call({:subscribe, pid, seen, others}, from, agent),
    do: {:noreply, job(agent, {:subscribe, pid, seen, others, from})}

  # A call and not a cast, so that a tool goes no faster than this process.
  defp call({:output, {line, _number} = call_id, try, piece}, _from, agent) do
    if agent.index != nil and Index.shown?(agent.index, call_id, try),
      do: notify(agent, line, {:output, call_id, piece})

    {:reply, :ok, agent}
  end

  # A stop never waits: not for the Tape, which may be out of reach, nor for what is
  # being written. A tool that is about to be out of time doesn't either.
  defp call({:on, line, request}, from, agent)
       when is_map_key(agent.lines, line) and elem(request, 0) in [:stop, :set_timeout],
       do: {:noreply, hand_over(agent, line, request, from)}

  # Whether there is such a fork is on the Tape.
  defp call({:on, line, request}, from, agent),
    do: {:noreply, job(agent, {:route, line, request, from})}

  defp call(request, from, agent), do: {:noreply, hand_over(agent, @main, request, from)}

  # From the main line, about its plugins.

  # Once they have said what they bring, and after each change. The index is computed with
  # what a snapshot was made with. Whoever waits for `init` doesn't wait for the Tape.
  defp cast({:setup, initial}, agent) do
    if agent.waiter, do: send(agent.waiter, {agent.waiter, :ok})
    :ok = :atomics.put(agent.worked, 1, 1)
    {:noreply, %{agent | initial: initial, waiter: nil}}
  end

  # A Session that never worked ends. One that did stays, and asks again.
  defp cast({:not_set_up, reason}, agent) do
    if :atomics.get(agent.worked, 1) == 1,
      do: GenServer.cast(Names.via({:branch, agent.initial.session.id}), :retry),
      else: give_up(agent, reason)

    {:noreply, %{agent | waiter: nil}}
  end

  # Its plugins can't be had with the last try either.
  defp cast({:give_up, reason}, agent), do: {:noreply, session_failed(agent, reason)}

  # From a line that couldn't read or write.
  defp cast({:storage_failed, reason}, agent), do: {:noreply, down(agent, reason)}

  # From the lines.

  defp cast({:branch, line, pid}, agent) do
    # One that is replaced before its end was heard of.
    agent = if agent.lines[line], do: line_down(agent, line, :restarted), else: agent
    index = agent.index && Index.again(agent.index, line)
    agent = put_in(%{agent | index: index}.lines[line], {pid, Process.monitor(pid)})

    mine? = &match?({^line, _ref, _request}, &1)
    mine = :queue.filter(mine?, agent.held)
    held = :queue.filter(&(not mine?.(&1)), agent.held)

    Enum.each(:queue.to_list(mine), fn {_line, ref, request} ->
      forward(pid, ref, request)
    end)

    {:noreply, %{agent | held: held}}
  end

  defp cast({:reply, ref, reply}, agent) do
    {handed_by, handed} = Map.pop(agent.handed, ref)
    with {from, _line} <- handed_by, do: GenServer.reply(from, reply)
    {:noreply, %{agent | handed: handed}}
  end

  defp cast({:write, line, ref, last, entries}, agent),
    do: {:noreply, job(agent, {:write, line, ref, last, entries})}

  defp cast({:number, line, ref}, agent),
    do: {:noreply, next(%{agent | numbers: [{line, ref} | agent.numbers]})}

  # What a line read ends elsewhere, so the index is out of date.
  defp cast({:not_the_end, line, number}, agent) do
    if agent.index != nil and Lines.last(agent.index.lines, line) != number,
      do: {:noreply, %{agent | index: nil}},
      else: {:noreply, agent}
  end

  defp cast({:notice, line, notice}, agent) do
    notify(agent, line, notice)
    {:noreply, agent}
  end

  # From the process of a plugin. What the tries before show from now on is too late.
  defp cast({:retrying, {line, _number} = call_id, try, reason}, agent) do
    notify(agent, line, {:retrying, call_id, reason})
    index = agent.index && Index.retrying(agent.index, call_id, try)
    {:noreply, %{agent | index: index}}
  end

  defp cast({:close_output, call_id}, agent) do
    index = agent.index && Index.close(agent.index, call_id)
    {:noreply, %{agent | index: index}}
  end

  defp info({:DOWN, monitor, :process, _pid, reason} = message, agent) do
    case Enum.find(agent.lines, &match?({_line, {_pid, ^monitor}}, &1)) do
      {line, _line} -> {:noreply, line_down(agent, line, Crash.without_args(reason))}
      nil -> answered(message, agent)
    end
  end

  defp info(message, agent), do: answered(message, agent)

  defp answered(message, agent) do
    case Requests.answer(agent.requests, message) do
      {:ok, :job, answer, requests} ->
        busy = agent.busy
        agent = %{agent | requests: requests, busy: nil}
        {:noreply, next(done(agent, busy, answer))}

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
    do: %{session_id: agent.initial.session.id, last: :rebuilding}

  defp outline(%{index: index} = agent) do
    %{
      session_id: agent.initial.session.id,
      last: index.lines.last,
      open_calls: Map.keys(index.open)
    }
  end

  # Who is still there hears of it before that ends. Once is enough, also if more goes
  # wrong while it does.
  defp session_failed(%{given_up?: true} = agent, _reason), do: agent

  defp session_failed(agent, reason) do
    Logger.error("the shifu Session #{agent.initial.session.id} is given up: #{inspect(reason)}")

    notify(agent, @main, {:session_failed, reason})
    give_up(agent, reason)
    %{agent | given_up?: true}
  end

  # The lines try again and again. This process knows of all of them, so it is the one
  # that says when it is enough. A group that was written shows that it works again, and
  # so does a while without an error.
  defp down(agent, reason) do
    now = System.monotonic_time(:millisecond)

    since =
      case agent.down do
        {since, last} -> if now - last < quiet(agent.request_timeout), do: since, else: now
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

  defp notify(agent, @main, notice),
    do: :ok = Subscribers.send_notice(agent.subscribers, notice)

  defp notify(agent, line, notice),
    do: :ok = Subscribers.send_fork_notice(agent.subscribers, line, notice)

  defp hand_over(agent, line, request, from) do
    ref = make_ref()
    agent = put_in(agent.handed[ref], {from, line})

    case agent.lines do
      %{^line => {pid, _monitor}} ->
        forward(pid, ref, request)
        agent

      _not_yet ->
        %{agent | held: :queue.in({line, ref, request}, agent.held)}
    end
  end

  defp forward(pid, ref, request), do: :ok = GenServer.cast(pid, {:request, ref, request})

  # A request for a fork, once it is clear what that is.
  defp route(agent, line, request, from) do
    case agent.index.lines.forks do
      %{^line => :open} ->
        hand_over(agent, line, request, from)

      %{^line => :finished} ->
        GenServer.reply(from, finished(agent.index, line, request))
        agent

      _no_such_one ->
        GenServer.reply(from, {:error, {:no_such_line, line}})
        agent
    end
  end

  # What was written before it finished needn't be refused when it is sent again.
  defp finished(index, line, {op, entry}) when op in [:take, :start],
    do: if(Lines.sent?(index.lines, line, entry), do: :ok, else: {:rejected, :fork_finished})

  defp finished(_index, _line, _request), do: {:rejected, :fork_finished}

  # What it handed over and wasn't written yet is dropped. What is being written goes on.
  defp line_down(agent, line, reason) do
    {{_pid, monitor}, lines} = Map.pop!(agent.lines, line)
    Process.demonitor(monitor, [:flush])

    {mine, handed} =
      Enum.split_with(agent.handed, &match?({_ref, {_from, ^line}}, &1))

    Enum.each(mine, fn {_ref, {from, _line}} -> GenServer.reply(from, {:error, reason}) end)
    jobs = :queue.filter(&(not match?({:write, ^line, _ref, _last, _entries}, &1)), agent.jobs)

    %{
      agent
      | lines: lines,
        handed: Map.new(handed),
        held: :queue.filter(&(not match?({^line, _ref, _request}, &1)), agent.held),
        jobs: jobs,
        numbers: Enum.reject(agent.numbers, &match?({^line, _ref}, &1))
    }
  end

  # What waits for a fork that is finished now gets its answer.
  defp refuse_finished(%{index: nil} = agent), do: agent

  defp refuse_finished(agent) do
    finished? = fn {line, _ref, _request} -> agent.index.lines.forks[line] == :finished end
    {gone, held} = agent.held |> :queue.to_list() |> Enum.split_with(finished?)

    handed =
      Enum.reduce(gone, agent.handed, fn {line, ref, request}, handed ->
        {{from, _line}, handed} = Map.pop!(handed, ref)
        GenServer.reply(from, finished(agent.index, line, request))
        handed
      end)

    %{agent | held: :queue.from_list(held), handed: handed}
  end

  # One that is gone by now doesn't care, and another one doesn't know the reference.
  defp answer_line(agent, line, ref, answer) do
    with %{^line => {pid, _monitor}} <- agent.lines, do: send(pid, {__MODULE__, ref, answer})
    :ok
  end

  # Every line but `writer` hears of what is written.
  defp pass_on(agent, writer, entries) do
    for {line, {pid, _monitor}} <- agent.lines,
        line != writer,
        do: send(pid, {__MODULE__, :entries, entries})

    :ok
  end

  # The Tape, one request at a time

  defp job(agent, job), do: next(%{agent | jobs: :queue.in(job, agent.jobs)})

  # Subscribers that are behind come first, then the lines that ask for their number,
  # then what waits in line.
  defp next(%{busy: nil} = agent) do
    cond do
      behind = behind(agent) -> read(agent, behind, nil)
      agent.numbers != [] -> tell_numbers(agent)
      true -> take(agent)
    end
  end

  defp next(agent), do: agent

  defp take(agent) do
    case :queue.out(agent.jobs) do
      {{:value, job}, jobs} -> %{agent | jobs: jobs} |> start(job) |> next()
      {:empty, _jobs} -> agent
    end
  end

  defp tell_numbers(%{index: nil} = agent), do: ask(agent, {:index, agent.initial}, :index)

  defp tell_numbers(agent) do
    Enum.each(agent.numbers, fn {line, ref} ->
      answer_line(agent, line, ref, {:number, Lines.last(agent.index.lines, line)})
    end)

    next(%{agent | numbers: []})
  end

  # The index is needed first, then it is this one's turn.
  defp start(%{index: nil} = agent, {:route, _line, _request, _from} = job),
    do: with_index(agent, job)

  defp start(%{index: nil} = agent, {:subscribe, _pid, _seen, :now, _from} = job),
    do: with_index(agent, job)

  defp start(agent, {:subscribe, pid, seen, others, from}) do
    seen = if others == :now, do: Map.merge(agent.index.lines.last, seen), else: seen
    agent = %{agent | subscribers: Subscribers.add(agent.subscribers, pid, seen)}

    case behind(agent) do
      nil ->
        GenServer.reply(from, :ok)
        agent

      behind ->
        read(agent, behind, from)
    end
  end

  defp start(agent, {:route, line, request, from}), do: route(agent, line, request, from)

  defp start(%{index: nil} = agent, {:write, line, ref, _last, _entries}) do
    answer_line(agent, line, ref, {:error, :rebuilding})
    agent
  end

  # One of a fork that is finished is about to end, and may not leave a call open.
  defp start(%{index: %{lines: lines}} = agent, {:write, line, ref, last, entries}) do
    if lines.forks[line] != :finished and Lines.last(lines, line) == last do
      ask(agent, {:append, line, last, entries}, {:write, line, ref, entries})
    else
      answer_line(agent, line, ref, :stale)
      agent
    end
  end

  defp with_index(agent, job),
    do: ask(%{agent | jobs: :queue.in_r(job, agent.jobs)}, {:index, agent.initial}, :index)

  defp behind(%{index: nil}), do: nil
  defp behind(agent), do: Subscribers.behind(agent.subscribers, agent.index.lines.last)

  defp read(agent, seen, subscriber), do: ask(agent, {:read, seen}, {:read, subscriber})

  defp ask(agent, request, busy),
    do: %{agent | requests: Requests.ask(agent.requests, request, :job), busy: busy}

  # The subscribers get the entries before the lines hear that they are written.
  defp done(agent, {:write, line, ref, entries}, :ok) do
    subscribers = Subscribers.send_entries(agent.subscribers, entries)
    # A line may have found meanwhile that the index is out of date.
    index = agent.index && Index.add(agent.index, entries)
    agent = %{agent | subscribers: subscribers, index: index}
    pass_on(agent, line, entries)
    answer_line(agent, line, ref, :ok)
    refuse_finished(%{agent | down: nil})
  end

  # They may be on the Tape in spite of the error.
  defp done(agent, {:write, line, ref, _entries}, {:error, reason}) do
    answer_line(agent, line, ref, {:error, reason})

    for {other, {pid, _monitor}} <- agent.lines,
        other != line,
        do: GenServer.cast(pid, {:storage_failed, reason})

    down(%{agent | index: nil}, reason)
  end

  defp done(agent, {:read, from}, {:ok, entries}) do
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

  # A line that waits for its number hears it there, any other one has to learn
  # that the storage doesn't work. So does whoever waits for the index.
  defp failed(agent, reason) do
    waiting = Map.new(agent.numbers)

    for {line, {pid, _monitor}} <- agent.lines do
      case waiting do
        %{^line => ref} -> answer_line(agent, line, ref, {:error, reason})
        _not_waiting -> GenServer.cast(pid, {:storage_failed, reason})
      end
    end

    {need_index, jobs} =
      agent.jobs |> :queue.to_list() |> Enum.split_with(&needs_index?/1)

    Enum.each(need_index, &GenServer.reply(elem(&1, tuple_size(&1) - 1), {:error, reason}))
    down(%{agent | numbers: [], jobs: :queue.from_list(jobs)}, reason)
  end

  defp needs_index?({:route, _line, _request, _from}), do: true
  defp needs_index?({:subscribe, _pid, _seen, others, _from}), do: others == :now
  defp needs_index?({:write, _line, _ref, _last, _entries}), do: false
end
