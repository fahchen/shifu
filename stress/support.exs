# What the stress scripts share. Each loads it with `Code.require_file/2`.

defmodule Stress do
  @moduledoc """
  Arguments, the seed, and what to do about a failure.
  """

  alias Shifu.Entry
  alias Shifu.Kernel.Names

  @doc """
  Reads `--name value` arguments, `defaults` says which there are and their types.
  Picks a seed if none is given, and prints it.
  """
  @spec options([String.t()], keyword()) :: map()
  def options(argv, defaults) do
    defaults = [seed: :rand.uniform(1_000_000_000), log: false] ++ defaults
    types = Enum.map(defaults, fn {name, value} -> {name, type(value)} end)
    {given, []} = OptionParser.parse!(argv, strict: types)
    options = Map.new(Keyword.merge(defaults, given))

    # Kills and faults are what these scripts are about, so their reports are noise.
    if not options.log, do: Logger.configure(level: :none)
    say("seed #{options.seed} (again with --seed #{options.seed})")
    options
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
  def await(fun, left \\ 10_000) do
    case fun.() do
      nothing when nothing in [nil, false] and left > 0 ->
        Process.sleep(2)
        await(fun, left - 2)

      result ->
        result
    end
  end

  @doc "Whether no process of a Session is left."
  @spec nothing_left?() :: boolean()
  def nothing_left? do
    DynamicSupervisor.which_children(Shifu.Sessions) == [] and
      Registry.count(Shifu.Registry) == 0
  end

  @doc "Sends an input and waits for its answer."
  @spec send_and_wait(Shifu.agent(), term(), term()) :: Shifu.reply()
  def send_and_wait(agent, input_id, content) do
    {:ok, ref} = Shifu.send_input(agent, input_id, content)
    Shifu.await_reply(ref, 10_000)
  end

  @doc "The process of the run of a call."
  @spec worker(String.t(), pos_integer()) :: pid() | nil
  def worker(session_id, call_id), do: Names.whereis({:call, session_id, call_id})
end

defmodule Stress.Check do
  @moduledoc """
  What has to hold for a Tape of the main line, with rewinds.

  It reads the entries only, and shares no code with the kernel: the paths, the Run
  and `assigns` are computed here once more. Without other lines the number of an
  entry is its position, so `call_id` is compared with positions.
  """

  @doc "The entries on the path that ends at `tip`."
  @spec path(tuple(), non_neg_integer()) :: [Shifu.Entry.t()]
  def path(all, tip), do: back(all, tip, [])

  defp back(_all, 0, path), do: path

  defp back(all, position, path) do
    case elem(all, position - 1) do
      %{type: :branched, data: %{from: from}} = entry -> back(all, from, [entry | path])
      entry -> back(all, position - 1, [entry | path])
    end
  end

  @doc "What is wrong with the Tape, `nil` if nothing is."
  @spec problem([Shifu.Entry.t()]) :: String.t() | nil
  def problem(entries) do
    positions(entries) || twice(entries) || lines(entries)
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

  # Every line there has been: the last one, and those that a rewind has left.
  defp lines(entries) do
    all = List.to_tuple(entries)
    left = for %{type: :branched, position: at} <- entries, do: at - 1

    Enum.find_value([tuple_size(all) | left], fn tip ->
      outcomes(path(all, tip), tip)
    end)
  end

  defp outcomes(path, tip) do
    result = Enum.reduce_while(path, %{}, &outcome(&1, &2, tip))
    if is_binary(result), do: result
  end

  defp outcome(%{type: :call_requested, position: id}, calls, _tip),
    do: {:cont, Map.put(calls, id, :open)}

  defp outcome(%{type: :call_finished, data: %{call_id: id}}, calls, tip) do
    case calls do
      %{^id => :open} -> {:cont, Map.put(calls, id, :done)}
      %{^id => :done} -> {:halt, "call #{id} has two outcomes on the line to #{tip}"}
      %{} -> {:halt, "call #{id} has an outcome on a line without it, to #{tip}"}
    end
  end

  defp outcome(_entry, calls, _tip), do: {:cont, calls}

  @doc "What a replay of the last line gives: the calls, whether a Run is open, `assigns`."
  @spec replay([Shifu.Entry.t()]) :: %{open: [pos_integer()], run?: boolean(), assigns: map()}
  def replay(entries) do
    path = path(List.to_tuple(entries), length(entries))
    requested = for %{type: :call_requested, position: id} <- path, do: id
    finished = for %{type: :call_finished, data: %{call_id: id}} <- path, do: id

    assigns =
      for %{type: :assigned, data: data} <- path,
          reduce: %{},
          do: (m -> Map.merge(m, data.assigns))

    %{open: requested -- finished, run?: run?(path), assigns: assigns}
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
