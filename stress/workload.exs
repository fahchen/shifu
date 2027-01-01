# The Sessions that `faults.exs` and `storage_faults.exs` break, what their users do,
# and what has to hold in the end. Each loads it with `Code.require_file/2`, after
# `support.exs`.

defmodule Stress.Runs do
  @moduledoc """
  What the tools have done, beside the Tape: how often each call ran, and where.
  """

  @doc "Makes the table. The process that calls this owns it."
  @spec new() :: :ok
  def new do
    :ets.new(__MODULE__, [:named_table, :public])
    :ok
  end

  alias Shifu.Entry

  @doc "A call starts to run."
  @spec started(Shifu.Tool.Context.t(), String.t()) :: :ok
  def started(context, tool) do
    key = {context.session_id, context.call_id}
    count = :ets.update_counter(__MODULE__, {:count, key}, 1, {{:count, key}, 0})
    if count > 1 and tool != "again", do: :ets.insert(__MODULE__, {{:again, key}, tool})
    :ets.insert(__MODULE__, {{:run, key}, tool, self(), false})
    :ok
  end

  @doc "Its function returns."
  @spec ended(Shifu.Tool.Context.t()) :: :ok
  def ended(context) do
    key = {context.session_id, context.call_id}
    :ets.update_element(__MODULE__, {:run, key}, {4, true})
    :ok
  end

  @doc "The calls of a Session that have run, as `{call, tool, pid, returned?}`."
  @spec of(String.t()) :: [{Entry.call_id(), String.t(), pid(), boolean()}]
  def of(session_id) do
    spec = [
      {{{:run, {session_id, :"$1"}}, :"$2", :"$3", :"$4"}, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}
    ]

    :ets.select(__MODULE__, spec)
  end

  @doc "The calls of a Session that ran more than once, though their tool doesn't say so."
  @spec again(String.t()) :: [Entry.call_id()]
  def again(session_id),
    do: :ets.select(__MODULE__, [{{{:again, {session_id, :"$1"}}, :_}, [], [:"$1"]}])

  @doc "Somebody asked to move this call to or from the background, which may not happen."
  @spec moved(String.t(), Entry.call_id()) :: :ok
  def moved(session_id, call) do
    :ets.insert(__MODULE__, {{:moved, {session_id, call}}, true})
    :ok
  end

  @doc "Whether that was asked."
  @spec moved?(String.t(), Entry.call_id()) :: boolean()
  def moved?(session_id, call), do: :ets.member(__MODULE__, {:moved, {session_id, call}})

  @doc "Forgets a Session."
  @spec forget(String.t()) :: :ok
  def forget(session_id) do
    for tag <- [:count, :again, :moved],
        do: :ets.match_delete(__MODULE__, {{tag, {session_id, :_}}, :_})

    :ets.match_delete(__MODULE__, {{:run, {session_id, :_}}, :_, :_, :_})
    :ok
  end
end

defmodule Stress.Server do
  @moduledoc """
  A process that a plugin brings along.
  """

  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, nil, opts)

  @impl GenServer
  def init(nil), do: {:ok, 0}

  @impl GenServer
  def handle_call(:ping, _from, count), do: {:reply, count + 1, count + 1}
end

defmodule Stress.Tools do
  @moduledoc """
  A tool of a kind.
  """

  alias Shifu.Tool

  @spec tool(String.t(), (Shifu.Tool.Context.t() -> Tool.result()), keyword()) :: Tool.t()
  def tool(name, run, fields \\ []) do
    tool = %Tool{
      name: name,
      input_schema: %{},
      run: fn _args, context ->
        Stress.Runs.started(context, name)

        try do
          run.(context)
        after
          Stress.Runs.ended(context)
        end
      end
    }

    struct!(tool, fields)
  end
end

defmodule Stress.Procs do
  @moduledoc """
  A plugin with a process, and a tool that asks it.
  """

  use Shifu.Plugin

  alias Shifu.Plugin

  @impl Shifu.Plugin
  def init(thread, opts) do
    key = Keyword.fetch!(opts, :key)

    ping =
      Stress.Tools.tool("ping_#{key}", fn context ->
        {:ok, GenServer.call(Plugin.name(context.thread, key), :ping)}
      end)

    child = Supervisor.child_spec({Stress.Server, name: Plugin.name(thread, key)}, id: key)
    %{tools: [ping], children: [child]}
  end
