defmodule Shifu.RestartTest do
  # A Run that is cut off goes on.
  use Shifu.SessionCase, async: true

  @moduletag :capture_log

  alias Shifu.Caller
  alias Shifu.Kernel.Names

  defp blocks(test, opts \\ []) do
    run = fn _args, %{call_id: id} ->
      send(test, {:runs, id, self()})
      receive(do: (result -> result))
    end

    [run: run] ++ opts
  end

  defp open(context, tools, calls, opts \\ []) do
    start(context, [plugins: [{Caller, calls: calls}], toolbox: tools] ++ opts)
  end

  defp kill_run(context) do
    {pid, _monitor} = await(fn -> :sys.get_state(thread(context)).runtime.run end)
    Process.exit(pid, :kill)
  end

  defp entry(context, type), do: for(%{type: ^type, data: data} <- entries(context), do: data)

  test "after its process broke, with the tool that nobody can tell about", context do
    session = open(context, %{"a" => blocks(self())}, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, pid}
    monitor = Process.monitor(pid)
    kill_run(context)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    await(fn -> :run_finished in types(context) end)

    assert [
             :run_started,
             :input_received,
             :call_requested,
             :call_finished,
             :run_restarted,
             :run_finished
           ] =
             types(context)

    assert [%{call_id: ^id, outcome: :unknown, value: :lost}] = entry(context, :call_finished)
    assert [%{reason: :run_crashed, kept: []}] = entry(context, :run_restarted)
    assert Shifu.call_state(session, id) == {:ok, {:unknown, :lost}}
  end

  test "with a try that is left", context do
    session =
      open(context, %{"a" => blocks(self(), max_retries: 1, retry_delay: 1)}, [{"a", %{}, []}])

    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    kill_run(context)
    assert_receive {:runs, ^id, pid}
    assert Shifu.call_state(session, id) == {:ok, :running}
    send(pid, {:ok, "done"})
    await(fn -> :run_finished in types(context) end)
    assert [%{outcome: :ok, value: "done"}] = entry(context, :call_finished)
    assert [%{status: :completed}] = entry(context, :run_finished)
  end

  test "after the thread broke, and nobody has written how the call ended", context do
    session = open(context, %{"a" => blocks(self())}, [{"a", %{}, []}])
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    Process.exit(thread(context), :kill)
    await(fn -> :run_finished in types(context) end)

    assert [:run_started, :input_received, :call_requested, :run_restarted, :run_finished] =
             types(context)

    assert [%{reason: :thread_restarted}] = entry(context, :run_restarted)
    assert Shifu.call_state(session, id) == {:ok, {:unknown, :lost}}
    assert Shifu.call_state(session, {"main", 1}) == {:rejected, :not_found}
  end

  test "after the Session was closed, which doesn't count", context do
    tools = %{"a" => blocks(self(), max_retries: 1), "b" => blocks(self())}
    options = [plugins: [{Caller, calls: [{"a", %{}, []}, {"b", %{}, []}]}], toolbox: tools]
    session = start(context, options)
    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, one, _pid}
    assert_receive {:runs, other, _pid}
    :ok = Shifu.close_session(context.id)
    assert [%{call_id: lost, outcome: :unknown}] = entry(context, :call_finished)
    assert :session_closed = List.last(types(context))
    start(context, options)
    assert [again] = [one, other] -- [lost]
    assert_receive {:runs, ^again, pid}
    assert [%{reason: :session_closed}] = entry(context, :run_restarted)
    send(pid, {:ok, 1})
    await(fn -> :run_finished in types(context) end)
  end

  test "no more than so often in a row", context do
    session =
      open(context, %{"a" => blocks(self(), max_retries: 9)}, [{"a", %{}, []}],
        max_run_restarts: 2
      )

    :ok = send_and_wait(session, "m1", "hi")
    assert_receive {:runs, id, _pid}
    kill_run(context)
    assert_receive {:runs, ^id, _pid}
    Process.exit(thread(context), :kill)
    assert_receive {:runs, ^id, _pid}
    kill_run(context)
    await(fn -> :run_finished in types(context) end)
    assert [%{status: :crashed, reason: :max_run_restarts}] = entry(context, :run_finished)
    assert length(entry(context, :run_restarted)) == 2
    assert Shifu.status(session).run == nil
    assert Names.whereis({:thread, context.id})
  end
end
