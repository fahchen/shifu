defmodule Shifu.NeverOpenedTest do
  @moduledoc """
  A call says that its fork was never opened only if nobody has heard of that. What was heard
  may still wait, until something else is read.
  """

  use Shifu.SessionCase, async: true

  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Held
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Runtime
  alias Shifu.SmallLoop
  alias Shifu.Starting
  alias Shifu.Toolbox

  setup context do
    on_exit(fn -> assert Shifu.ForkRules.problems(Forked.tape(context)) == [] end)
    session = start(context, plugins: Forked.plugins(), toolbox: Forked.toolbox(self()))
    %{session: session}
  end

  # What the main line hears waits until the test lets the read of a follower go on.
  defp hold_read(context) do
    test = self()

    FaultyTape.break(context.faults, :read, fn _id, _seen, _opts ->
      send(test, {:reads, self()})
      receive(do: (:go_on -> :ok))
    end)

    spawn_link(fn -> Shifu.subscribe(context.session) end)
    assert_receive {:reads, reader}
    reader
  end

  defp fork_named(context), do: await(fn -> Forked.name(context, "a") end)

  defp written(context, fork, type),
    do: await(fn -> Enum.find(Forked.line(context, fork), &(&1.type == type)) end)

  defp main(context), do: :sys.get_state(thread(context)).runtime

  # As if it had been asked to stop long ago.
  defp stop_in_vain(context, fork) do
    call = Lines.opening(fork)
    assert Shifu.stop(context.session, "s1", call) == :ok
    send(thread(context), {:fork_timeout, fork, call})
    assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
  end

  defp never_opened?(context),
    do: Enum.any?(Forked.tape(context), &match?(%{data: %{meta: %{opened: false}}}, &1))

  test "not of one that has worked", context do
    reader = hold_read(context)
    {:ok, _ref} = Shifu.fork(context.session, "a", id: "a", meta: %{wake: false})
    fork = fork_named(context)
    written(context, fork, :fork_reported)
    monitor = Process.monitor(Names.whereis({:thread, Names.line(context.id, fork)}))

    closing = Task.async(fn -> Shifu.close_fork(context.session, fork) end)
    await(fn -> is_map_key(main(context).forks.closing, fork) end)
    send(thread(context), {:fork_timeout, fork, :close})
    assert_receive {:DOWN, ^monitor, :process, _pid, :shutdown}
    send(reader, :go_on)

    assert Task.await(closing) == :ok
    assert List.last(Forked.line(context, fork)).type == :fork_closed
    assert {:ok, _text} = await(fn -> Forked.outcome(context, "a") end)
    refute never_opened?(context)
  end

  test "not of one that is stopped and has begun", context do
    reader = hold_read(context)
    {:ok, _ref} = Shifu.fork(context.session, "wait a", id: "a", meta: %{wake: false})
    fork = fork_named(context)
    written(context, fork, :fork_started)
    await(fn -> Runtime.heard_of?(main(context), fork) end)

    stop_in_vain(context, fork)
    refute never_opened?(context)
    send(reader, :go_on)
  end

  test "of one that is stopped before it has begun", context do
    slow = {Starting, fun: Starting.waits(self())}
    plugins = Held.name([slow, {Toolbox, tools: Forked.toolbox(self())}, SmallLoop])
    {:ok, _ref} = Shifu.fork(context.session, "a", id: "a", plugins: plugins)
    assert_receive {:starting, _child}
    fork = fork_named(context)

    stop_in_vain(context, fork)
    assert Forked.line(context, fork) == []
    assert never_opened?(context)
  end
end
