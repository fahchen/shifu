# What the stress scripts share. Each loads it with `Code.require_file/2`.

defmodule Stress do
  @moduledoc """
  Arguments, the seed, and what to do about a failure.
  """

  alias Shifu.Entry

  @doc """
  Reads `--name value` arguments, `defaults` says which there are and their types.
  Picks a seed if none is given, prints it, and starts `Stress.Watchdog`.

  `--stall` and `--limit` are the seconds of the latter. Without a `--limit` it is
  `:duration` of the defaults and two minutes.
  """
  @spec options([String.t()], keyword()) :: map()
  def options(argv, defaults) do
    common = [seed: :rand.uniform(1_000_000_000), log: false, stall: 60, limit: 0]
    defaults = common ++ defaults
    types = Enum.map(defaults, fn {name, value} -> {name, type(value)} end)
    {given, []} = OptionParser.parse!(argv, strict: types)
    options = Map.new(Keyword.merge(defaults, given))

    # Kills and faults are what these scripts are about, so their reports are noise.
    if not options.log, do: Logger.configure(level: :none)
    say("seed #{options.seed} (again with --seed #{options.seed})")

    limit =
      if options.limit == 0, do: Map.fetch!(options, :duration) + 120, else: options.limit

    Stress.Watchdog.start(%{options | limit: limit})
    %{options | limit: limit}
  end

  defp type(value) when is_boolean(value), do: :boolean
  defp type(value) when is_integer(value), do: :integer
  defp type(value) when is_float(value), do: :float
  defp type(value) when is_binary(value), do: :string

  @doc "Prints a line."
  @spec say(iodata()) :: :ok
  def say(line) do
    # A script has nothing but its output to tell what it found.
    # credo:disable-for-next-line Credo.Check.Refactor.IoPuts
    IO.puts(line)
  end

  @doc "Seeds the random numbers of this process from the seed of the run and `part`."
  @spec seed(map(), term()) :: :ok
  def seed(%{seed: seed}, part) do
    _state = :rand.seed(:exsss, :erlang.phash2({seed, part}))
    :ok
  end

  @doc "Prints the seed, what is wrong and the Tape, and ends the script with 1."
  @spec fail(map(), String.t(), [Entry.t()]) :: no_return()
  def fail(%{seed: seed}, problem, entries) do
    tape = Enum.map(entries, &[line(&1), ?\n])
    say(["\nFAILED, seed #{seed}: #{problem}\nTape, #{length(entries)} entries:\n", tape])
    System.halt(1)
  end

  @typedoc "The entries of each line of a Tape."
  @type tape :: %{optional(Entry.line()) => [Entry.t()]}

  @doc "The entries of all lines as they were written, to print them."
  @spec in_order(tape()) :: [Entry.t()]
  def in_order(tape) do
    tape
    |> Map.values()
    |> Enum.concat()
    |> Enum.sort_by(&{DateTime.to_unix(&1.written_at, :microsecond), &1.line, &1.number})
  end

  @doc "An entry on one line."
  @spec line(Entry.t()) :: String.t()
  def line(entry) do
    data = inspect(entry.data, limit: 20, printable_limit: 100)
    "#{entry.line} #{entry.number} #{entry.type} #{data}"
  end

  @doc "Runs `fun`, and fails with the Tape that `tape` returns if it raises or exits."
  @spec guard(map(), (-> tape()), (-> result)) :: result when result: var
  def guard(options, tape, fun) do
    fun.()
  catch
    kind, reason ->
      problem = Exception.format(kind, reason, __STACKTRACE__)
      fail(options, problem, in_order(tape.()))
  end

  @doc "Waits until `fun` returns something true, `nil` once `left` milliseconds are over."
  @spec await((-> term()), integer()) :: term()
  def await(fun, left \\ 10_000), do: await_until(fun, now() + left)

  defp await_until(fun, deadline) do
    result = fun.()

    if result in [nil, false] do
      if now() < deadline do
        Process.sleep(2)
        await_until(fun, deadline)
      end
    else
      result
    end
  end

  @doc "Milliseconds, to measure with."
  @spec now() :: integer()
  def now, do: System.monotonic_time(:millisecond)

  @doc "Whether no process of a Session is left."
  @spec nothing_left?() :: boolean()
  def nothing_left? do
    DynamicSupervisor.which_children(Shifu.Sessions) == [] and
      Registry.count(Shifu.Registry) == 0
  end

  @doc "Sends an input and waits for its answer. `opts` as for `Shifu.push/3`."
  @spec send_and_wait(Shifu.session(), term(), term(), keyword()) :: Shifu.reply()
  def send_and_wait(session, input_id, content, opts \\ []) do
    push_and_wait(session, {:user, content}, [id: input_id] ++ opts)
  end

  @doc "Pushes something and waits for its answer, which takes until the next Run."
  @spec push_and_wait(Shifu.session(), tuple(), keyword()) :: Shifu.reply()
  def push_and_wait(session, what, opts) do
    {:ok, ref} = Shifu.push(session, what, opts)
    Shifu.await_reply(ref, 10_000)
  end

  @doc "Whether a key of `Shifu.Registry` is of a Session, of any of its lines."
  @spec of_session?(tuple(), String.t()) :: boolean()
  def of_session?(key, id), do: match?(^id, elem(key, 1)) or match?({^id, _line}, elem(key, 1))
