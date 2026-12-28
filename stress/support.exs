# What the stress scripts share. Each loads it with `Code.require_file/2`.

defmodule Stress do
  @moduledoc """
  Arguments, the seed, and what to do about a failure.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Names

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

  @doc "An entry on one line."
  @spec line(Entry.t()) :: String.t()
  def line(entry) do
    data = inspect(entry.data, limit: 20, printable_limit: 100)
    "#{entry.position} #{entry.type} #{data}"
  end

  @doc "Runs `fun`, and fails with what `entries` returns if it raises or exits."
  @spec guard(map(), (-> [Entry.t()]), (-> result)) :: result when result: var
  def guard(options, entries, fun) do
    fun.()
  catch
    kind, reason ->
      problem = Exception.format(kind, reason, __STACKTRACE__)
      fail(options, problem, entries.())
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

  @doc "Sends an input and waits for its answer. `opts` as for `Shifu.send_input/5`."
  @spec send_and_wait(Shifu.agent(), term(), term(), keyword()) :: Shifu.reply()
  def send_and_wait(agent, input_id, content, opts \\ []) do
    {:ok, ref} = Shifu.send_input(agent, input_id, content, %{}, opts)
    Shifu.await_reply(ref, 10_000)
  end

  @doc "Whether a key of `Shifu.Registry` is of a Session, of any of its lines."
  @spec of_session?(tuple(), String.t()) :: boolean()
  def of_session?(key, id), do: match?(^id, elem(key, 1)) or match?({^id, _branch}, elem(key, 1))

  @doc "The process of the run of a call of the main line."
  @spec worker(String.t(), pos_integer()) :: pid() | nil
  def worker(session_id, call_id), do: Names.whereis({:call, session_id, call_id})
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
  @spec watch(String.t(), (-> [Shifu.Entry.t()])) :: :ok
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

    entries = tape.()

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
  What has to hold for a Tape, with rewinds and branches.

  It reads the entries only, and shares no code with the kernel: the numbers, the
  paths, the Run and `assigns` are computed here once more.
  """

  @typedoc "The entries with their numbers, and the position each one goes on from."
  @type tree :: %{entries: tuple(), parents: tuple()}

  @doc "Reads a Tape."
  @spec tree([Shifu.Entry.t()]) :: tree()
  def tree(entries) do
    start = {[], [], %{}, %{}, %{}}

    {numbered, parents, _tips, _highest, _lines} =
      Enum.reduce(entries, start, fn entry, {numbered, parents, tips, highest, lines} ->
        {parent, number} = place(entry, tips, highest, lines)

        {[%{entry | number: number} | numbered], [parent | parents],
         Map.put(tips, entry.branch, entry.position), Map.put(highest, entry.branch, number),
         Map.put(lines, entry.position, entry.branch)}
      end)

    %{
      entries: numbered |> Enum.reverse() |> List.to_tuple(),
      parents: parents |> Enum.reverse() |> List.to_tuple()
    }
  end

  # A `:branched` entry counts on from the higher of its line and the one it is from.
  defp place(%{type: :branched, branch: branch, data: %{from: from}}, _tips, highest, lines) do
    other = if from > 0, do: Map.get(highest, lines[from], 0), else: 0
    {from, max(Map.get(highest, branch, 0), other) + 1}
  end

  defp place(%{branch: branch}, tips, highest, _lines),
    do: {Map.get(tips, branch, 0), Map.get(highest, branch, 0) + 1}

  @doc "All entries, with their numbers."
  @spec entries(tree()) :: [Shifu.Entry.t()]
  def entries(tree), do: Tuple.to_list(tree.entries)

  @doc "The entries on the path that ends at `tip`."
  @spec path(tree(), non_neg_integer()) :: [Shifu.Entry.t()]
  def path(tree, tip), do: back(tree, tip, [])

  defp back(_tree, 0, path), do: path

  defp back(tree, at, path),
    do: back(tree, elem(tree.parents, at - 1), [elem(tree.entries, at - 1) | path])

  @doc "The last position of a line, up to `upto` if that is given. 0 if there is none."
  @spec tip(tree(), Shifu.Entry.branch(), non_neg_integer() | nil) :: non_neg_integer()
  def tip(tree, branch, upto \\ nil) do
    at = for %{branch: ^branch, position: at} <- entries(tree), at <= upto, do: at
    List.last(at, 0)
  end

  @doc "What is wrong with the Tape, `nil` if nothing is."
  @spec problem([Shifu.Entry.t()]) :: String.t() | nil
  def problem(entries) do
    positions(entries) || twice(entries) || lines(tree(entries))
  end

  defp positions(entries) do
    if Enum.map(entries, & &1.position) != Enum.to_list(1..length(entries)//1),
      do: "the positions have a gap or a repeat"
  end

  defp twice(entries) do
    ids = for entry <- entries, id = id(entry), do: id
    repeated = ids -- Enum.uniq(ids)
    if repeated != [], do: "written twice under the same ID: #{inspect(repeated)}"
  end

  defp id(%{type: :input_received, data: %{input_id: id}}), do: id && {:input, id}
  defp id(%{type: :stop_requested, data: %{stop_id: id}}), do: id && {:stop, id}
  defp id(%{type: :branched, data: %{branch_id: id}}), do: id && {:rewind, id}
  defp id(%{type: :call_requested, data: %{source: {:app, id}}}), do: {:call, id}

  defp id(%{type: type, data: %{entry_id: id}}) when type in [:custom, :assigned],
    do: id && {:entry, id}

  defp id(_entry), do: nil

  # Every path there has been ends at an entry that nothing goes on from.
  defp lines(tree) do
    parents = MapSet.new(Tuple.to_list(tree.parents))
    leaves = Enum.reject(1..tuple_size(tree.entries)//1, &(&1 in parents))
    Enum.find_value(leaves, &outcomes(path(tree, &1), &1))
  end

  defp outcomes(path, tip) do
    result = Enum.reduce_while(path, %{}, &outcome(&1, &2, tip))
    if is_binary(result), do: result
  end

  defp outcome(%{type: :call_requested, number: id}, calls, _tip),
    do: {:cont, Map.put(calls, id, :open)}

  defp outcome(%{type: :call_finished, data: %{call_id: id}}, calls, tip) do
    case calls do
      %{^id => :open} -> {:cont, Map.put(calls, id, :done)}
      %{^id => :done} -> {:halt, "call #{id} has two outcomes on the path to #{tip}"}
      %{} -> {:halt, "call #{id} has an outcome on a path without it, to #{tip}"}
    end
  end

  defp outcome(_entry, calls, _tip), do: {:cont, calls}

  @doc "What a replay up to `tip` gives: the open calls, whether a Run is open, `assigns`."
  @spec replay(tree(), non_neg_integer()) :: %{
          open: [pos_integer()],
          run?: boolean(),
          assigns: map()
        }
  def replay(tree, tip) do
    path = path(tree, tip)
    requested = for %{type: :call_requested, number: id} <- path, do: id
    finished = for %{type: :call_finished, data: %{call_id: id}} <- path, do: id

    assigns =
      for %{type: :assigned, data: data} <- path,
          reduce: %{},
          do: (m -> Map.merge(m, data.assigns))

    %{open: requested -- finished, run?: run?(path), assigns: assigns}
  end

  # The `position` of a status may be that of an entry of another line.
  @doc "How the status of a line differs from a replay up to where it is, `nil` if it doesn't."
  @spec differs(tree(), Shifu.Entry.branch(), map()) :: String.t() | nil
  def differs(tree, branch, status) do
    replay = replay(tree, tip(tree, branch, status.position))
    calls = status.calls |> Map.keys() |> Enum.sort()

    cond do
      calls != Enum.sort(replay.open) ->
        "at #{status.position}: calls #{inspect(calls)}, a replay has #{inspect(replay.open)}"

      status.run != nil != replay.run? ->
        "at #{status.position}: run #{inspect(status.run)}, a replay says #{replay.run?}"

      status.assigns != replay.assigns ->
        "at #{status.position}: assigns #{inspect(status.assigns)}, " <>
          "a replay gives #{inspect(replay.assigns)}"

      true ->
        nil
    end
  end

  # An input that comes after a stop opens the next Run.
  defp run?(path) do
    path
    |> Enum.reduce({false, false, false}, fn
      %{type: :input_received}, {_open, stopped?, _after} ->
        {true, stopped?, stopped?}

      %{type: :call_requested}, {_open, stopped?, after_stop?} ->
        {true, stopped?, after_stop?}

      %{type: :stop_requested, data: %{target: :run}}, {true, _stopped, _after} ->
        {true, true, false}

      %{type: :run_finished}, {_open, _stopped, after_stop?} ->
        {after_stop?, false, false}

      _entry, run ->
        run
    end)
    |> elem(0)
  end
end
