# One long Session with rewinds and forks: it is opened again, and rewound.
#
#     mix run stress/long_session.exs [--entries 100000] [--rewinds 10]
#       [--forks 10] [--tape jsonl|memory] [--duration 1800] [--seed N]
#       [--stall 60] [--limit S] [--log]
#
# It passes if the Session can be written, opened and rewound with the state a
# replay gives. Times and memory are printed, and nothing is asked of them.

Code.require_file("support.exs", __DIR__)

defmodule Stress.LongSession do
  @moduledoc """
  Writes a long Tape through a Session, and measures what it costs to open and rewind.
  """

  alias Stress.Check
  alias Stress.Watchdog

  # What a wait may take in one go, in milliseconds. The watchdog ends it before that
  # unless `--stall` is higher.
  @patience 600_000

  @id "long"

  # One call for each input, whose result sets how many there were, and the end of
  # the Run.
  defmodule Count do
    @moduledoc false
    use Shifu.Plugin

    alias Shifu.Plugin

    @impl Shifu.Plugin
    def init(_thread, _opts) do
      tool = %Shifu.Tool{
        name: "count",
        input_schema: %{},
        run: fn %{"n" => n}, _context -> {:ok, n, assigns: %{count: n}} end
      }

      %{tools: [tool], private: %{waiting: nil}}
    end

    @impl Shifu.Plugin
    def apply_entry(session, %{type: :input_received, data: %{content: n}}),
      do: Plugin.put_private(session, :waiting, n)

    def apply_entry(session, %{type: :call_requested}),
      do: Plugin.put_private(session, :waiting, nil)

    def apply_entry(session, _entry), do: session

    @impl Shifu.Plugin
    def propose(%{run: nil}), do: :pass

    def propose(%{private: %{waiting: nil}} = session) do
      if Plugin.busy?(session), do: :pass, else: {:ok, [Plugin.run_finished()]}
    end

    def propose(%{private: %{waiting: n}}), do: {:ok, [Plugin.call("count", %{"n" => n})]}
  end

  @spec main([String.t()]) :: :ok
  def main(argv) do
    options =
      Stress.options(argv,
        entries: 100_000,
        rewinds: 10,
        forks: 10,
        tape: "jsonl",
        duration: 1_800
      )

    dir = Path.join(System.tmp_dir!(), "shifu-stress-#{System.pid()}")
    File.mkdir_p!(dir)
    Stress.seed(options, :long)

    Watchdog.watch(@id, fn -> tape(spec(options, dir)) end)

    try do
      Stress.guard(options, fn -> tape(spec(options, dir)) end, fn -> play(options, dir) end)
    after
      File.rm_rf!(dir)
    end
  end

  defp spec(%{tape: "jsonl"}, dir), do: {Shifu.Tape.Jsonl, dir: dir}
  defp spec(%{tape: "memory"}, _dir), do: {Shifu.Tape.Memory, server: Stress.Tapes}

  defp tape(spec) do
    {:ok, tape} = @id |> Shifu.Tape.new(spec) |> Shifu.Tape.read()
    tape
  end

  defp entries(spec), do: Stress.in_order(tape(spec))

  defp play(options, dir) do
    if options.tape == "memory",
      do: {:ok, _pid} = Shifu.Tape.Memory.start_link(name: Stress.Tapes)

    spec = spec(options, dir)
    start = [id: @id, tape: spec, plugins: [Count]]

    base = memory()
    {session, _took} = open(start)

    {points, took} = measure(fn -> write(options, session, spec) end)
    Stress.say("written: #{length(entries(spec))} entries in #{took}")

    if options.tape == "jsonl" do
      files = Path.wildcard(Path.join([dir, @id, "*.jsonl"]))
      size = files |> Enum.map(&File.stat!(&1).size) |> Enum.sum()
      Stress.say("#{length(files)} files: #{div(size, 1_000_000)} MB")
    end

    before = Shifu.status(session)
    check(options, spec, session, before.assigns.count, "after writing")

    :ok = Shifu.close_session(@id)
    closed = memory()
    {session, took} = open(start)
    Stress.say("opened again: #{took}")

    Stress.say(
      "memory: #{mb(memory() - closed)} MB more with it open, #{mb(closed - base)} MB " <>
        "of the storage and the script, #{mb(session_memory())} MB in its processes"
    )

    if Shifu.status(session).assigns != before.assigns or
         Shifu.status(session).position != before.position,
       do: fail(options, spec, "another state once it is opened again")

    Enum.each(targets(points), &rewind(options, spec, session, &1))

    :ok = Shifu.close_session(@id)
    {session, took} = open(start)
    Stress.say("opened after the rewinds: #{took}")
    {_position, count} = List.last(targets(points))
    check(options, spec, session, count, "after opening again")
    Stress.say("passed")
  end

  defp open(start) do
    Watchdog.waiting("the Session to open")

    result =
      measure(fn ->
        {:ok, session} = Shifu.start_session(start)
        ready(session)
        session
      end)

    Watchdog.progress()
    result
  end

  defp ready(session, deadline \\ nil) do
    deadline = deadline || Stress.now() + @patience

    case Shifu.status(session) do
      %{state: :ready, behind: 0} ->
        :ok

      status ->
        if Stress.now() > deadline, do: raise("never ready: #{inspect(status)}")
        Process.sleep(5)
        ready(session, deadline)
    end
  end

  # Inputs until the main line is long enough, with a rewind now and then. Returns where
  # it was at rest, with the count of then, for the positions still on the last path.
  defp write(options, session, spec) do
    every = div(options.entries, options.rewinds + 1)
    write(options, session, spec, {1, [], every, every, 1, 0})
  end

  defp write(options, session, spec, {n, points, every, next, rewinds, forks}) do
    Watchdog.waiting("input #{n} to be written and its Run to end")
    :ok = Stress.send_and_wait(session, "i#{n}", n)
    {"main", number} = position = rest(session, n, Stress.now() + @patience)
    Watchdog.progress()
    points = [{position, n} | points]
    # Spread over the length, each between two rewinds.
    forks = if forks < due(options, number), do: fork(session, n, forks + 1), else: forks

    cond do
      number >= options.entries ->
        Stress.say("forks: #{forks}")
        if forks != options.forks, do: fail(options, spec, "#{forks} forks, not all")
        points

      number >= next and rewinds <= options.rewinds ->
        # Somewhere up to 200 rounds back.
        left = Enum.drop(points, :rand.uniform(min(length(points), 200)) - 1)
        {target, count} = hd(left)

        took = go_back(options, spec, session, {"w#{rewinds}", target, count})
        Stress.say("rewind #{rewinds} at #{number} back to #{inspect(target)}: #{took}")
        write(options, session, spec, {n + 1, left, every, next + every, rewinds + 1, forks})

      true ->
        write(options, session, spec, {n + 1, points, every, next, rewinds, forks})
    end
  end

  # How many forks there have to be once the main line is that long.
  defp due(options, number) do
    min(options.forks, div(number * (options.forks + 1), options.entries))
  end

  # Every other one is blank, the others have the conversation so far.
  defp fork(session, n, k) do
    Watchdog.waiting("fork #{k} to end")
    from = if rem(k, 2) == 0, do: [from: {"main", 0}], else: []
    {answer, took} = measure(fn -> fork_and_rest(session, n, [id: "b#{k}"] ++ from) end)
    :ok = answer
    Stress.say("fork #{k}: #{took}")
    Watchdog.progress()
    k
  end

  defp fork_and_rest(session, n, opts) do
    :ok = Shifu.fork(session, 0, opts)
    _position = rest(session, n, Stress.now() + @patience)
    :ok
  end

  # Waits until the Run of the input is over.
  defp rest(session, n, deadline) do
    case Shifu.status(session) do
      %{behind: 0, run: nil, calls: calls, assigns: %{count: ^n}, position: position}
      when map_size(calls) == 0 ->
        position

      status ->
        if Stress.now() > deadline, do: raise("the Run of #{n} never ends: #{inspect(status)}")
        Process.sleep(0)
        rest(session, n, deadline)
    end
  end

  # One in the middle, one close to the start.
  defp targets(points) do
    points = Enum.reverse(points)
    [Enum.at(points, div(length(points), 2)), Enum.at(points, 9)]
  end

  defp rewind(options, spec, session, {target, count}) do
    took = go_back(options, spec, session, {"after #{count}", target, count})
    Stress.say("rewind to #{inspect(target)}: #{took}")
    check(options, spec, session, count, "after the rewind to #{inspect(target)}")
  end

  defp go_back(options, spec, session, {id, target, count}) do
    Watchdog.waiting("the rewind to #{inspect(target)}")
    {answer, took} = measure(fn -> Shifu.rewind(session, id, target) end)
    if answer != :ok, do: fail(options, spec, "rewind to #{inspect(target)}: #{inspect(answer)}")
    ready(session)
    Watchdog.progress()

    case Shifu.status(session) do
      %{assigns: %{count: ^count}, run: nil} -> took
      status -> fail(options, spec, "after a rewind to #{inspect(target)}: #{inspect(status)}")
    end
  end

  defp check(options, spec, session, count, at) do
    Watchdog.waiting("the check #{at}")
    tape = tape(spec)
    tree = Check.tree(tape)
    tip = Check.tip(tree, "main")
    status = Shifu.status(session)
    problem = Check.problem(tape) || differs(status, tip, Check.replay(tree, tip), count)

    if problem, do: fail(options, spec, "#{at}: #{problem}")
    Watchdog.progress()
  end

  defp differs(status, tip, replay, count) do
    cond do
      replay.assigns != status.assigns or status.assigns.count != count ->
        "assigns #{inspect(status.assigns)}, a replay gives #{inspect(replay.assigns)}"

      replay.open != [] or replay.run? or status.run != nil ->
        "something is open"

      status.position != tip ->
        "status is not at the end"

      true ->
        nil
    end
  end

  # The whole Tape goes to a file of its own, its end to the output.
  defp fail(options, spec, problem) do
    entries = entries(spec)
    path = Path.join(System.tmp_dir!(), "shifu-stress-#{options.seed}.tape")
    File.write!(path, Enum.map(entries, &[Stress.line(&1), ?\n]))
    Stress.fail(options, "#{problem}\nthe whole Tape is in #{path}", Enum.take(entries, -100))
  end

  # The time, and the most memory there was on the way.
  defp measure(fun) do
    sampler = spawn_link(fn -> sample(:erlang.memory(:total)) end)
    {microseconds, result} = :timer.tc(fun)
    send(sampler, {:peak, self()})

    receive do
      {:peak, peak} -> {result, "#{div(microseconds, 1_000)} ms, at most #{mb(peak)} MB"}
    end
  end

  defp sample(peak) do
    receive do
      {:peak, from} -> send(from, {:peak, max(peak, :erlang.memory(:total))})
    after
      10 -> sample(max(peak, :erlang.memory(:total)))
    end
  end

  defp memory do
    Enum.each(Process.list(), &:erlang.garbage_collect/1)
    :erlang.memory(:total)
  end

  defp session_memory do
    Shifu.Registry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.uniq()
    |> Enum.reduce(0, fn pid, sum ->
      {:memory, bytes} = Process.info(pid, :memory)
      sum + bytes
    end)
  end

  defp mb(bytes), do: div(bytes, 1_000_000)
end

Stress.LongSession.main(System.argv())
