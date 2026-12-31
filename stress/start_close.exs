# Four processes start and close the Session of one ID at random, and callers are
# killed in between.
#
#     mix run stress/start_close.exs [--histories 10000] [--duration 1800] [--seed N]
#       [--stall 60] [--limit S] [--log]
#
# A history passes if its answers can be put into an order that makes sense: each
# call takes effect at one moment between its beginning and its answer, a start
# begins a Session or finds one, a close ends one or finds none. Two closes at the
# same time may both say `:ok`, and a start that is closed before `init` is over says
# `{:error, :shutdown}`, or `{:error, :noproc}` if the Session is gone before the
# start begins to watch it. A caller that was killed has no answer, and what it asked for
# may take effect at any later moment or never. At the end no process is left, and
# the ID can be started again.

Code.require_file("support.exs", __DIR__)

defmodule Stress.StartClose do
  @moduledoc """
  Histories of starts and closes of one Session.
  """

  # `init` takes a moment now and then, so that a close can get there before it ends.
  defmodule Slow do
    @moduledoc false
    use Shifu.Plugin

    @impl Shifu.Plugin
    def init(thread, _opts) do
      if :rand.uniform(3) == 1, do: Process.sleep(:rand.uniform(3))

      child = %{
        id: :child,
        start: {Agent, :start_link, [fn -> nil end, [name: Shifu.Plugin.name(thread, :child)]]}
      }

      %{children: [child]}
    end
  end

  @spec main([String.t()]) :: :ok
  def main(argv) do
    options = Stress.options(argv, histories: 10_000, duration: 1_800)
    {:ok, storage} = Shifu.Tape.Memory.start_link([])
    Process.put(:ops, %{})

    for history <- 1..options.histories do
      id = "start_close-#{history}"
      Stress.Watchdog.watch(id, fn -> tape(storage, id) end)
      Stress.guard(options, fn -> tape(storage, id) end, fn -> play(options, storage, id) end)
      Stress.Watchdog.done()
      if rem(history, 1_000) == 0, do: Stress.say("#{history} histories")
    end

    Stress.say("passed: #{options.histories} histories, answers #{inspect(Process.get(:ops))}")
  end

  defp tape(storage, id) do
    {:ok, tape} = Shifu.Tape.Memory.read(id, %{}, server: storage)
    tape
  end

  defp start_options(storage, id),
    do: [id: id, tape: {Shifu.Tape.Memory, server: storage}, plugins: [Slow]]

  defp play(options, storage, id) do
    Stress.seed(options, id)
    {:ok, log} = Agent.start_link(fn -> [] end)
    plans = for _caller <- 1..4, do: plan()
    kills = for _kill <- 1..:rand.uniform(3), do: {:rand.uniform(4) - 1, :rand.uniform(6) - 1}

    callers =
      for {plan, caller} <- Enum.with_index(plans) do
        spawn_monitor(fn -> call(plan, caller, log, storage, id) end)
      end

    Enum.each(kills, fn {caller, wait} ->
      Process.sleep(wait)
      callers |> Enum.at(caller) |> elem(0) |> Process.exit(:kill)
    end)

    Stress.Watchdog.waiting("the callers to end")
    Enum.each(callers, &await_end(options, storage, id, &1))
    ops = ops(Agent.get(log, &Enum.reverse/1))
    Agent.stop(log)
    count(ops)

    # A killed caller may still have a Session come up, or go down, after this.
    Stress.Watchdog.waiting("the last starts and closes, and for no process to be left")
    settle(options, storage, id, ops)
  end

  defp plan do
    for _step <- 1..:rand.uniform(4) do
      {Enum.random([:start, :close]), Enum.random([0, 0, 0, 1, 2])}
    end
  end

  defp call(plan, caller, log, storage, id) do
    Enum.each(Enum.with_index(plan), fn {{what, wait}, step} ->
      Process.sleep(wait)
      op = {caller, step}
      Agent.update(log, &[{:invoke, op, what} | &1])
      answer = apply_op(what, storage, id)
      Agent.update(log, &[{:answer, op, answer} | &1])
    end)
  end

  defp apply_op(:start, storage, id) do
    case Shifu.start_session(start_options(storage, id)) do
      {:ok, _session} -> :ok
      {:error, {:already_started, pid}} when is_pid(pid) -> :already_started
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_op(:close, _storage, id), do: Shifu.close_session(id)

  defp await_end(options, storage, id, {pid, monitor}) do
    receive do
      {:DOWN, ^monitor, :process, ^pid, reason} when reason in [:normal, :killed, :noproc] ->
        :ok

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        Stress.fail(
          options,
          "a caller of #{id} broke: #{inspect(reason)}",
          Stress.in_order(tape(storage, id))
        )
    after
      10_000 ->
        Stress.fail(options, "a call of #{id} never returns", Stress.in_order(tape(storage, id)))
    end
  end

  # Each with the place in the log where it began and where it was answered, `:never`
  # for a caller that was killed.
  defp ops(log) do
    log
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn
      {{:invoke, op, what}, at}, ops ->
        Map.put(ops, op, %{what: what, from: at, to: :never, answer: :never})

      {{:answer, op, answer}, at}, ops ->
        Map.update!(ops, op, &%{&1 | to: at, answer: answer})
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.from)
  end

  defp count(ops) do
    counted =
      Enum.reduce(ops, Process.get(:ops), fn op, counted ->
        Map.update(counted, {op.what, op.answer}, 1, &(&1 + 1))
      end)

    Process.put(:ops, counted)
  end

  # A start of the application after all callers are gone: it finds a Session or
  # begins one. Then it is closed, started and closed again.
  defp settle(options, storage, id, ops) do
    probe = fn what ->
      at = 1_000_000 + 2 * System.unique_integer([:positive, :monotonic])
      %{what: what, from: at, to: at + 1, answer: apply_op(what, storage, id)}
    end

    probes = [probe.(:start), probe.(:close), probe.(:start), probe.(:close)]
    history = ops ++ probes

    cond do
      not explained?(history) ->
        problem = "no order explains the answers of #{id}:\n" <> show(history)
        Stress.fail(options, problem, Stress.in_order(tape(storage, id)))

      Stress.await(&Stress.nothing_left?/0) != true ->
        left = Registry.select(Shifu.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
        problem = "processes are left after #{id}: #{inspect(left)}\n" <> show(history)
        Stress.fail(options, problem, Stress.in_order(tape(storage, id)))

      true ->
        :ok
    end
  end

  defp show(history) do
    Enum.map_join(history, "\n", &"  #{&1.from}-#{&1.to} #{&1.what}: #{inspect(&1.answer)}")
  end

  # Looks for an order: one operation after the other takes effect, none before one
  # that was answered before it began. Those without an answer can be left out.
  # `:down` or `{:down, closer}` or `:up` is what there is so far.
  defp explained?(history) do
    ops = Map.new(Enum.with_index(history), fn {op, i} -> {i, op} end)
    search(ops, :down, MapSet.new(), MapSet.new()) == :found
  end

  defp search(ops, state, done, seen) do
    open = for {i, op} <- ops, i not in done, do: {i, op}

    cond do
      Enum.all?(open, fn {_i, op} -> op.to == :never end) -> :found
      {state, done} in seen -> {:not_found, seen}
      true -> try_each(ops, state, done, MapSet.put(seen, {state, done}), open)
    end
  end

  defp try_each(ops, state, done, seen, open) do
    first_end = open |> Enum.map(fn {_i, op} -> op.to end) |> Enum.min()

    open
    |> Enum.filter(fn {_i, op} -> first_end == :never or op.from < first_end end)
    |> Enum.reduce_while({:not_found, seen}, fn {i, op}, {:not_found, seen} ->
      with {:ok, next} <- step(state, op, i, ops),
           :found <- search(ops, next, MapSet.put(done, i), seen) do
        {:halt, :found}
      else
        :no -> {:cont, {:not_found, seen}}
        {:not_found, seen} -> {:cont, {:not_found, seen}}
      end
    end)
  end

  defp step(:up, %{what: :start, answer: answer}, _i, _ops)
       when answer in [:already_started, :never],
       do: {:ok, :up}

  defp step(:up, %{what: :close, answer: answer}, i, _ops) when answer in [:ok, :never],
    do: {:ok, {:down, i}}

  defp step(down, %{what: :start, answer: answer}, _i, _ops)
       when down != :up and answer in [:ok, :never],
       do: {:ok, :up}

  # Begun, and closed by somebody while it was still asked for `init`.
  defp step(down, %{what: :start, answer: {:error, reason}} = op, _i, ops)
       when down != :up and reason in [:shutdown, :noproc] do
    closed? = Enum.any?(Map.values(ops), &(&1.what == :close and overlap?(op, &1)))
    if closed?, do: {:ok, :up}, else: :no
  end

  defp step(down, %{what: :close, answer: answer}, _i, _ops)
       when down != :up and answer in [{:error, :not_found}, :never],
       do: {:ok, down}

  # Both closed it, at the same time.
  defp step({:down, closer}, %{what: :close, answer: :ok} = op, _i, ops) do
    if overlap?(op, ops[closer]), do: {:ok, {:down, closer}}, else: :no
  end

  defp step(_state, _op, _i, _ops), do: :no

  defp overlap?(a, b), do: a.from < b.to and b.from < a.to
end

Stress.StartClose.main(System.argv())
