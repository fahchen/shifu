defmodule Shifu.Kernel.Agent do
  @moduledoc """
  The process an application talks to, and where everybody hears of what is written.

  What comes from outside it hands to the `Shifu.Kernel.Thread` that holds the line, and
  that one decides what happens and writes it. Then this process is told, and sends it to the
  subscribers and to the other lines. It holds only the `Shifu.Kernel.Index` of the Tape
  and who follows.

  It never waits for another process inside a function, and none of the code of
  plugins and tools runs here, so it always answers.

  ## The lines

  The main line and every fork are each held by a `Shifu.Kernel.Thread` of their own. One
  says hello to the agent, which then forwards what it gets for that line. Until one
  has, that waits here. If it goes down, whatever was handed to it and not answered
  fails at once: nobody else knows about it.

  What a request is for is in it: `{:on, name, request}` is for a fork.

  ## The Tape

  Each line tells where it is once it has read the Tape, and what it has written after that.
  So this process hears of the entries of a line in their order. The first line that has read
  the Tape also says which lines there are. If something is missing, such as what a line
  wrote right before it broke, or what a subscriber hasn't seen, a task reads it, and what
  arrives meanwhile waits for that.

  The lines try again by themselves if the storage fails. If that goes on for a minute, this
  process tells the subscribers `{:session_failed, reason}` and has the whole Session end. It
  does the same if the main line can't get its plugins to work.
  """

  use GenServer
  use TypedStructor

  require Logger

  alias Shifu.Entry
  alias Shifu.Kernel.Crash
  alias Shifu.Kernel.Index
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Storage
  alias Shifu.Kernel.Subscribers
  alias Shifu.Tape

  @typep job ::
           {:heard, Entry.line(), non_neg_integer(), [Entry.t()]}
           | {:subscribe, pid(), Subscribers.seen(), :start | :now, GenServer.from()}
           | {:route, String.t(), term(), GenServer.from()}

  # In milliseconds. The storage has worked again if nothing failed for so long, not
  # counting how long one request may take.
  @quiet 15_000
  # Then a Session whose storage doesn't work is given up.
  @given_up_after 60_000
  # After a read that didn't work.
  @read_again 100

  @main Lines.main()

  typed_structor do
    @typedoc """
      * `waiter` - who waits until the plugins have said what they bring
      * `worked` - whether they have at least once, which the next agent has to know, too
      * `lines` - the process of each line that said hello last, and its monitor
      * `handed` - who waits for the answer to each request, and of which line
      * `held` - requests that wait for the process of their line
      * `index` - of the Tape, `nil` until a line has read that
      * `jobs` - what waits for the index, or until the Tape is read
      * `reading` - the task that reads the Tape, or `:pause` after that has failed
      * `askers` - who waits until every subscriber is up to date
      * `down` - since when the storage doesn't work, and when it failed last, in
        monotonic milliseconds
      * `given_up?` - this process has the Session end
      * `request_timeout` - how long the storage may take for one request
    """

    field :session_id, String.t(), enforce: true
    field :tape, Tape.t(), enforce: true
    field :waiter, reference()
    field :worked, :atomics.atomics_ref(), enforce: true
    field :lines, %{optional(Entry.line()) => {pid(), reference()}}, default: %{}

    field :handed, %{optional(reference()) => {GenServer.from(), Entry.line()}}, default: %{}

    field :held, :queue.queue({Entry.line(), reference(), term()}), default: :queue.new()
    field :subscribers, Subscribers.t(), enforce: true
    field :index, Index.t()
    field :jobs, :queue.queue(job()), default: :queue.new()
    field :reading, reference() | :pause
    field :askers, [GenServer.from()], default: []
    field :down, {integer(), integer()}
    field :given_up?, boolean(), default: false
    field :request_timeout, timeout(), enforce: true
  end

  @doc """
  Starts the process.

    * `:id` - of the Session
    * `:tape` - where the entries are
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

    agent = %__MODULE__{
      session_id: session_id,
      tape: Keyword.fetch!(opts, :tape),
      waiter: opts[:waiter],
      worked: Keyword.fetch!(opts, :worked),
      subscribers: Subscribers.new(session_id),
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

  # A stop never waits for the Tape, which may be out of reach. A tool that is about to be
  # out of time doesn't either.
  defp call({:on, line, request}, from, agent)
       when is_map_key(agent.lines, line) and elem(request, 0) in [:stop, :set_timeout],
       do: {:noreply, hand_over(agent, line, request, from)}

  # Whether there is such a fork is on the Tape.
  defp call({:on, line, request}, from, agent),
    do: {:noreply, job(agent, {:route, line, request, from})}

  defp call(request, from, agent), do: {:noreply, hand_over(agent, @main, request, from)}

  # From the main line, about its plugins.

  # Once they have said what they bring. Whoever waits for `init` doesn't wait for the Tape.
  defp cast(:set_up, agent) do
    if agent.waiter, do: send(agent.waiter, {agent.waiter, :ok})
    :ok = :atomics.put(agent.worked, 1, 1)
    {:noreply, %{agent | waiter: nil}}
  end

  # A Session that never worked ends. One that did stays, and asks again.
  defp cast({:not_set_up, reason}, agent) do
    if :atomics.get(agent.worked, 1) == 1,
      do: GenServer.cast(Names.via({:thread, agent.session_id}), :retry),
      else: give_up(agent, reason)

    {:noreply, %{agent | waiter: nil}}
  end

  # Its plugins can't be had with the last try either.
  defp cast({:give_up, reason}, agent), do: {:noreply, session_failed(agent, reason)}

  # From a line that couldn't read or write. Without an index nobody can say when what waits
  # for that will have its turn.
  defp cast({:storage_failed, reason}, %{index: nil} = agent),
    do: {:noreply, agent |> turn_away() |> down(reason)}

  defp cast({:storage_failed, reason}, agent), do: {:noreply, down(agent, reason)}

  # From the lines.

  defp cast({:thread, line, pid}, agent) do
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

  # What a line has read. The first one knows all lines, each other one where it is itself.
  defp cast({:loaded, _line, lines}, %{index: nil} = agent),
    do: {:noreply, next(%{agent | index: Index.of(lines)})}

  defp cast({:loaded, line, lines}, agent),
    do: {:noreply, job(agent, {:heard, line, Lines.last(lines, line), []})}

  # What a line has written, and its last number then.
  defp cast({:heard, _line, _number, _entries} = heard, agent), do: {:noreply, job(agent, heard)}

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
      nil -> {:noreply, gone(agent, message)}
    end
  end

  defp info({ref, answer}, %{reading: ref} = agent) do
    Process.demonitor(ref, [:flush])
    {:noreply, have_read(%{agent | reading: nil}, answer)}
  end

  defp info(:read_again, agent), do: {:noreply, next(%{agent | reading: nil})}
  defp info(_late, agent), do: {:noreply, agent}

  # Of a subscriber.
  defp gone(agent, {:DOWN, _monitor, :process, pid, _reason}),
    do: %{agent | subscribers: Subscribers.remove(agent.subscribers, pid)}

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

  defp outline(%{index: index} = agent) do
    %{
      session_id: agent.session_id,
      last: index && index.lines.last,
      open_calls: index && Map.keys(index.open)
    }
  end

  # Who is still there hears of it before that ends. Once is enough, also if more goes
  # wrong while it does.
  defp session_failed(%{given_up?: true} = agent, _reason), do: agent

  defp session_failed(agent, reason) do
    Logger.error("the shifu Session #{agent.session_id} is given up: #{inspect(reason)}")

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
    session = Names.whereis({:session, agent.session_id})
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

  # What was handed to it, nobody else knows of.
  defp line_down(agent, line, reason) do
    {{_pid, monitor}, lines} = Map.pop!(agent.lines, line)
    Process.demonitor(monitor, [:flush])

    {mine, handed} =
      Enum.split_with(agent.handed, &match?({_ref, {_from, ^line}}, &1))

    Enum.each(mine, fn {_ref, {from, _line}} -> GenServer.reply(from, {:error, reason}) end)

    %{
      agent
      | lines: lines,
        handed: Map.new(handed),
        held: :queue.filter(&(not match?({^line, _ref, _request}, &1)), agent.held)
    }
  end

  # What waits for a fork that is finished now gets its answer.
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

  # What is written, or was found on the Tape. Every other line hears of it.
  defp pass_on(agent, entries) do
    for {line, {pid, _monitor}} <- agent.lines,
        others = Enum.reject(entries, &(&1.line == line)),
        others != [],
        do: send(pid, {__MODULE__, :entries, others})

    :ok
  end

  # What arrives, in its order

  # Whoever follows from an entry on needs no index for that.
  defp job(%{index: nil} = agent, {:subscribe, _pid, _seen, :start, _from} = job),
    do: turn_away(job, agent)

  defp job(agent, job), do: next(%{agent | jobs: :queue.in(job, agent.jobs)})

  # Subscribers that are behind come first, then what waits in line.
  defp next(%{index: %Index{}, reading: nil} = agent) do
    case Subscribers.behind(agent.subscribers, agent.index.lines.last) do
      nil -> take(up_to_date(agent))
      seen -> read(agent, seen)
    end
  end

  defp next(agent), do: agent

  defp up_to_date(agent) do
    Enum.each(agent.askers, &GenServer.reply(&1, :ok))
    %{agent | askers: []}
  end

  defp take(agent) do
    case :queue.out(agent.jobs) do
      {{:value, job}, jobs} -> %{agent | jobs: jobs} |> work(job) |> next()
      {:empty, _jobs} -> agent
    end
  end

  defp work(agent, {:route, line, request, from}), do: route(agent, line, request, from)

  defp work(agent, {:subscribe, pid, seen, others, from}) do
    seen = if others == :now, do: Map.merge(agent.index.lines.last, seen), else: seen
    subscribers = Subscribers.add(agent.subscribers, pid, seen)
    %{agent | subscribers: subscribers, askers: [from | agent.askers]}
  end

  defp work(agent, {:heard, line, number, entries} = heard) do
    %{last: last} = lines = agent.index.lines
    known = Lines.last(lines, line)

    cond do
      # It was read before the line told of it.
      known >= number ->
        agent

      known + length(entries) == number ->
        subscribers = Subscribers.send_entries(agent.subscribers, entries)
        written(%{agent | subscribers: subscribers, down: nil}, entries)

      # Something is missing. Once that is read, this is known, too.
      true ->
        read(%{agent | jobs: :queue.in_r(heard, agent.jobs)}, last)
    end
  end

  defp written(agent, entries) do
    :ok = pass_on(agent, entries)
    refuse_finished(%{agent | index: Index.add(agent.index, entries)})
  end

  # Reading takes long, so a task does it.
  defp read(%{tape: tape} = agent, seen) do
    %Task{ref: ref} = Task.async(fn -> Crash.private(fn -> Storage.read(tape, seen) end) end)
    %{agent | reading: ref}
  end

  defp have_read(agent, {:ok, entries}) do
    new = Enum.reject(entries, &(&1.number <= Lines.last(agent.index.lines, &1.line)))
    subscribers = Subscribers.send_entries(agent.subscribers, entries)
    next(written(%{agent | subscribers: subscribers}, new))
  end

  # Whoever waits doesn't wait for the Tape to work again. A subscriber gets its entries then.
  defp have_read(agent, {:error, reason}) do
    Process.send_after(self(), :read_again, @read_again)
    %{agent | reading: :pause} |> up_to_date() |> turn_away() |> down(reason)
  end

  defp turn_away(agent) do
    {heard, others} =
      agent.jobs |> :queue.to_list() |> Enum.split_with(&match?({:heard, _line, _to, _new}, &1))

    Enum.reduce(others, %{agent | jobs: :queue.from_list(heard)}, &turn_away/2)
  end

  defp turn_away({:subscribe, pid, seen, :start, from}, agent) do
    GenServer.reply(from, :ok)
    %{agent | subscribers: Subscribers.add(agent.subscribers, pid, seen)}
  end

  # What needs the index.
  defp turn_away(job, agent) do
    GenServer.reply(elem(job, tuple_size(job) - 1), {:error, :storage_down})
    agent
  end
end
