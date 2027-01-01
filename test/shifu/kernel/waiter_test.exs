defmodule Shifu.Kernel.WaiterTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Waiter

  test "keeps what it is told until somebody waits, also if the Session is gone by then" do
    {:ok, waiter} = Waiter.start()
    :ok = Waiter.tell(waiter, {:error, :no_network})
    session = spawn(fn -> :ok end)
    assert Waiter.await(waiter, session) == {:error, :no_network}
  end

  test "ends with who began the start" do
    test = self()

    caller =
      spawn(fn ->
        send(test, Waiter.start())
        Process.sleep(:infinity)
      end)

    assert_receive {:ok, waiter}
    monitor = Process.monitor(waiter)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^waiter, :normal}
  end
end