end

defmodule Stress.Work do
  @moduledoc """
  Brings the other tools, has one call made for each input, and ends the Run.
  """

  use Shifu.Plugin

  alias Shifu.Plugin

  @impl Shifu.Plugin
  def init(_thread, opts) do
    hang = Keyword.fetch!(opts, :hang)

    tools = [
      Stress.Tools.tool("quick", fn context -> {:ok, context.call_id} end),
      Stress.Tools.tool("slow", fn _context ->
        Process.sleep(:rand.uniform(60))
        :ok
      end),
      # Ends by a stop, or after a long while.
      Stress.Tools.tool("hang", fn _context ->
        Process.sleep(hang)
        :ok
      end),
      Stress.Tools.tool("crash", fn _context -> raise "oops" end),
      # Fails half of the time, and is run again, also after a crash of its line.
      Stress.Tools.tool("again", &again/1, max_retries: 2, retry_delay: 20, resend: true),
      Stress.Tools.tool("unsure", fn _context -> {:unknown, :no_answer} end),
      Stress.Tools.tool("set", fn context ->
        {:ok, :set, assigns: %{latest: context.call_id}}
      end),
      %Shifu.Tool{name: "continue", input_schema: %{}, run: :continue},
      %Shifu.Tool{name: "close", input_schema: %{}, run: :close}
    ]

    %{tools: tools, private: %{inputs: [], called: MapSet.new()}}
  end

  defp again(context) do
    Process.sleep(:rand.uniform(60))
    if :rand.uniform(2) == 1, do: {:error, :busy}, else: {:ok, context.call_id}
  end

  @impl Shifu.Plugin
  def apply_entry(session, %{type: :input_received, data: data}) do
    input = {data.input_id, data.content}
    Plugin.put_private(session, :inputs, [input | session.private.inputs])
  end

  def apply_entry(session, %{type: :call_requested, data: %{source: __MODULE__} = data}),
    do: Plugin.put_private(session, :called, MapSet.put(session.private.called, data.args["for"]))

  def apply_entry(session, _entry), do: session

  @impl Shifu.Plugin
  def propose(%{private: private}) do
    # A group that takes a moment can be killed.
    if :rand.uniform(4) == 1, do: Process.sleep(:rand.uniform(10))

    inputs = Enum.reverse(private.inputs)
    waiting = Enum.find(inputs, fn {id, _content} -> id not in private.called end)

    case waiting do
      {id, %{tool: tool, background: background}} ->
        {:ok, [Plugin.call(tool, %{"for" => id}, background: background)]}

      nil ->
        :pass
    end
  end
end

