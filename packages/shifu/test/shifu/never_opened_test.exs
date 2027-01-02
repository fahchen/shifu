defmodule Shifu.NeverOpenedTest do
  @moduledoc "A call says that its fork was never opened only if that has nothing on the Tape."

  use Shifu.SessionCase, async: true

  alias Shifu.Entry
  alias Shifu.FaultyTape
  alias Shifu.Forked
  alias Shifu.Held
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.SmallLoop
  alias Shifu.Starting
  alias Shifu.Toolbox

  setup context do
    on_exit(fn -> assert Shifu.ForkRules.problems(Forked.tape(context)) == [] end)
    session = start(context, plugins: Forked.plugins(), toolbox: Forked.toolbox(self()))
    %{session: session}
  end

  # Until the test lets the read of a follower go on, the main line hears nothing of a fork.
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

  # A fork that waits for a plugin, so it has written nothing.
  defp unopened(context) do
    slow = {Starting, fun: Starting.waits(self())}
    plugins = Held.name([slow, {Toolbox, tools: Forked.toolbox(self())}, SmallLoop])
    {:ok, _ref} = Shifu.fork(context.session, "a", id: "a", plugins: plugins)
    assert_receive {:starting, _child}
    fork_named(context)
  end

  defp never_opened?(context) do
    Enum.any?(Forked.tape(context), &match?(%{data: %{meta: %{opened: false}}}, &1))
  end

  test "not of one that has worked", context do
    reader = hold_read(context)
    {:ok, _ref} = Shifu.fork(context.session, "a", id: "a", meta: %{wake: false})
    fork = fork_named(context)
    written(context, fork, :fork_reported)
    monitor = Process.monitor(Names.whereis({:thread, Names.line(context.id, fork)}))

    closing = Task.async(fn -> Shifu.close_fork(context.session, fork) end)
    await(fn -> is_map_key(:sys.get_state(thread(context)).runtime.forks.closing, fork) end)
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

    assert Shifu.stop(context.session, "s1", Lines.opening(fork)) == :ok
    send(thread(context), {:fork_timeout, fork, Lines.opening(fork)})
    assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
    refute never_opened?(context)
    send(reader, :go_on)
  end

  test "not of one that broke before it could tell that it has begun", context do
    began? = fn [_id, _line, _last, new, _opts] -> Enum.any?(new, &(&1.type == :fork_started)) end

    cut = fn ->
      [%{line: fork} | _others] = Enum.filter(Forked.tape(context), &(&1.type == :fork_started))
      Process.exit(Names.whereis({:session, Names.line(context.id, fork)}), :kill)
      Process.exit(self(), :kill)
    end

    FaultyTape.break_if(context.faults, :append, began?, {:after, cut})
    {:ok, _ref} = Shifu.fork(context.session, "a", id: "a")

    fork = fork_named(context)
    assert %Entry{data: %{reason: {:failed, _killed}}} = written(context, fork, :fork_closed)
    assert {:error, _killed} = await(fn -> Forked.outcome(context, "a") end)
    refute never_opened?(context)
  end

  test "of one that is closed before it has begun, once the Tape can be read", context do
    fork = unopened(context)
    fail_to_look(context)
    closing = Task.async(fn -> Shifu.close_fork(context.session, fork) end)
    end_in_vain(context, fork)

    assert Task.await(closing) == :ok
    assert Forked.outcome(context, "a") == {:cancelled, nil}
    assert Forked.line(context, fork) == []
    assert never_opened?(context)
  end

  test "of one that is stopped before it has begun, once the Tape can be read", context do
    fork = unopened(context)
    assert Shifu.stop(context.session, "s1", Lines.opening(fork)) == :ok
    fail_to_look(context)
    end_in_vain(context, fork)

    # Nothing is noted without that, so the fork starts again and is stopped again.
    assert_receive {:starting, _child}
    assert Forked.outcome(context, "a") == nil
    end_in_vain(context, fork)

    assert await(fn -> Forked.outcome(context, "a") end) == {:cancelled, nil}
    assert Forked.line(context, fork) == []
    assert never_opened?(context)
  end

  # The fork itself has nothing of the Tape yet, and may read it at the same time.
  defp fail_to_look(context),
    do:
      FaultyTape.break_if(context.faults, :read, fn [_id, seen, _opts] -> seen != %{} end, :error)

  # As if it had been asked to stop long ago.
  defp end_in_vain(context, fork) do
    call = Lines.opening(fork)
    stopped? = &match?(%{calls: %{open: %{^call => %{stop?: true}}}}, &1)
    await(fn -> stopped?.(:sys.get_state(thread(context)).runtime) end)
    send(thread(context), {:fork_timeout, fork, call})
  end
end
