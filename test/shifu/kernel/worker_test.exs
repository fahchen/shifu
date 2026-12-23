defmodule Shifu.Kernel.WorkerTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Worker

  defp start(name, run),
    do: start_supervised({Worker, %{agent: self(), tag: :tag, name: name, run: run}})

  # What a cast looks like to a process that isn't a GenServer.
  defp report(pid) do
    assert_receive {:"$gen_cast", {:tag, ^pid, result}}
    result
  end

  test "reports the result and is done" do
    assert {:ok, pid} = start(nil, fn -> 1 + 1 end)
    monitor = Process.monitor(pid)
    assert Worker.begin(pid) == :ok
    assert report(pid) == 2
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  test "with a name it can be found, and keeps the result until it is written" do
    name = {:call, "#{__MODULE__}", 2}
    test = self()

    run = fn ->
      send(test, {:found, Names.whereis(name)})
      :done
    end

    assert {:ok, pid} = start(name, run)
    assert Worker.begin(pid) == :ok
    assert_receive {:found, ^pid}
    assert report(pid) == :done

    assert Worker.attach(pid) == :ok
    assert report(pid) == :done
    assert Names.whereis(name) == pid

    monitor = Process.monitor(pid)
    assert Worker.release(pid) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
  end

  test "begins once, for whichever agent comes first" do
    test = self()
    name = {:call, "#{__MODULE__}", 3}
    assert {:ok, pid} = start(name, fn -> send(test, :ran) end)
    refute_received :ran

    # The agent that started it is gone, the next one finds it.
    assert Worker.attach(pid) == :ok
    assert Worker.begin(pid) == :ok
    assert Worker.attach(pid) == :ok
    assert_receive :ran
    for _report <- 1..2, do: assert(report(pid) == :ran)
    refute_received :ran
  end
end