defmodule Stress.Workload do
  @moduledoc """
  What the users of one Session do, and the checks at its end.

  A Session is made of:

    * `:id` and `:tape`, the options of `Shifu.start_session/1`
    * `:memory`, the `Shifu.Tape.Memory` that has its Tape, to read it past the faults
    * `:options` of the script
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Names
  alias Stress.Check
  alias Stress.Runs
  alias Stress.Watchdog

  # So long that a user has to stop it.
  @tools ["quick", "quick", "slow", "slow", "hang", "crash", "again", "again", "unsure", "set"] ++
           ["ping_a", "ping_b"]
  # What may go on for so long, in milliseconds, before the script gives up.
  @patience 30_000

  @doc "The options to start the Session with."
  @spec start_options(map()) :: keyword()
  def start_options(spec) do
    [
      id: spec.id,
      tape: spec.tape,
      plugins: [
        {Stress.Work, hang: spec.options.hang},
        {Stress.Procs, key: :a},
        {Stress.Procs, as: :b, key: :b}
      ],
      snapshot_every: 7,
      max_proposals: :infinity
    ]
  end

  @doc "Starts the Session if it isn't there, as an application does after it was given up."
  @spec ensure(map()) :: :ok
  def ensure(spec) do
    if Names.whereis({:session, spec.id}) == nil do
      case Shifu.start_session(start_options(spec)) do
        {:ok, _session} -> add(:starts, 1)
        {:error, _reason} -> :ok
      end
    end

    :ok
  end

  @doc "Counts for the report."
  @spec add(term(), integer()) :: :ok
  def add(what, count) do
    :ets.update_counter(Stress.Counts, what, count, {what, 0})
    :ok
  end

  @doc "All the counts."
  @spec counts() :: map()
  def counts, do: Map.new(:ets.tab2list(Stress.Counts))

  @doc """
  Lets the users do that many things, on the main line and on the forks that are open.
  Returns the IDs that were answered `:ok`. `stop` is called before each stop, with
  the line and the target.
  """
  @spec play(map(), pos_integer(), (map(), Entry.line(), term() -> :ok)) :: [term()]
  def play(spec, count, stop) do
    ensure(spec)

    Enum.reduce(1..count, [], fn n, acked ->
      ensure(spec)
      Process.sleep(:rand.uniform(spec.options.pause) - 1)

      what =
        pick(
          input: 8,
          call: 2,
          stop: 2,
          background: 1,
          foreground: 1,
          assign: 1,
          rewind: 2,
          fork: 3,
          continue: 4,
          close: 1
        )

      add(what, 1)
      session = spec.id
      done = act(what, spec, session, n, {line(session), stop})
      if :rand.uniform(3) == 1, do: compare(spec, session)
      done ++ acked
    end)
  end

  defp pick(weights) do
    total = Enum.sum(Keyword.values(weights))
    roll = :rand.uniform(total)

    Enum.reduce_while(weights, roll, fn {what, weight}, left ->
      if left <= weight, do: {:halt, what}, else: {:cont, left - weight}
    end)
  end

  # Half of the things are done on a fork, while there is one.
  defp line(session) do
    with %{forks: forks} when map_size(forks) > 0 <- Shifu.status(session),
         1 <- :rand.uniform(2) do
      forks |> Map.keys() |> Enum.random()
    else
      _main -> "main"
    end
  end

  defp on("main"), do: []
  defp on(line), do: [line: line]

  # The status of each line that is up to date against a replay up to where it is.
  defp compare(spec, session) do
    with %{state: :ready} = status <- Shifu.status(session) do
      lines = [{"main", status} | Map.to_list(Map.get(status, :forks, %{}))]
      tree = Check.tree(tape(spec))

      for {line, %{state: :ready, behind: 0} = of_line} <- lines,
          do: compare_line(spec, tree, line, of_line)
    end

    :ok
  end

  defp compare_line(spec, tree, line, status) do
    if problem = Check.differs(tree, status),
      do: broken(spec, "the line #{line} #{problem}")

    add(if(line == "main", do: :main_compared, else: :forks_compared), 1)
  end

  defp work, do: %{tool: Enum.random(@tools), background: :rand.uniform(4) == 1}

  defp act(:input, spec, session, n, {line, _stop}) do
    id = "i#{n}"
    content = work()

    until_answered(spec, {:input, id}, line, fn ->
      Stress.send_and_wait(session, id, content, on(line))
    end)
  end

  defp act(:call, spec, session, n, {line, _stop}) do
    id = "c#{n}"
    tool = Enum.random(@tools)
    opts = [id: id, background: Enum.random([nil, true, false])] ++ on(line)

    until_answered(spec, {:call, id}, line, fn ->
      Stress.push_and_wait(session, {:call, tool, %{}}, opts)
    end)
  end

  # A call of the line, which may be the one of a fork, or its Run.
  defp act(:stop, spec, session, n, {line, stop}) do
    target = Enum.random([:run | open_calls(session, line)])
    stop.(spec, line, target)

    until_answered(spec, {:stop, "s#{n}", line, target}, line, fn ->
      Shifu.stop(session, "s#{n}", target, %{}, on(line))
    end)
  end

  defp act(:background, spec, session, _n, {line, _stop}) do
    with [_first | _more] = calls <- open_calls(session, line) do
      call = Enum.random(calls)
      Runs.moved(spec.id, call)
      Shifu.background(session, call, %{}, on(line))
    end

    []
  end

  defp act(:foreground, spec, session, _n, {line, _stop}) do
    with %{calls: calls} <- Shifu.status(session, on(line)),
         [_first | _more] = calls <- for({id, %{mode: :background}} <- calls, do: id) do
      call = Enum.random(calls)
      Runs.moved(spec.id, call)
      if Shifu.foreground(session, call, on(line)) == :ok, do: add(:moved_to_foreground, 1)
    end

    []
  end

  defp act(:assign, spec, session, n, {line, _stop}) do
    entry = Entry.assigns_changed(%{user: n})

    until_answered(spec, {:entry, "a#{n}"}, line, fn ->
      Shifu.append(session, "a#{n}", entry, on(line))
    end)
  end

  # Half of them once nothing is open, or nearly all would be `:busy`.
  defp act(:rewind, spec, session, n, {line, _stop}) do
    if :rand.uniform(2) == 1, do: idle(spec, session, 1_000)
    target = rewind_target(spec)

    until_answered(spec, {:rewind, "r#{n}"}, line, fn ->
      Shifu.rewind(session, "r#{n}", target, on(line))
    end)
  end

  # Blank or not, with plugins of its own or not, some with a time limit.
  defp act(:fork, spec, session, n, {line, _stop}) do
    opts =
      [id: "f#{n}", background: :rand.uniform(3) != 1] ++
        on(line) ++ from(spec, line) ++ limit() ++ plugins(spec)

    text = work()

    until_answered(spec, {:call, "f#{n}"}, line, fn ->
      {:ok, ref} = Shifu.fork(session, text, opts)
      Shifu.await_reply(ref, 10_000)
    end)
  end

  # By a call of the line that has opened it.
  defp act(:continue, spec, session, n, _on) do
    with_fork(spec, fn fork ->
      args = %{"line" => fork, "task" => work()}
      opts = [id: "g#{n}", background: Enum.random([nil, true, false])] ++ on(above(fork))

      until_answered(spec, {:call, "g#{n}"}, fork, fn ->
        Stress.push_and_wait(session, {:call, "continue", args}, opts)
      end)
    end)
  end

  # By the application, or by a call as well.
  defp act(:close, spec, session, n, _on) do
    with_fork(spec, fn fork ->
      {id, close} = Enum.random([by_application(session, fork), by_call(session, fork, n)])
      until_answered(spec, id, fork, close)
    end)
  end

  defp by_application(session, fork),
    do: {{:close, fork}, fn -> Shifu.close_fork(session, fork) end}

  defp by_call(session, fork, n) do
    call = {:call, "close", %{"line" => fork}}
    opts = [id: "x#{n}"] ++ on(above(fork))
    {{:call, "x#{n}"}, fn -> Stress.push_and_wait(session, call, opts) end}
  end

  # One that was open a moment ago.
  defp with_fork(spec, fun) do
    case open_forks(Check.tree(tape(spec))) do
      [] -> []
      forks -> forks |> Enum.random() |> fun.()
    end
  end

  defp open_forks(tree),
    do: for({line, _tip} <- tree.tips, line != "main", not Check.closed?(tree, line), do: line)

  defp above(fork) do
    case fork |> String.split("/") |> Enum.drop(-1) do
      [] -> "main"
      numbers -> Enum.join(numbers, "/")
    end
  end

  # From the end, from nothing, or from somewhere on the path of the line.
  defp from(spec, line) do
    case :rand.uniform(4) do
      1 ->
        [from: {"main", 0}]

      2 ->
        tree = Check.tree(tape(spec))

        case Check.path(tree, Check.tip(tree, line)) do
          [] -> []
          path -> [from: path |> Enum.random() |> Entry.position()]
        end

      _end ->
        []
    end
  end

  defp limit,
    do: if(:rand.uniform(4) == 1, do: [timeout: :rand.uniform(1_500)], else: [])

  # Shares all, some or none of the processes of the line it is from.
  defp plugins(spec) do
    work = {Stress.Work, hang: spec.options.hang}
    a = {Stress.Procs, key: :a}
    b = {Stress.Procs, as: :b, key: :b}

    case :rand.uniform(8) do
      1 -> [plugins: [work, a]]
      2 -> [plugins: [{Stress.Work, hang: spec.options.hang + 1}, a, b]]
      3 -> [plugins: [work, a, {Stress.Procs, as: :b, key: :c}]]
      _inherited -> []
    end
  end

  # Where the main line has been, or the end of a fork, which is taken over if it is idle.
  defp rewind_target(spec) do
    tape = tape(spec)
    main = for entry <- Map.get(tape, "main", []), do: Entry.position(entry)
    tree = Check.tree(tape)
    forks = for line <- open_forks(tree), do: Check.tip(tree, line)

    if forks != [] and :rand.uniform(4) == 1,
      do: Enum.random(forks),
      else: Enum.random([{"main", 0} | main])
  end

  # The forks that the call which opened them has an outcome of, with it.
  defp ended(tree) do
    entries = Check.entries(tree)

    forks =
      for %{type: :call_requested, data: %{fork: true}} = entry <- entries, into: %{} do
        {Entry.position(entry), Check.child(Entry.position(entry))}
      end

    # A fork that goes on from there cancels the call for itself, which doesn't count.
    for %{type: :call_finished, line: of, data: %{call_id: {of, _number}} = data} <- entries,
        line = forks[data.call_id],
        is_map_key(tree.tips, line),
        do: {line, data.outcome}
  end

  defp open_calls(session, line) do
    case Shifu.status(session, on(line)) do
      %{calls: calls} -> Map.keys(calls)
      _not_there -> []
    end
  end

  # Sent again under the same ID until there is an answer. Returns it if it is `:ok`.
  defp until_answered(spec, id, line, send, deadline \\ nil) do
    deadline = deadline || Stress.now() + @patience
    Watchdog.waiting("an answer to #{inspect(id)}")

    answer = send.()

    case verdict(answer, elem(id, 0), line) do
      :written ->
        Watchdog.progress()
        [id]

      {:refused, why} ->
        Watchdog.progress()
        add(why, 1)
        []

      :unsure ->
        still_in_time(spec, id, answer, deadline)
        add(:sent_again, 1)
        ensure(spec)
        Process.sleep(10)
        until_answered(spec, id, line, send, deadline)

      :wrong ->
        broken(spec, "#{inspect(id)} answered #{inspect(answer)}")
    end
  end

  defp verdict(:ok, _op, _line), do: :written

  defp verdict({:rejected, reason} = answer, op, line),
    do: if(fine?(reason, op, line), do: {:refused, answer}, else: :wrong)

  defp verdict({:error, :busy}, :rewind, _line), do: {:refused, :busy}

  # A fork has not been where the main line has, and may have gone on since.
  defp verdict({:error, {:no_such_position, {of, _number}}}, _op, line),
    do: if(line != "main" or of != "main", do: {:refused, :no_such_position}, else: :wrong)

  defp verdict({:error, _reason}, _op, _line), do: :unsure
  defp verdict(_answer, _op, _line), do: :wrong

  defp still_in_time(spec, id, answer, deadline) do
    if Stress.now() > deadline,
      do: broken(spec, "#{inspect(id)} still answers #{inspect(answer)}")
  end

  # A stop of what has ended, a call of a tool that the list of the line lacks, which
  # may be one taken over from a fork, and anything for a fork that was closed.
  defp fine?(_reason, :stop, _line), do: true
  defp fine?(:not_registered, :call, _line), do: true
  defp fine?(reason, _op, line), do: reason == :fork_closed and line != "main"

  defp idle(spec, session, left) do
    case Shifu.status(session) do
      %{run: nil, calls: calls} when map_size(calls) == 0 ->
        :ok

      _busy when left > 0 ->
        ensure(spec)
        Process.sleep(10)
        idle(spec, session, left - 10)

      _busy ->
        :ok
    end
  end

  @doc "The Tape of the Session."
  @spec tape(map()) :: Stress.tape()
  def tape(spec) do
    {:ok, tape} = Shifu.Tape.Memory.read(spec.id, %{}, server: spec.memory)
    tape
  end

  @doc "Ends the script, with the Tape of the Session."
  @spec broken(map(), String.t()) :: no_return()
  def broken(spec, problem) do
    status = inspect(Shifu.status(spec.id), limit: 50)
    entries = Stress.in_order(tape(spec))
    Stress.fail(spec.options, "#{spec.id}: #{problem}\nstatus #{status}", entries)
  end

  @doc """
  Waits until the Session is at rest, and checks it: its Tape, what was answered
  `:ok`, what the tools did, and `status/1` against a replay, also after it is opened
  again.
  """
  @spec finish(map(), [term()]) :: :ok
  def finish(spec, acked) do
    ensure(spec)
    status = settle(spec, Stress.now() + @patience, 0)
    tape = tape(spec)
    check(spec, tape, status, acked)
    forks_running(spec, &(not Check.closed?(Check.tree(tape), &1)), "closed")

    :ok = Shifu.close_session(spec.id)
    ensure_started(spec, Stress.now() + @patience)
    again = settle(spec, Stress.now() + @patience, 0)

    tree = Check.tree(tape)

    if tape(spec) != tape,
      do: broken(spec, "opening it again wrote: the lines ended at #{inspect(tree.tips)}")

    check(spec, tape, again, acked)
    forks_running(spec, fn _fork -> false end, "idle")
    :ok = Shifu.close_session(spec.id)

    if Stress.await(fn -> registered(spec.id) == [] end) != true,
      do: broken(spec, "processes are left: #{inspect(registered(spec.id))}")

    add(:sessions, 1)
    entries = Check.entries(tree)
    add(:entries, length(entries))
    add(:rewinds, Enum.count(entries, &(&1.type == :thread_rewound)))
    ended = ended(tree)

    for {line, outcome} <- ended do
      add({:fork_ended, outcome}, 1)
      if String.contains?(line, "/"), do: add(:nested_forks, 1)
    end

    add(:reports, Enum.count(entries, &match?(%{type: :fork_reported, data: %{at: nil}}, &1)))

    add(
      :copies,
      Enum.count(entries, &match?(%{type: :fork_reported, data: %{at: {_line, _number}}}, &1))
    )

    for %{type: :fork_closed, data: %{reason: reason}} <- entries, do: add(closed(reason), 1)
    add(:forks_left_idle, length(open_forks(tree)))

    Runs.forget(spec.id)
    Watchdog.progress()
  end

  defp closed({:failed, _reason}), do: {:fork_closed, :failed}
  defp closed(reason), do: {:fork_closed, reason}

  # Those of `Shifu.Registry` that have the ID of the Session in their name.
  defp registered(id) do
    for key <- Registry.select(Shifu.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}]),
        Stress.of_session?(key, id),
        do: key
  end

  # An idle fork may have processes, but none is started for it when the Session is opened
  # again. A closed one has none.
  defp forks_running(spec, may?, which) do
    left = fn ->
      Enum.filter(registered(spec.id), fn key ->
        match?({_id, _fork}, elem(key, 1)) and not may?.(elem(elem(key, 1), 1))
      end)
    end

    if Stress.await(fn -> left.() == [] end) != true,
      do: broken(spec, "processes of #{which} forks are left: #{inspect(left.())}")
  end

  defp ensure_started(spec, deadline) do
    ensure(spec)

    cond do
      Names.whereis({:session, spec.id}) != nil ->
        :ok

      Stress.now() > deadline ->
        broken(spec, "can't be started again")

      true ->
        Process.sleep(5)
        ensure_started(spec, deadline)
    end
  end

  # At rest: nothing open, nothing left for the plugin to do, and the thread is where
  # the Tape ends. Calls that don't end by themselves are stopped.
  defp settle(spec, deadline, round) do
    Watchdog.waiting("the Session to come to rest, round #{round}")
    session = spec.id
    ensure(spec)

    status = Shifu.status(session)

    cond do
      at_rest?(status, tape(spec)) and Stress.await(fn -> Shifu.status(session) == status end) ->
        status

      Stress.now() > deadline ->
        broken(spec, "never comes to rest")

      true ->
        nudge(session, status, round)
        Process.sleep(20)
        settle(spec, deadline, round + 1)
    end
  end

  defp at_rest?(%{state: :ready, behind: 0, run: nil, calls: calls, broken: []} = status, tape)
       when map_size(calls) == 0 do
    tree = Check.tree(tape)

    at_end?(status, "main", tree) and uncalled(tree, "main") == [] and unanswered(tree) == nil and
      left_behind(tree) == [] and
      Enum.all?(Map.get(status, :forks, %{}), fn {line, of_fork} ->
        idle?(of_fork, line, tree) and reported?(tape[line])
      end)
  end

  defp at_rest?(_status, _tape), do: false

  defp idle?(%{state: :idle}, _line, _tree), do: true

  defp idle?(%{state: :ready, behind: 0, run: nil, calls: calls} = status, line, tree),
    do: map_size(calls) == 0 and at_end?(status, line, tree) and uncalled(tree, line) == []

  defp idle?(_status, _line, _tree), do: false

  # The fork has said what came of all it was at.
  defp reported?(nil), do: false

  defp reported?(entries) do
    entries
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{type: :fork_reported, line: line, data: %{fork: line}} -> :reported
      %{type: type} when type in [:fork_started, :run_started] -> :at_work
      _entry -> nil
    end)
    |> then(&(&1 == :reported))
  end

  defp nudge(session, %{calls: calls}, round) when rem(round, 25) == 24 do
    for {id, _call} <- calls, do: Shifu.stop(session, "settle #{round} #{inspect(id)}", id)
    Shifu.ask_again(session)
  end

  # A write that came in late is only found by the next one, which conflicts.
  defp nudge(session, %{state: :ready} = status, round) when rem(round, 10) == 9 do
    forks = for {line, %{state: :ready}} <- Map.get(status, :forks, %{}), do: line

    for line <- ["main" | forks] do
      entry = Entry.custom_recorded("nudge", nil)
      Shifu.append(session, "nudge #{line} #{round}", entry, on(line))
    end

    Shifu.ask_again(session)
  end

  defp nudge(_session, _status, _round), do: :ok

  defp at_end?(status, line, tree), do: status.position == Check.tip(tree, line)

  # The inputs on a line that no call was made for. `Stress.Work` still does that, also if the
  # Run was stopped before.
  defp uncalled(tree, line) do
    path = Check.path(tree, Check.tip(tree, line))
    inputs = for %{type: :input_received, data: %{input_id: id}} <- path, do: id
    inputs -- called(path)
  end

  # The forks that are still to be closed, as the line they are from has left its path to
  # them or goes on from what they have.
  defp left_behind(tree) do
    for fork <- open_forks(tree),
        path = Check.path(tree, Check.tip(tree, above(fork))),
        not Enum.any?(
          path,
          &(&1.type == :call_requested and Check.child(Entry.position(&1)) == fork)
        ) or
          Enum.any?(path, &Check.within?(&1.line, fork)),
        do: fork
  end

  defp main_path(tree), do: Check.path(tree, Check.tip(tree, "main"))

  defp called(path) do
    for %{type: :call_requested, data: %{source: Stress.Work} = data} <- path,
        do: data.args["for"]
  end

  defp check(spec, tape, status, acked) do
    tree = Check.tree(tape)
    replay = Check.replay(tree, Check.tip(tree, "main"))
    called = called(main_path(tree))

    problem =
      Check.problem(tape) ||
        lost(tree, acked) || unanswered(tree) ||
        ran(spec, Check.entries(tree)) ||
        differs(status, tree, replay) ||
        if(called != Enum.uniq(called), do: "two calls for one input on the line")

    if problem, do: broken(spec, problem)
  end

  # What was answered `:ok` is on the Tape.
  defp lost(tree, acked) do
    entries = Check.entries(tree)
    written = MapSet.new(entries, &written/1)

    stops =
      for %{type: :stop_requested, data: data} = entry <- entries,
          do: {Entry.position(entry), data.target}

    missing = Enum.reject(acked, &(&1 in written or covered?(&1, stops) or closed?(&1, tree)))
    if missing != [], do: "answered :ok and not on the Tape: #{inspect(missing)}"
  end

  defp closed?({:close, fork}, tree), do: Check.closed?(tree, fork)
  defp closed?(_id, _tree), do: false

  # Each fork that isn't closed has an outcome for all it did, and the line above has it: of
  # the calls that waited for it, or a copy.
  defp unanswered(tree) do
    entries = Check.entries(tree)
    copied = for %{type: :fork_reported, data: %{at: at}} when at != nil <- entries, do: at

    finished =
      for %{type: :call_finished, line: of, data: %{call_id: {of, _number} = id}} <- entries,
          do: id

    Enum.find_value(open_forks(tree), fn line ->
      replay = Check.replay(tree, Check.tip(tree, line))

      if replay.open != [] or replay.run?,
        do: "the fork #{line} has something open: #{inspect(replay.open)}"
    end) ||
      Enum.find_value(entries, fn
        %{type: :fork_reported, data: %{at: nil, fork: fork, calls: calls}} = entry ->
          at = Entry.position(entry)
          above = above(fork)

          if not Check.closed?(tree, above) and not taken?(calls, at, finished, copied),
            do: "the line #{above} never took what is at #{inspect(at)}"

        _entry ->
          nil
      end)
  end

  defp taken?([], at, _finished, copied), do: at in copied
  defp taken?(calls, _at, finished, _copied), do: calls -- finished == []

  # A stop of a call that is being stopped already is `:ok` and isn't written: the
  # stop that is on the Tape, of the call or of the Run, is the one that counts.
  defp covered?({:stop, _id, line, {line, number} = call}, stops) do
    Enum.any?(stops, fn {{of, at}, target} ->
      of == line and at > number and target in [call, :run]
    end)
  end

  defp covered?(_id, _stops), do: false

  defp written(%{type: :input_received, data: data}), do: {:input, data.input_id}

  defp written(%{type: :stop_requested, data: data} = entry),
    do: {:stop, data.stop_id, entry.line, data.target}

  defp written(%{type: :thread_rewound, data: data}), do: {:rewind, data.rewind_id}
  defp written(%{type: :call_requested, data: %{source: {:app, id}}}), do: {:call, id}
  defp written(%{type: :assigns_changed, data: data}), do: {:entry, data.entry_id}
  defp written(_entry), do: nil

  # No call runs twice, and none that isn't on the Tape.
  defp ran(spec, entries) do
    requested =
      for %{type: :call_requested, data: data} = entry <- entries, into: %{} do
        {Entry.position(entry), data.tool}
      end

    strangers =
      for {id, tool, _pid, _returned?} <- Runs.of(spec.id),
          requested[id] != tool,
          do: {id, tool}

    cond do
      Runs.again(spec.id) != [] -> "calls ran twice: #{inspect(Runs.again(spec.id))}"
      strangers != [] -> "calls ran that are not on the Tape: #{inspect(strangers)}"
      true -> nil
    end
  end

  defp differs(status, tree, replay) do
    cond do
      replay.open != [] ->
        "calls #{inspect(replay.open)} have no outcome on the last line"

      replay.run? ->
        "the Run of the last line isn't finished"

      not at_end?(status, "main", tree) ->
        "status is at #{inspect(status.position)}, not at the end of the main line"

      status.run != nil or status.calls != %{} ->
        "status has something open"

      status.assigns != replay.assigns ->
        "assigns #{inspect(status.assigns)}, a replay gives #{inspect(replay.assigns)}"

      true ->
        nil
    end
  end

  @doc """
  Runs Sessions for `options.duration` seconds, `options.sessions` at a time.
  `spec` makes one for an ID, `run` plays it through.
  """
  @spec run(map(), (String.t() -> map()), (map() -> :ok)) :: :ok
  def run(options, spec, run) do
    Runs.new()
    :ets.new(Stress.Counts, [:named_table, :public])
    deadline = System.monotonic_time(:second) + options.duration

    1..options.sessions
    |> Enum.map(&Task.async(fn -> slot(options, &1, 1, deadline, spec, run) end))
    |> Task.await_many(:infinity)

    if Stress.await(&Stress.nothing_left?/0) != true,
      do: Stress.fail(options, "processes are left at the end", [])

    :ok
  end

  defp slot(options, slot, number, deadline, spec, run) do
    if System.monotonic_time(:second) < deadline do
      id = "stress-#{slot}-#{number}"
      Stress.seed(options, id)
      made = spec.(id)
      Watchdog.watch(id, fn -> tape(made) end)
      Stress.guard(options, fn -> tape(made) end, fn -> run.(made) end)
      Watchdog.done()
      GenServer.stop(made.memory)
      slot(options, slot, number + 1, deadline, spec, run)
    else
      :ok
    end
  end
end
