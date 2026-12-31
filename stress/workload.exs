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

  @typedoc "A call: its line, `nil` for the main one, and its ID in it."
  @type call :: {String.t() | nil, pos_integer()}

  @doc "A call starts to run."
  @spec started(Shifu.Tool.Context.t(), String.t()) :: :ok
  def started(context, tool) do
    key = {context.session_id, {context.line, context.call_id}}
    count = :ets.update_counter(__MODULE__, {:count, key}, 1, {{:count, key}, 0})
    if count > 1, do: :ets.insert(__MODULE__, {{:again, key}, tool})
    :ets.insert(__MODULE__, {{:run, key}, tool, self(), false})
    :ok
  end

  @doc "Its function returns. The process may stay, to keep the result."
  @spec ended(Shifu.Tool.Context.t()) :: :ok
  def ended(context) do
    key = {context.session_id, {context.line, context.call_id}}
    :ets.update_element(__MODULE__, {:run, key}, {4, true})
    :ok
  end

  @doc "The calls of a Session that have run, as `{call, tool, pid, returned?}`."
  @spec of(String.t()) :: [{call(), String.t(), pid(), boolean()}]
  def of(session_id) do
    spec = [
      {{{:run, {session_id, :"$1"}}, :"$2", :"$3", :"$4"}, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}
    ]

    :ets.select(__MODULE__, spec)
  end

  @doc "The calls of a Session that ran more than once."
  @spec again(String.t()) :: [call()]
  def again(session_id),
    do: :ets.select(__MODULE__, [{{{:again, {session_id, :"$1"}}, :_}, [], [:"$1"]}])

  @doc "Somebody asked to move this call to the background, which may or may not happen."
  @spec moved(String.t(), call()) :: :ok
  def moved(session_id, call) do
    :ets.insert(__MODULE__, {{:moved, {session_id, call}}, true})
    :ok
  end

  @doc "Whether that was asked."
  @spec moved?(String.t(), call()) :: boolean()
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

  @spec tool(String.t(), (Shifu.Tool.Context.t() -> Tool.result())) :: Tool.t()
  def tool(name, run) do
    %Tool{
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
      Stress.Tools.tool("unsure", fn _context -> {:unknown, :no_answer} end),
      Stress.Tools.tool("set", fn context ->
        {:ok, :set, assigns: %{latest: context.call_id}}
      end)
    ]

    %{tools: tools, private: %{inputs: [], called: MapSet.new()}}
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
  def propose(%{private: private} = session) do
    # A round that takes a moment can be killed.
    if :rand.uniform(4) == 1, do: Process.sleep(:rand.uniform(10))

    inputs = Enum.reverse(private.inputs)
    waiting = Enum.find(inputs, fn {id, _content} -> id not in private.called end)

    cond do
      waiting ->
        {id, %{tool: tool, background: background}} = waiting
        {:ok, [Plugin.call(tool, %{"for" => id}, background: background)]}

      session.run != nil and not Plugin.busy?(session) ->
        {:ok, [Plugin.run_finished()]}

      true ->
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
  @tools ["quick", "quick", "slow", "slow", "hang", "crash", "unsure", "set", "ping_a", "ping_b"]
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
      max_proposals: :infinity,
      storage_timeout: spec.options.storage_timeout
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
  Lets the users do that many things, on the main line and on the forks that run.
  Returns the IDs that were answered `:ok`. `stop` is called before each stop, with
  the line and the target.
  """
  @spec play(map(), pos_integer(), (map(), String.t() | nil, term() -> :ok)) :: [term()]
  def play(spec, count, stop) do
    ensure(spec)

    Enum.reduce(1..count, [], fn n, acked ->
      ensure(spec)
      Process.sleep(:rand.uniform(spec.options.pause) - 1)
      what = pick(input: 8, call: 2, stop: 2, background: 1, assign: 1, rewind: 2, fork: 3)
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
      _main -> nil
    end
  end

  defp on(nil), do: []
  defp on(line), do: [line: line]

  # The status of each line that is up to date against a replay up to where it is.
  defp compare(spec, session) do
    with %{state: :ready} = status <- Shifu.status(session) do
      lines = [{nil, status} | Map.to_list(Map.get(status, :forks, %{}))]
      tree = Check.tree(tape(spec))

      for {line, %{state: :ready, behind: 0} = of_line} <- lines,
          do: compare_line(spec, tree, line, of_line)
    end

    :ok
  end

  defp compare_line(spec, tree, line, status) do
    if problem = Check.differs(tree, line, status),
      do: broken(spec, "the line #{inspect(line)} #{problem}")

    add(if(line, do: :forks_compared, else: :main_compared), 1)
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
    until_answered(spec, {:call, id}, line, fn -> Shifu.call(session, tool, %{}, opts) end)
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
      Runs.moved(spec.id, {line, call})
      Shifu.background(session, call, %{}, on(line))
    end

    []
  end

  defp act(:assign, spec, session, n, {line, _stop}) do
    entry = Entry.assigned(%{user: n})

    until_answered(spec, {:entry, "a#{n}"}, line, fn ->
      Shifu.append(session, "a#{n}", entry, on(line))
    end)
  end

  # Half of them once nothing is open, or nearly all would be `:busy`. A fork can't
  # be rewound.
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

    until_answered(spec, {:call, "f#{n}"}, line, fn -> Shifu.fork(session, text, opts) end)
  end

  # From the end, from nothing, or from somewhere on the path of the line.
  defp from(spec, line) do
    case :rand.uniform(4) do
      1 ->
        [from: 0]

      2 ->
        tree = Check.tree(tape(spec))

        case Check.path(tree, Check.tip(tree, line)) do
          [] -> []
          path -> [from: Enum.random(path).position]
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

  # Where the main line has been, or the end of a fork that is over.
  defp rewind_target(spec) do
    entries = tape(spec)
    main = for %{line: nil, position: at} <- entries, do: at
    tree = Check.tree(entries)
    ended = for {line, _outcome} <- ended(tree), do: Check.tip(tree, line)

    if ended != [] and :rand.uniform(4) == 1,
      do: Enum.random(ended),
      else: Enum.random([0 | main])
  end

  # The forks whose call has an outcome, with it.
  defp ended(tree) do
    entries = Check.entries(tree)

    forks =
      for %{type: :call_requested, data: %{fork: true}} = entry <- entries, into: %{} do
        {{entry.line, entry.number}, child(entry.line, entry.number)}
      end

    for %{type: :call_finished, data: data} = entry <- entries,
        line = forks[{entry.line, data.call_id}],
        Check.tip(tree, line) > 0,
        do: {line, data.outcome}
  end

  @doc "The name of the fork that the call of a line opens."
  @spec child(String.t() | nil, pos_integer()) :: String.t()
  def child(nil, call_id), do: "#{call_id}"
  def child(line, call_id), do: "#{line}/#{call_id}"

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

    case send.() do
      :ok ->
        Watchdog.progress()
        [id]

      {:rejected, reason} = answer ->
        if not fine?(reason, elem(id, 0), line),
          do: broken(spec, "#{inspect(id)} answered #{inspect(answer)}")

        Watchdog.progress()
        add({:rejected, reason}, 1)
        []

      {:error, :busy} when elem(id, 0) == :rewind ->
        Watchdog.progress()
        add(:busy, 1)
        []

      {:error, {:no_such_position, _position}} = answer ->
        broken(spec, "#{inspect(id)} answered #{inspect(answer)}")

      {:error, _reason} = answer ->
        still_in_time(spec, id, answer, deadline)
        add(:sent_again, 1)
        ensure(spec)
        Process.sleep(10)
        until_answered(spec, id, line, send, deadline)

      answer ->
        broken(spec, "#{inspect(id)} answered #{inspect(answer)}")
    end
  end

  defp still_in_time(spec, id, answer, deadline) do
    if Stress.now() > deadline,
      do: broken(spec, "#{inspect(id)} still answers #{inspect(answer)}")
  end

  # A stop of what has ended, a call of a tool that the list of the line lacks, which
  # may be one taken over from a fork, and anything for a fork that has ended.
  defp fine?(_reason, :stop, _line), do: true
  defp fine?(:not_registered, :call, _line), do: true
  defp fine?(reason, _op, line), do: reason == :fork_finished and line != nil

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
  @spec tape(map()) :: [Entry.t()]
  def tape(spec) do
    {:ok, entries} = Shifu.Tape.Memory.read(spec.id, 1, server: spec.memory)
    entries
  end

  @doc "Ends the script, with the Tape of the Session."
  @spec broken(map(), String.t()) :: no_return()
  def broken(spec, problem) do
    status = inspect(Shifu.status(spec.id), limit: 50)
    Stress.fail(spec.options, "#{spec.id}: #{problem}\nstatus #{status}", tape(spec))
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
    entries = tape(spec)
    check(spec, entries, status, acked)
    no_fork_left(spec)

    :ok = Shifu.close_session(spec.id)
    ensure_started(spec, Stress.now() + @patience)
    again = settle(spec, Stress.now() + @patience, 0)

    if tape(spec) != entries,
      do: broken(spec, "opening it again wrote: the Tape had #{length(entries)} entries")

    check(spec, entries, again, acked)
    no_fork_left(spec)
    :ok = Shifu.close_session(spec.id)

    if Stress.await(fn -> registered(spec.id) == [] end) != true,
      do: broken(spec, "processes are left: #{inspect(registered(spec.id))}")

    add(:sessions, 1)
    add(:entries, length(entries))
    add(:branched, Enum.count(entries, &(&1.type == :branched)))
    tree = Check.tree(entries)

    ended = ended(tree)

    for {line, outcome} <- ended do
      add({:fork_ended, outcome}, 1)
      if String.contains?(line, "/"), do: add(:nested_forks, 1)
    end

    left_open(spec, tree, ended)

    Runs.forget(spec.id)
    Watchdog.progress()
  end

  # One that is given up writes nothing more, and takes those below it along: it broke
  # too often, or didn't answer when it was stopped. Only then may a fork that is
  # over have a call without an outcome.
  defp left_open(spec, tree, ended) do
    forks = Enum.uniq(for %{line: line} <- Check.entries(tree), line, do: line)

    for line <- forks,
        over = Enum.filter(ended, fn {above, _outcome} -> within?(line, above) end),
        over != [],
        Check.replay(tree, Check.tip(tree, line)).open != [] do
      add(:forks_left_with_open_calls, 1)

      if not Enum.any?(over, &given_up?/1),
        do: broken(spec, "the fork #{line} ended with calls open: #{inspect(over)}")
    end
  end

  defp given_up?({_line, outcome}), do: outcome in [:error, :cancelled]

  defp within?(line, above), do: line == above or String.starts_with?(line, above <> "/")

  # Those of `Shifu.Registry` that have the ID of the Session in their name.
  defp registered(id) do
    for key <- Registry.select(Shifu.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}]),
        Stress.of_session?(key, id),
        do: key
  end

  # At rest each fork has an outcome, so no fork may have a process.
  defp no_fork_left(spec) do
    left = fn -> Enum.filter(registered(spec.id), &match?({_id, _name}, elem(&1, 1))) end

    if Stress.await(fn -> left.() == [] end) != true,
      do: broken(spec, "processes of ended forks are left: #{inspect(left.())}")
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

  # At rest: nothing open, nothing left for the plugin to do, and the agent is where
  # the Tape ends. Calls that don't end by themselves are stopped.
  defp settle(spec, deadline, round) do
    Watchdog.waiting("the Session to come to rest, round #{round}")
    session = spec.id
    ensure(spec)

    status = Shifu.status(session)
    entries = tape(spec)

    cond do
      at_rest?(status, entries) and Stress.await(fn -> Shifu.status(session) == status end) ->
        status

      Stress.now() > deadline ->
        broken(spec, "never comes to rest")

      true ->
        nudge(session, status, round)
        Process.sleep(20)
        settle(spec, deadline, round + 1)
    end
  end

  defp at_rest?(%{state: :ready, behind: 0, run: nil, calls: calls, broken: []} = status, entries)
       when map_size(calls) == 0 and not is_map_key(status, :forks),
       do: at_end?(status, Check.tree(entries), length(entries)) and uncalled(entries) == []

  defp at_rest?(_status, _entries), do: false

  defp nudge(session, %{calls: calls}, round) when rem(round, 25) == 24 do
    for {id, _call} <- calls, do: Shifu.stop(session, "settle #{round} #{id}", id)
    Shifu.ask_again(session)
  end

  # A write that came in late is only found by the next one, which conflicts.
  defp nudge(session, %{state: :ready}, round) when rem(round, 10) == 9 do
    Shifu.append(session, "nudge #{round}", Entry.custom("nudge", nil))
    Shifu.ask_again(session)
  end

  defp nudge(_session, _status, _round), do: :ok

  # The `position` may be that of an entry of a fork, written after the last one of
  # the main line.
  defp at_end?(status, tree, length),
    do: status.position >= Check.tip(tree, nil) and status.position <= length

  # The inputs on the last line that no call was made for.
  defp uncalled(entries) do
    path = main_path(Check.tree(entries))
    inputs = for %{type: :input_received, data: %{input_id: id}} <- path, do: id
    inputs -- called(path)
  end

  defp main_path(tree), do: Check.path(tree, Check.tip(tree, nil))

  defp called(path) do
    for %{type: :call_requested, data: %{source: Stress.Work} = data} <- path,
        do: data.args["for"]
  end

  defp check(spec, entries, status, acked) do
    tree = Check.tree(entries)
    replay = Check.replay(tree, Check.tip(tree, nil))
    called = called(main_path(tree))

    problem =
      Check.problem(entries) ||
        lost(Check.entries(tree), acked) ||
        ran(spec, Check.entries(tree)) ||
        differs(status, tree, replay) ||
        if(called != Enum.uniq(called), do: "two calls for one input on the line")

    if problem, do: broken(spec, problem)
  end

  # What was answered `:ok` is on the Tape.
  defp lost(entries, acked) do
    written = MapSet.new(entries, &written/1)

    stops =
      for %{type: :stop_requested, data: data} = entry <- entries,
          do: {entry.line, entry.number, data.target}

    missing = Enum.reject(acked, &(&1 in written or covered?(&1, stops)))
    if missing != [], do: "answered :ok and not on the Tape: #{inspect(missing)}"
  end

  # A stop of a call that is being stopped already is `:ok` and isn't written: the
  # stop that is on the Tape, of the call or of the Run, is the one that counts.
  defp covered?({:stop, _id, line, call_id}, stops) when is_integer(call_id) do
    Enum.any?(stops, fn {of, at, target} ->
      of == line and at > call_id and target in [call_id, :run]
    end)
  end

  defp covered?(_id, _stops), do: false

  defp written(%{type: :input_received, data: data}), do: {:input, data.input_id}

  defp written(%{type: :stop_requested, data: data} = entry),
    do: {:stop, data.stop_id, entry.line, data.target}

  defp written(%{type: :branched, data: data}), do: {:rewind, data.branch_id}
  defp written(%{type: :call_requested, data: %{source: {:app, id}}}), do: {:call, id}
  defp written(%{type: :assigned, data: data}), do: {:entry, data.entry_id}
  defp written(_entry), do: nil

  # No call runs twice, and none that isn't on the Tape.
  defp ran(spec, entries) do
    requested =
      for %{type: :call_requested, data: data} = entry <- entries, into: %{} do
        {{entry.line, entry.number}, data.tool}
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

      not at_end?(status, tree, tuple_size(tree.entries)) ->
        "status is at #{status.position}, not at the end of the main line"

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
