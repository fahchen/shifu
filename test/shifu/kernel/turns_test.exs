defmodule Shifu.Kernel.TurnsTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Turns

  @moduletag :capture_log

  setup context, do: %{id: "#{context.module}.#{context.test}"}

  # Tells the test when it runs, and returns what the test says.
  defp job(name) do
    test = self()

    fn ->
      send(test, {:runs, name, self()})
      receive(do: ({:return, result} -> result))
    end
  end

  defp run(id, name) do
    job = job(name)
    Task.async(fn -> Turns.run(id, job) end)
  end

  defp waiting(id, many) do
    queue = :sys.get_state(Turns).waiting[id]
    if queue == nil or :queue.len(queue) != many, do: waiting(id, many)
  end

  test "runs one job of an ID after the other, in the order they came", %{id: id} do
    one = run(id, 1)
    assert_receive {:runs, 1, first}
    two = run(id, 2)
    waiting(id, 1)
    three = run(id, 3)
    waiting(id, 2)
    refute_received {:runs, _name, _pid}

    send(first, {:return, :a})
    assert Task.await(one) == :a
    assert_receive {:runs, 2, second}
    refute_received {:runs, 3, _pid}

    send(second, {:return, :b})
    assert Task.await(two) == :b
    assert_receive {:runs, 3, third}
    send(third, {:return, :c})
    assert Task.await(three) == :c
    refute is_map_key(:sys.get_state(Turns).waiting, id)
  end

  test "has other IDs not wait", %{id: id} do
    slow = run(id, 1)
    assert_receive {:runs, 1, pid}
    assert Turns.run(id <> " 2", fn -> :done end) == :done
    send(pid, {:return, :ok})
    assert Task.await(slow) == :ok
  end

  test "goes on after a job that broke", %{id: id} do
    one = run(id, 1)
    assert_receive {:runs, 1, pid}
    two = run(id, 2)
    waiting(id, 1)
    Process.exit(pid, :kill)
    assert Task.await(one) == {:error, {:exit, :killed}}
    assert_receive {:runs, 2, pid}
    send(pid, {:return, :ok})
    assert Task.await(two) == :ok
  end
end
