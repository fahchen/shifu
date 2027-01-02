defmodule Shifu.NeverOpenedTest do
  use Shifu.SessionCase, async: true

  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Kernel.Names

  setup context do
    on_exit(fn -> assert Shifu.ForkRules.problems(Forked.tape(context)) == [] end)
    :ok
  end

  test "a fork that has worked isn't noted as never opened", context do
    session = start(context, plugins: Forked.plugins(), toolbox: Forked.toolbox(self()))
    test = self()

    # The next read of the Tape hangs, as on a storage that is slow.
    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reads, self()})
      receive(do: (:go_on -> :ok))
    end)

    spawn_link(fn -> Shifu.subscribe(session) end)
    assert_receive {:reads, reader}
    {:ok, _id} = Shifu.fork(session, "a", id: "a", meta: %{wake: false})
    fork = await(fn -> Forked.name(context, "a") end)
    await(fn -> Enum.any?(Forked.line(context, fork), &(&1.type == :fork_reported)) end)
    pid = Names.whereis({:thread, Names.line(context.id, fork)})

    closing = Task.async(fn -> Shifu.close_fork(session, fork) end)

    # The line takes the close, or ends the fork while that read still hangs.
    await(
      fn ->
        closing?(context, fork) or Forked.outcome(context, "a") != nil or
          (is_pid(pid) and not Process.alive?(pid))
      end,
      2_000
    )

    if closing?(context, fork), do: send(thread(context), {:fork_timeout, fork, :close})
    send(reader, :go_on)
    assert Task.await(closing) == :ok

    assert List.last(Forked.line(context, fork)).type == :fork_closed
    assert {:ok, _text} = Forked.outcome(context, "a")

    refute Enum.any?(Forked.tape(context), fn
             %{type: :call_finished, data: %{meta: %{opened: false}}} -> true
             _other -> false
           end)
  end

  test "a stop doesn't say a fork never opened if its line is on the Tape", context do
    session = start(context, plugins: Forked.plugins(), toolbox: Forked.toolbox(self()))
    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reads, self()})
      receive(do: (:go_on -> :ok))
    end)

    spawn_link(fn -> Shifu.subscribe(session) end)
    assert_receive {:reads, reader}
    {:ok, _id} = Shifu.fork(session, "wait a", id: "a", meta: %{wake: false})
    fork = await(fn -> Forked.name(context, "a") end)
    await(fn -> Enum.any?(Forked.line(context, fork), &(&1.type == :fork_started)) end)
    opening = Shifu.Kernel.Lines.opening(fork)

    assert Shifu.stop(session, "s1", opening) == :ok
    send(thread(context), {:fork_timeout, fork, opening})
    send(reader, :go_on)

    assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}

    refute Enum.any?(Forked.tape(context), fn
             %{type: :call_finished, data: %{meta: %{opened: false}}} -> true
             _other -> false
           end)
  end

  test "closing a fork that looks unopened waits if the Tape can't be read", context do
    session = start(context, plugins: Forked.plugins(), toolbox: Forked.toolbox(self()))
    slow = {Shifu.Starting, fun: Shifu.Starting.waits(self())}

    plugins =
      Shifu.Held.name([slow, {Shifu.Toolbox, tools: Forked.toolbox(self())}, Shifu.SmallLoop])

    {:ok, _id} = Shifu.fork(session, "a", id: "a", plugins: plugins, meta: %{wake: false})
    assert_receive {:starting, child}
    fork = await(fn -> Forked.name(context, "a") end)

    for _time <- 1..20, do: FaultyTape.break(context.faults, :read, :error)
    closing = Task.async(fn -> Shifu.close_fork(session, fork) end)
    await(fn -> match?(%{state: :storage_down}, Shifu.status(session)) end)
    send(child, :go_on)
    Task.shutdown(closing, 1_000)
  end

  test "ending a fork that looks unopened waits if the Tape can't be read", context do
    session = start(context, plugins: Forked.plugins(), toolbox: Forked.toolbox(self()))
    slow = {Shifu.Starting, fun: Shifu.Starting.waits(self())}

    plugins =
      Shifu.Held.name([slow, {Shifu.Toolbox, tools: Forked.toolbox(self())}, Shifu.SmallLoop])

    {:ok, _id} = Shifu.fork(session, "a", id: "a", plugins: plugins, meta: %{wake: false})
    assert_receive {:starting, child}
    fork = await(fn -> Forked.name(context, "a") end)
    opening = Shifu.Kernel.Lines.opening(fork)

    for _time <- 1..20, do: FaultyTape.break(context.faults, :read, :error)
    assert Shifu.stop(session, "s1", opening) == :ok
    send(thread(context), {:fork_timeout, fork, opening})
    await(fn -> match?(%{state: :storage_down}, Shifu.status(session)) end)
    send(child, :go_on)
  end

  defp closing?(context, fork) do
    is_map_key(:sys.get_state(thread(context)).runtime.forks.closing, fork)
  end
end
