defmodule Shifu.Tape.Jsonl.LimitTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Shifu.SessionCase, only: [await: 1]

  alias Shifu.Tape.Jsonl.Limit

  # Tells the test who does the work.
  defp work(fun) do
    test = self()

    fn ->
      send(test, {:worker, self()})
      fun.()
    end
  end

  defp worker do
    assert_received {:worker, worker}
    worker
  end

  defp hang, do: Process.sleep(:infinity)

  test "work that is done in time has its result, from a process of its own" do
    for timeout <- [5_000, :infinity] do
      assert Limit.run(timeout, work(fn -> {:ok, 1} end)) == {:ok, 1}
      worker = worker()
      refute worker == self()
      refute Process.alive?(worker)
    end

    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "work that hangs is ended, and leaves nothing" do
    assert Limit.run(100, work(&hang/0)) == {:error, :timeout}
    worker = worker()
    await(fn -> not Process.alive?(worker) end)
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "each step has the time for itself" do
    steps = fn ->
      for step <- 1..12 do
        Process.sleep(50)
        Limit.further()
        step
      end
    end

    # All of them together take longer than that.
    assert Limit.run(400, steps) == Enum.to_list(1..12)
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "work that goes on and then hangs is ended" do
    steps = fn ->
      Process.sleep(50)
      Limit.further()
      hang()
    end

    assert Limit.run(100, work(steps)) == {:error, :timeout}
    worker = worker()
    await(fn -> not Process.alive?(worker) end)
  end

  test "a step outside of it changes nothing" do
    assert Limit.further() == :ok
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "work that breaks breaks whoever waits, and the log has nothing of what it was" do
    log =
      capture_log(fn ->
        first = fn -> Enum.map([%{text: "whisper"}], &List.first/1) end
        assert {:error, :function_clause, [{List, :first, _args, _at} | _callers]} = broken(first)
        assert {:throw, :oops, [_call | _callers]} = broken(fn -> throw(:oops) end)
        assert {:exit, :oops, [_call | _callers]} = broken(fn -> exit(:oops) end)
      end)

    refute log =~ "whisper"
  end

  test "work ends with whoever waits, and the other way round" do
    for victim <- [:caller, :worker] do
      test = self()
      {caller, monitor} = spawn_monitor(fn -> Limit.run(5_000, fn -> hang(test) end) end)
      assert_receive {:worker, worker}
      other = Process.monitor(worker)

      Process.exit(%{caller: caller, worker: worker}[victim], :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
      assert_receive {:DOWN, ^other, :process, ^worker, :killed}
    end
  end

  defp hang(test) do
    send(test, {:worker, self()})
    hang()
  end

  defp broken(fun) do
    Limit.run(5_000, fun)
  catch
    kind, reason -> {kind, reason, __STACKTRACE__}
  end
end
