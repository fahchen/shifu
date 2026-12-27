defmodule Shifu.Kernel.ToolRunnerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.ToolRunner

  @moduletag :capture_log

  setup context do
    %{name: {:call, "#{inspect(context.module)} #{context.test}", 2}}
  end

  defp start(name, run, deadline \\ :infinity) do
    job = %{branch: self(), name: name, run: run, deadline: deadline}
    {:ok, pid} = start_supervised({ToolRunner, job})
    pid
  end

  # What a cast looks like to a process that isn't a GenServer.
  defp report(pid) do
    assert_receive {:"$gen_cast", {:result, ^pid, result}}
    result
  end

  defp wait_until(fun), do: if(fun.(), do: :ok, else: wait_until(fun))

  test "is found by its name, and keeps the result until it is written", %{name: name} do
    test = self()

    pid =
      start(name, fn ->
        send(test, {:found, Names.whereis(name)})
        {:ok, 1, []}
      end)

    assert ToolRunner.begin(pid) == :ok
    assert_receive {:found, ^pid}
    assert report(pid) == {:ok, 1, []}

    assert ToolRunner.find(name) == {pid, {:infinity, :done}}
    assert ToolRunner.attach(pid, :done) == :ok
    assert report(pid) == {:ok, 1, []}

    monitor = Process.monitor(pid)
    assert ToolRunner.release(pid) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
    assert ToolRunner.find(name) == nil
  end

  test "begins once, for whichever agent comes first", %{name: name} do
    test = self()

    run = fn ->
      send(test, {:ran, ToolRunner.find(name)})
      receive(do: (message -> message))
    end

    pid = start(name, run, 7)
    refute_received {:ran, _found}
    assert ToolRunner.find(name) == {pid, {7, :waiting}}

    # The agent that started it is gone, the next one finds it.
    assert ToolRunner.attach(pid, :waiting) == :ok
    assert_receive {:ran, {^pid, {7, :running}}}

    # So does one after that. The tool doesn't notice.
    assert ToolRunner.attach(pid, :running) == :ok
    send(pid, :result)
    assert report(pid) == :result
    refute_received {:ran, _found}
  end

  test "reports that the work broke, without a stacktrace", %{name: name} do
    pid = start(name, fn -> raise "oops" end)
    assert ToolRunner.begin(pid) == :ok
    assert report(pid) == {:error, {:exit, "** (RuntimeError) oops"}, []}
    assert Process.alive?(pid)
  end

  test "runs the work once, even if two agents have it begin", %{name: name} do
    test = self()
    pid = start(name, fn -> {:ok, send(test, :ran), []} end)
    assert ToolRunner.begin(pid) == :ok
    assert ToolRunner.attach(pid, :waiting) == :ok
    assert report(pid) == {:ok, :ran, []}
    assert :sys.get_state(pid) == {:done, self(), {:ok, :ran, []}}
    assert_received :ran
    refute_received _anything
  end

  test "lets the tool receive messages, and drops those that come too late", %{name: name} do
    test = self()

    run = fn ->
      Process.flag(:trap_exit, true)
      ref = make_ref()
      send(test, {:ready, self(), ref})
      chunks = for _chunk <- 1..2, do: receive(do: ({^ref, chunk} -> chunk))
      # Its end comes when nobody waits for it any more.
      spawn_link(fn -> exit(:oops) end)
      {:ok, chunks, []}
    end

    pid = start(name, run)
    assert ToolRunner.begin(pid) == :ok
    assert_receive {:ready, ^pid, ref}
    send(pid, :stray)
    GenServer.cast(pid, :stray)
    send(pid, {:"$gen_call", {test, make_ref()}, :stray})
    for chunk <- 1..3, do: send(pid, {ref, chunk})
    assert report(pid) == {:ok, [1, 2], []}

    assert ToolRunner.attach(pid, :done) == :ok
    assert report(pid) == {:ok, [1, 2], []}
    assert ToolRunner.find(name) == {pid, {:infinity, :done}}
    refute_received _anything
  end

  describe "a monitor tells why it ended" do
    test "before the work", %{name: name} do
      pid = start(name, fn -> :never end)
      monitor = Process.monitor(pid)
      Process.exit(pid, :oops)
      assert ToolRunner.begin(pid) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^pid, :oops}
      refute_received _anything
    end

    test "during the work, with a process that is linked", %{name: name} do
      pid =
        start(name, fn ->
          spawn_link(fn -> exit(:oops) end)
          Process.sleep(:infinity)
        end)

      monitor = Process.monitor(pid)
      assert ToolRunner.begin(pid) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^pid, :oops}
      refute_received _anything
    end
  end

  test "keeps what it works on out of the log if it breaks", %{name: name} do
    job = %{
      branch: self(),
      name: name,
      run: fn -> {:ok, "whisper of the runner", []} end,
      deadline: :infinity
    }

    {:ok, pid} = ToolRunner.start_link(job)
    Process.unlink(pid)
    assert ToolRunner.begin(pid) == :ok
    assert report(pid) == {:ok, "whisper of the runner", []}
    monitor = Process.monitor(pid)

    log =
      capture_log(fn ->
        # Its supervisor broke, and the tool traps exits.
        send(pid, {:EXIT, self(), :oops})
        assert_receive {:DOWN, ^monitor, :process, ^pid, :oops}
      end)

    assert log =~ inspect(name)
    refute log =~ "whisper of the runner"
  end

  describe "halt" do
    setup %{name: name} do
      supervisor = start_supervised!(DynamicSupervisor)

      start = fn run ->
        job = %{branch: self(), name: name, run: run, deadline: :infinity}
        {:ok, pid} = DynamicSupervisor.start_child(supervisor, {ToolRunner, job})
        pid
      end

      %{supervisor: supervisor, start: start}
    end

    test "ends the work, whatever it traps", %{name: name, supervisor: supervisor, start: start} do
      test = self()

      pid =
        start.(fn ->
          Process.flag(:trap_exit, true)
          send(test, :trapping)
          Process.sleep(:infinity)
        end)

      assert ToolRunner.begin(pid) == :ok
      assert_receive :trapping
      assert ToolRunner.halt(supervisor, name) == :ended
      refute Process.alive?(pid)
      refute_received _anything
    end

    test "ends the work without a supervisor to tell", %{name: name} do
      job = %{branch: self(), name: name, run: fn -> :never end, deadline: :infinity}
      {:ok, pid} = ToolRunner.start_link(job)
      Process.unlink(pid)
      monitor = Process.monitor(pid)

      assert ToolRunner.halt({:via, Registry, {Shifu.Registry, {:none, name}}}, name) == :ended
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    end

    test "ends one that didn't begin", %{name: name, supervisor: supervisor, start: start} do
      pid = start.(fn -> :never end)
      assert ToolRunner.halt(supervisor, name) == :ended
      refute Process.alive?(pid)
    end

    test "returns a result that was there first, and leaves the worker to it", context do
      pid = context.start.(fn -> {:ok, 1, []} end)
      assert ToolRunner.begin(pid) == :ok
      assert report(pid) == {:ok, 1, []}
      assert ToolRunner.halt(context.supervisor, context.name) == {:ok, {:ok, 1, []}}
      assert Process.alive?(pid)
      refute_received _anything
    end

    test "says so if there is none", %{name: name, supervisor: supervisor, start: start} do
      assert ToolRunner.halt(supervisor, name) == :gone

      # It dies while it is asked.
      pid = start.(fn -> {:ok, 1, []} end)
      assert ToolRunner.begin(pid) == :ok
      assert report(pid) == {:ok, 1, []}
      :ok = :sys.suspend(pid)
      halt = Task.async(fn -> ToolRunner.halt(supervisor, name) end)
      wait_until(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end)
      Process.exit(pid, :kill)
      assert Task.await(halt) == :gone
    end
  end

  test "tells why a process ended" do
    assert ToolRunner.crashed(:killed) == {:error, {:exit, "killed"}, []}
    crash = {%RuntimeError{message: "oops"}, []}
    assert ToolRunner.crashed(crash) == {:error, {:exit, "** (RuntimeError) oops"}, []}
  end
end
