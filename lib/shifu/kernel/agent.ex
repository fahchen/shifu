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

  ## The branch

  A branch says hello to the agent, which then forwards what it gets. Until one
  has, that waits here. If the branch goes down, whatever was handed to it and not
  answered fails at once: nobody else knows about it.

  ## The Tape

  A group is only written if it was computed from the last entry. After any error
  the index is forgotten, and read again when the branch asks for the position.
  `Shifu.Kernel.Limits` ends a writer that takes too long, for whoever asked it.
  """

  use GenServer
  use TypedStructor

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

  @typep job ::
           {:write, reference(), non_neg_integer(), [Entry.t()]}
           | {:subscribe, pid(), Entry.position(), GenServer.from()}

  @typep busy ::
           {:write, reference(), [Entry.t()]} | {:read, GenServer.from() | nil} | :index

  typed_structor do
    @typedoc """
      * `initial` - the state for an empty Tape, which the index is computed with
      * `waiter` - who waits until the plugins have said what they bring
      * `answered?` - they have, to the manager that runs now
      * `set_up?` - they have at least once
      * `branch` - the one that said hello last, `nil` if it is gone
      * `monitor` - of that one
      * `handed` - who waits for the answer to each request of the branch
      * `held` - requests that wait for a branch
      * `index` - of the Tape, `nil` if nobody knows
      * `position_for` - the reference with which the branch asks for the position
      * `busy` - what the writer does for this process
      * `jobs` - what waits for that
    """

    field :initial, State.t(), enforce: true
    field :waiter, reference()
    field :answered?, boolean(), default: false
    field :set_up?, boolean(), default: false
    field :branch, pid()
    field :monitor, reference()
    field :handed, %{optional(reference()) => GenServer.from()}, default: %{}
    field :held, :queue.queue({reference(), term()}), default: :queue.new()
    field :subscribers, Subscribers.t(), enforce: true
    field :index, Index.t()
    field :position_for, reference()
    field :busy, busy()
    field :jobs, :queue.queue(job()), default: :queue.new()
    field :requests, Requests.t(), enforce: true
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

  defp call({:subscribe, pid, position}, from, agent),
    do: {:noreply, job(agent, {:subscribe, pid, position, from})}

  # A call and not a cast, so that a tool goes no faster than this process.
  defp call({:output, call_id, chunk}, _from, agent) do
    if agent.index != nil and Index.open?(agent.index, call_id),
      do: :ok = Subscribers.send_notice(agent.subscribers, {:output, call_id, chunk})

    {:reply, :ok, agent}
  end

  defp call(request, from, agent) do
    ref = make_ref()
    agent = put_in(agent.handed[ref], from)
    {:noreply, hand_over(agent, ref, request)}
  end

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

  # From the branch.

  defp cast({:branch, pid}, agent) do
    # One that is replaced before its end was heard of.
    agent = if agent.branch, do: branch_down(agent, :restarted), else: agent
    agent = %{agent | branch: pid, monitor: Process.monitor(pid)}

    Enum.each(:queue.to_list(agent.held), fn {ref, request} -> forward(agent, ref, request) end)
    {:noreply, %{agent | held: :queue.new()}}
  end

  defp cast({:reply, ref, reply}, agent) do
    {from, handed} = Map.pop(agent.handed, ref)
    if from, do: GenServer.reply(from, reply)
    {:noreply, %{agent | handed: handed}}
  end

  defp cast({:write, ref, base, entries}, agent),
    do: {:noreply, job(agent, {:write, ref, base, entries})}

  defp cast({:position, ref}, agent), do: {:noreply, next(%{agent | position_for: ref})}

  # What the branch read ends elsewhere, so the index is out of date.
  defp cast({:not_the_end, position}, agent) do
    if agent.index != nil and agent.index.position != position,
      do: {:noreply, %{agent | index: nil}},
      else: {:noreply, agent}
  end

  defp cast({:notice, notice}, agent) do
    :ok = Subscribers.send_notice(agent.subscribers, notice)
    {:noreply, agent}
  end

  defp cast({:close_output, call_id}, agent) do
    index = agent.index && Index.close(agent.index, call_id)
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

  defp info({:DOWN, monitor, :process, _pid, reason}, %{monitor: monitor} = agent),
    do: {:noreply, branch_down(agent, Crash.without_args(reason))}

  defp info(message, agent) do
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

  defp give_up(agent, reason) do
    if agent.waiter, do: send(agent.waiter, {agent.waiter, {:error, reason}})
    # A supervisor can't stop while its child is what stops it.
    session = Names.whereis({:session, agent.initial.session.id})
    {:ok, _pid} = Task.start(Supervisor, :stop, [session, :shutdown])
  end

  # The branch

  defp hand_over(%{branch: nil} = agent, ref, request),
    do: %{agent | held: :queue.in({ref, request}, agent.held)}

  defp hand_over(agent, ref, request) do
    forward(agent, ref, request)
    agent
  end

  defp forward(agent, ref, request),
    do: :ok = GenServer.cast(agent.branch, {:request, ref, request})

  # What it handed over and wasn't written yet is dropped. What is being written goes on.
  defp branch_down(agent, reason) do
    Process.demonitor(agent.monitor, [:flush])
    Enum.each(agent.handed, fn {_ref, from} -> GenServer.reply(from, {:error, reason}) end)
    jobs = :queue.filter(&(not match?({:write, _ref, _base, _entries}, &1)), agent.jobs)
    %{agent | branch: nil, monitor: nil, handed: %{}, jobs: jobs, position_for: nil}
  end

  # One that is gone by now doesn't care, and another one doesn't know the reference.
  defp answer_branch(%{branch: nil}, _ref, _answer), do: :ok

  defp answer_branch(agent, ref, answer) do
    send(agent.branch, {__MODULE__, ref, answer})
    :ok
  end

  # The Tape, one request at a time

  defp job(agent, job), do: next(%{agent | jobs: :queue.in(job, agent.jobs)})

  # Subscribers that are behind come first, then the branch that asks for the
  # position, then what waits in line.
  defp next(%{busy: nil} = agent) do
    cond do
      behind = behind(agent) -> read(agent, behind, nil)
      agent.position_for != nil and Limits.pause(agent.limits) == 0 -> position(agent)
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

  defp look_after_pause(%{position_for: nil} = agent), do: agent

  defp look_after_pause(agent) do
    Process.send_after(self(), :next, Limits.pause(agent.limits))
    agent
  end

  defp position(%{index: nil} = agent), do: ask(agent, {:index, agent.initial}, :index)

  defp position(agent) do
    answer_branch(agent, agent.position_for, {:position, agent.index.position})
    next(%{agent | position_for: nil})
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

  defp start(%{index: nil} = agent, {:write, ref, _base, _entries}) do
    answer_branch(agent, ref, {:error, :rebuilding})
    agent
  end

  defp start(%{index: %{position: base}} = agent, {:write, ref, base, entries}),
    do: ask(agent, {:append, base, entries}, {:write, ref, entries})

  defp start(agent, {:write, ref, _base, _entries}) do
    answer_branch(agent, ref, {:stale, agent.index.position})
    agent
  end

  defp behind(%{index: nil}), do: nil
  defp behind(agent), do: Subscribers.behind(agent.subscribers, agent.index.position)

  defp read(agent, from, subscriber), do: ask(agent, {:read, from}, {:read, subscriber})

  defp ask(agent, request, busy),
    do: %{agent | requests: Requests.ask(agent.requests, request, :job), busy: busy}

  # The subscribers get the entries before the branch hears that they are written.
  defp done(agent, {:write, ref, entries}, :ok) do
    subscribers = Subscribers.send_entries(agent.subscribers, entries)
    index = agent.index && Index.add(agent.index, entries)
    answer_branch(agent, ref, :ok)
    %{agent | subscribers: subscribers, index: index}
  end

  # They may be on the Tape in spite of the error.
  defp done(agent, {:write, ref, _entries}, {:error, reason}) do
    answer_branch(agent, ref, {:error, reason})
    %{agent | index: nil}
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

  defp done(agent, :index, {:ok, index}), do: %{agent | index: index}
  defp done(agent, :index, {:error, reason}), do: failed(agent, reason)

  # A branch that waits for the position hears it there, any other one has to learn
  # that the storage doesn't work.
  defp failed(%{position_for: nil} = agent, reason) do
    if agent.branch, do: GenServer.cast(agent.branch, {:storage_failed, reason})
    agent
  end

  defp failed(agent, reason) do
    answer_branch(agent, agent.position_for, {:error, reason})
    %{agent | position_for: nil}
  end
end