end

defmodule Stress.Watchdog do
  @moduledoc """
  Ends a script that is stuck, whatever it is stuck in: it halts the node.

  Each process that works on a Session says so with `watch/2`, and then what it waits
  for and when something was done. The script is stuck when one of them has done
  nothing for `stall` seconds, or when it runs longer than `limit` seconds. Then the
  seed is printed, what was waited for, where the processes of the Session are, and
  its Tape.
  """

  # Longest the report may take. A Tape that can't be read mustn't hold it up.
  @report 20_000

  @doc "Starts it, with the `:stall` and `:limit` of the options."
  @spec start(map()) :: :ok
  def start(options) do
    starter = self()

    spawn(fn ->
      :ets.new(__MODULE__, [:named_table, :public])
      send(starter, {__MODULE__, :up})
      look(options, Stress.now() + options.limit * 1_000)
    end)

    receive do
      {__MODULE__, :up} -> :ok
    end
  end

  @doc "This process works on a Session from now on, whose Tape `tape` returns."
  @spec watch(String.t(), (-> Stress.tape())) :: :ok
  def watch(session_id, tape) do
    :ets.insert(__MODULE__, {self(), Stress.now(), "the start", session_id, tape})
    :ok
  end

  @doc "Says what this process waits for now."
  @spec waiting(String.t()) :: :ok
  def waiting(what) do
    :ets.update_element(__MODULE__, self(), {3, what})
    :ok
  end

  @doc "Something was done: an entry is written, or a history is over."
  @spec progress() :: :ok
  def progress do
    :ets.update_element(__MODULE__, self(), {2, Stress.now()})
    :ok
  end

  @doc "This process has no Session any more."
  @spec done() :: :ok
  def done do
    :ets.delete(__MODULE__, self())
    :ok
  end

  defp look(options, deadline) do
    Process.sleep(500)
    workers = :ets.tab2list(__MODULE__)
    stalled = Stress.now() - options.stall * 1_000
    stuck = Enum.find(workers, fn {_pid, at, _what, _id, _tape} -> at < stalled end)

    cond do
      stuck ->
        halt(options, "nothing done for #{options.stall} s", stuck)

      Stress.now() > deadline ->
        oldest = Enum.min_by(workers, &elem(&1, 1), fn -> nil end)
        halt(options, "over the limit of #{options.limit} s", oldest)

      true ->
        look(options, deadline)
    end
  end

  defp halt(options, why, worker) do
    spawn(fn ->
      Process.sleep(@report)
      :erlang.halt(1, flush: false)
    end)

    Stress.say("\nSTUCK, seed #{options.seed}: #{why}")
    report(worker)
    System.halt(1)
  end

  defp report(nil), do: Stress.say("no Session was at work")

  defp report({pid, at, what, session_id, tape}) do
    Stress.say("#{session_id}: waiting for #{what}, #{Stress.now() - at} ms without progress")

    processes =
      for {key, process} <-
            Registry.select(Shifu.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]),
          Stress.of_session?(key, session_id),
          do: {key, process}

    for {name, process} <- [{"the script", pid} | processes], do: stacktrace(name, process)

    entries = Stress.in_order(tape.())

    Stress.say([
      "Tape, #{length(entries)} entries:\n",
      Enum.map(entries, &[Stress.line(&1), ?\n])
    ])
  end

  defp stacktrace(name, pid) do
    case Process.info(pid, [:current_stacktrace, :message_queue_len]) do
      [current_stacktrace: stack, message_queue_len: waiting] ->
        head = "\n#{inspect(name)} #{inspect(pid)}, #{waiting} messages waiting\n"
        Stress.say([head, Exception.format_stacktrace(stack)])

      nil ->
        :ok
    end
  end
end

defmodule Stress.Check do
  @moduledoc """
  What has to hold for a Tape, with rewinds and forks.

  It reads the entries only, and shares no code with the kernel: the paths, the Run and
  `assigns` are computed here once more.
  """

  alias Shifu.Entry
  alias Shifu.Session

  @start {"main", 0}

  @typedoc "Each entry and what it goes on from, by its position, and the end of each line."
  @type tree :: %{
          entries: %{optional(Entry.position()) => Entry.t()},
          parents: %{optional(Entry.position()) => Entry.from()},
          tips: %{optional(Entry.line()) => Entry.position()}
        }

  @doc "Reads a Tape."
  @spec tree(Stress.tape()) :: tree()
  def tree(tape) do
    entries = tape |> Map.values() |> Enum.concat()

    %{
      entries: Map.new(entries, &{Entry.position(&1), &1}),
      parents: Map.new(entries, &{Entry.position(&1), parent(&1)}),
      tips: for({line, [_first | _more] = all} <- tape, into: %{}, do: {line, last(all)})
    }
  end

  defp last(entries), do: entries |> List.last() |> Entry.position()

  defp parent(%{type: type, data: %{from: from}}) when type in [:fork_started, :thread_rewound],
    do: from

  defp parent(%{line: line, number: number}), do: {line, number - 1}

  @doc "All entries, those of each line in order."
  @spec entries(tree()) :: [Entry.t()]
  def entries(tree), do: tree.entries |> Enum.sort() |> Enum.map(&elem(&1, 1))

  @doc "The entries on the path that ends at `tip`."
  @spec path(tree(), Entry.from()) :: [Entry.t()]
  def path(tree, tip), do: back(tree, tip, [])

  defp back(_tree, @start, path), do: path

  defp back(tree, at, path),
    do: back(tree, Map.fetch!(tree.parents, at), [Map.fetch!(tree.entries, at) | path])

  @doc "The last position of a line, a blank start if there is none."
  @spec tip(tree(), Entry.line()) :: Entry.from()
  def tip(tree, line), do: Map.get(tree.tips, line, @start)

  @doc "What is wrong with the Tape, `nil` if nothing is."
  @spec problem(Stress.tape()) :: String.t() | nil
  def problem(tape) do
    entries = tape |> Map.values() |> Enum.concat()
    tree = tree(tape)

    Enum.find_value(tape, &numbers/1) || twice(entries) || Enum.find_value(tape, &fork/1) ||
      copies(entries) || lines(tree) || Enum.find_value(tape, &left_open(&1, tree))
  end

  defp numbers({line, entries}) do
    if Enum.map(entries, &{&1.line, &1.number}) !=
         for(number <- 1..length(entries)//1, do: {line, number}),
       do: "the numbers of the line #{line} have a gap or a repeat"
  end

  # The first entry of a fork says where it goes on from, and nothing comes after the one
  # that closes it.
  defp fork({"main", entries}) do
    if Enum.any?(entries, &(&1.type in [:fork_started, :fork_closed])),
      do: "the main line has what is of a fork"
  end

  defp fork({line, [first | later] = entries}) do
    cond do
      first.type != :fork_started or Enum.any?(later, &(&1.type == :fork_started)) ->
        "the fork #{line} isn't started once"

      entries |> Enum.drop(-1) |> Enum.any?(&(&1.type == :fork_closed)) ->
        "the fork #{line} goes on after it was closed"

      true ->
        nil
    end
  end

  # What no call waited for is on the line above once at most, and says the same there. Of a
  # fork that kept breaking it says with what.
  defp copies(entries) do
    all = Map.new(entries, &{Entry.position(&1), &1})

    copies =
      for %{type: :fork_reported, data: %{at: at}} = entry when at != nil <- entries, do: entry

    at = Enum.map(copies, & &1.data.at)

    cond do
      at != Enum.uniq(at) ->
        "copied twice: #{inspect(at -- Enum.uniq(at))}"

      wrong = Enum.find(copies, &(not copy?(&1.data, all[&1.data.at]))) ->
        "#{inspect(Entry.position(wrong))} isn't a copy of #{inspect(wrong.data.at)}"

      true ->
        nil
    end
  end

  defp copy?(%{fork: fork} = copy, %{type: :fork_reported, line: fork, data: data}),
    do: data == %{copy | at: nil}

  defp copy?(%{fork: fork} = copy, %{type: :fork_closed, line: fork, data: data}),
    do: {:failed, copy.value} == data.reason and copy.outcome == :error and data.calls == []

  defp copy?(_copy, _other), do: false

  # A fork is closed after all below it. Only its first group may be written later than that.
  # One whose call says that it was never opened has no such entry, nor have those below it.
  defp left_open({line, entries}, tree) do
    told? = Enum.any?(entries, &(&1.type == :input_received))
    closed? = List.last(entries).type == :fork_closed

    if told? and not closed? and closed?(tree, line) and
         not Enum.any?(never_opened(tree), &within?(line, &1)),
       do: "the fork #{line} is left open below one that is closed"
  end

  @doc "The name of the fork that a call opens."
  @spec child(Entry.call_id()) :: Entry.line()
  def child({"main", number}), do: "#{number}"
  def child({line, number}), do: "#{line}/#{number}"

  @doc "Whether a fork was closed, or one that it is below."
  @spec closed?(tree(), Entry.line()) :: boolean()
  def closed?(tree, line) do
    closed = for {fork, tip} <- tree.tips, tree.entries[tip].type == :fork_closed, do: fork
    Enum.any?(closed ++ never_opened(tree), &within?(line, &1))
  end

  defp never_opened(tree) do
    for {_at, %{type: :call_finished, data: %{call_id: call, meta: %{opened: false}}}} <-
          tree.entries,
        do: child(call)
  end

  @doc "Whether a line is that fork, or below it."
  @spec within?(Entry.line(), Entry.line()) :: boolean()
  def within?(line, above), do: line == above or String.starts_with?(line, above <> "/")

  defp twice(entries) do
    ids = for entry <- entries, id = id(entry), do: id
    repeated = ids -- Enum.uniq(ids)
    if repeated != [], do: "written twice under the same ID: #{inspect(repeated)}"
  end

  defp id(%{type: :input_received, data: %{input_id: id}}), do: id && {:input, id}
  defp id(%{type: :stop_requested, data: %{stop_id: id}}), do: id && {:stop, id}
  defp id(%{type: :thread_rewound, data: %{rewind_id: id}}), do: id && {:rewind, id}
  defp id(%{type: :call_requested, data: %{source: {:app, id}}}), do: {:call, id}

  defp id(%{type: type, data: %{entry_id: id}}) when type in [:custom_recorded, :assigns_changed],
    do: id && {:entry, id}

  defp id(_entry), do: nil

  # Every path there has been ends at an entry that nothing goes on from.
  defp lines(tree) do
    parents = MapSet.new(Map.values(tree.parents))
    leaves = tree.entries |> Map.keys() |> Enum.reject(&(&1 in parents))
    Enum.find_value(leaves, &outcomes(path(tree, &1), &1))
  end

  defp outcomes(path, tip) do
    result = Enum.reduce_while(path, %{}, &outcome(&1, &2, tip))
    if is_binary(result), do: result
  end

  defp outcome(%{type: :call_requested} = entry, calls, _tip),
    do: {:cont, Map.put(calls, Entry.position(entry), :open)}

  defp outcome(%{type: :call_finished, data: %{call_id: id}}, calls, tip) do
    case calls do
      %{^id => :open} ->
        {:cont, Map.put(calls, id, :done)}

      %{^id => :done} ->
        {:halt, "call #{inspect(id)} has two outcomes on the path to #{inspect(tip)}"}

      %{} ->
        {:halt, "call #{inspect(id)} has an outcome on a path without it, to #{inspect(tip)}"}
    end
  end

  defp outcome(_entry, calls, _tip), do: {:cont, calls}

  @doc "What a replay up to `tip` gives: the open calls, whether a Run is open, `assigns`."
  @spec replay(tree(), Entry.from()) :: %{
          open: [Entry.call_id()],
          run?: boolean(),
          assigns: map()
        }
  def replay(tree, tip) do
    path = path(tree, tip)
    requested = for %{type: :call_requested} = entry <- path, do: Entry.position(entry)
    finished = for %{type: :call_finished, data: %{call_id: id}} <- path, do: id

    assigns =
      for %{type: :assigns_changed, data: data} <- path,
          reduce: %{},
          do: (m -> Map.merge(m, data.assigns))

    %{open: (requested -- finished) -- lost(path), run?: run?(path), assigns: assigns}
  end

  # The calls that a crash cut off, which no entry says. The tool `again` runs again.
  defp lost(path) do
    {_session, lost} =
      Enum.reduce(path, {Session.new(""), []}, fn entry, {session, lost} ->
        session = %{session | line: entry.line, number: entry.number - 1}
        session = Session.record(session, entry)
        {Session.prune(session, entry), newly_lost(session, entry) ++ lost}
      end)

    lost
  end

  # Only these two entries say that.
  defp newly_lost(session, %{type: type}) when type in [:run_restarted, :run_finished] do
    for {id, %{lost_at: at, outcome: outcome}} when at != nil and outcome != nil <-
          session.calls,
        do: id
  end

  defp newly_lost(_session, _entry), do: []

  @doc "How the status of a line differs from a replay up to where it is, `nil` if it doesn't."
  @spec differs(tree(), map()) :: String.t() | nil
  def differs(tree, status) do
    replay = replay(tree, status.position)
    calls = status.calls |> Map.keys() |> Enum.sort()

    cond do
      calls != Enum.sort(replay.open) ->
        "at #{inspect(status.position)}: calls #{inspect(calls)}, a replay has #{inspect(replay.open)}"

      status.run != nil != replay.run? ->
        "at #{inspect(status.position)}: run #{inspect(status.run)}, a replay says #{replay.run?}"

      status.assigns != replay.assigns ->
        "at #{inspect(status.position)}: assigns #{inspect(status.assigns)}, " <>
          "a replay gives #{inspect(replay.assigns)}"

      true ->
        nil
    end
  end

  defp run?(path) do
    path
    |> Enum.filter(&(&1.type in [:run_started, :run_finished]))
    |> List.last()
    |> then(&match?(%{type: :run_started}, &1))
  end
end
