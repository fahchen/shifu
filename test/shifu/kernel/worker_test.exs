defmodule Shifu.Kernel.WorkerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Worker

  @moduletag :capture_log

  setup context do
    %{name: {:call, "#{inspect(context.module)} #{context.test}", 2}}
  end

  defp start(name, run, deadline \\ :infinity) do
    job = %{agent: self(), name: name, run: run, deadline: deadline}
    {:ok, pid} = start_supervised({Worker, job})
    pid
  end

  # What a cast looks like to a process that isn't a GenServer.
  defp report(pid) do
    assert_receive {:"$gen_cast", {:result, ^pid, result}}
    result
  end

  test "is found by its name, and keeps the result until it is written", %{name: name} do
    test = self()

    pid =
      start(name, fn ->
        send(test, {:found, Names.whereis(name)})
        {:ok, 1, []}
      end)

    assert Worker.begin(pid) == :ok
    assert_receive {:found, ^pid}
    assert report(pid) == {:ok, 1, []}

    assert Worker.find(name) == {pid, {:infinity, :done}}
    assert Worker.attach(pid, :done) == :ok
    assert report(pid) == {:ok, 1, []}

    monitor = Process.monitor(pid)
    assert Worker.release(pid) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
    assert Worker.find(name) == nil
  end

  test "begins once, for whichever agent comes first", %{name: name} do
    test = self()

    run = fn ->
      send(test, {:ran, Worker.find(name)})
      receive(do: (message -> message))
    end

    pid = start(name, run, 7)
    refute_received {:ran, _found}
    assert Worker.find(name) == {pid, {7, :waiting}}

    # The agent that started it is gone, the next one finds it.
    assert Worker.attach(pid, :waiting) == :ok
    assert_receive {:ran, {^pid, {7, :running}}}

    # So does one after that. The tool doesn't notice.
    assert Worker.attach(pid, :running) == :ok
    send(pid, :result)
    assert report(pid) == :result
    refute_received {:ran, _found}
  end

  test "reports that the work broke, without a stacktrace", %{name: name} do
    pid = start(name, fn -> raise "oops" end)
    assert Worker.begin(pid) == :ok
    assert report(pid) == {:error, {:exit, "** (RuntimeError) oops"}, []}
    assert Process.alive?(pid)
  end

  test "runs the work once, even if two agents have it begin", %{name: name} do
    test = self()
    pid = start(name, fn -> {:ok, send(test, :ran), []} end)
    assert Worker.begin(pid) == :ok
    assert Worker.attach(pid, :waiting) == :ok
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
    assert Worker.begin(pid) == :ok
    assert_receive {:ready, ^pid, ref}
    send(pid, :stray)
    GenServer.cast(pid, :stray)
    send(pid, {:"$gen_call", {test, make_ref()}, :stray})
    for chunk <- 1..3, do: send(pid, {ref, chunk})
    assert report(pid) == {:ok, [1, 2], []}

    assert Worker.attach(pid, :done) == :ok
    assert report(pid) == {:ok, [1, 2], []}
    assert Worker.find(name) == {pid, {:infinity, :done}}
    refute_received _anything
  end

  describe "a monitor tells why it ended" do
    test "before the work", %{name: name} do
      pid = start(name, fn -> :never end)
      monitor = Process.monitor(pid)
      Process.exit(pid, :oops)
      assert Worker.begin(pid) == :ok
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
      assert Worker.begin(pid) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^pid, :oops}
      refute_received _anything
    end
  end

  test "keeps what it works on out of the log if it breaks", %{name: name} do
    job = %{agent: self(), name: name, run: fn -> {:ok, "secret", []} end, deadline: :infinity}
    {:ok, pid} = Worker.start_link(job)
    Process.unlink(pid)
    assert Worker.begin(pid) == :ok
    assert report(pid) == {:ok, "secret", []}
    monitor = Process.monitor(pid)

    log =
      capture_log(fn ->
        # Its supervisor broke, and the tool traps exits.
        send(pid, {:EXIT, self(), :oops})
        assert_receive {:DOWN, ^monitor, :process, ^pid, :oops}
      end)

    assert log =~ inspect(name)
    refute log =~ "secret"
  end

  describe "halt" do
    test "ends work that traps exits", %{name: name} do
      test = self()

      pid =
        start(name, fn ->
          Process.flag(:trap_exit, true)
          send(test, :trapping)
          Process.sleep(:infinity)
        end)

      assert Worker.begin(pid) == :ok
      assert_receive :trapping
      assert Worker.halt({pid, Process.monitor(pid)}, :running) == nil
      refute Process.alive?(pid)
    end

    test "ends the work", %{name: name} do
      pid = start(name, fn -> Process.sleep(:infinity) end)
      assert Worker.begin(pid) == :ok
      assert Worker.halt({pid, Process.monitor(pid)}, :running) == nil
      refute Process.alive?(pid)
    end

    test "returns a result that was there first, and leaves nothing behind", %{name: name} do
      pid = start(name, fn -> {:ok, 1, []} end)
      monitor = Process.monitor(pid)
      assert Worker.begin(pid) == :ok
      assert Worker.attach(pid, :done) == :ok
      queued = fn -> Process.info(self(), :message_queue_len) == {:message_queue_len, 2} end
      wait = fn wait -> if queued.(), do: :ok, else: wait.(wait) end
      wait.(wait)

      assert Worker.halt({pid, monitor}, :running) == {:ok, 1, []}
      refute_received _anything
    end
  end

  describe "halt of one that is done" do
    test "gets a result that nobody took", %{name: name} do
      pid = start(name, fn -> {:ok, 1, []} end)
      assert Worker.begin(pid) == :ok
      assert report(pid) == {:ok, 1, []}
      assert Worker.halt({pid, Process.monitor(pid)}, :done) == {:ok, 1, []}
      refute Process.alive?(pid)
      refute_received _anything
    end

    test "gets none if it is gone", %{name: name} do
      pid = start(name, fn -> {:ok, 1, []} end)
      Process.exit(pid, :kill)
      assert Worker.halt({pid, Process.monitor(pid)}, :done) == nil
      refute_received _anything
    end
  end

  test "tells why a process ended" do
    assert Worker.crashed(:killed) == {:error, {:exit, "killed"}, []}
    crash = {%RuntimeError{message: "oops"}, []}
    assert Worker.crashed(crash) == {:error, {:exit, "** (RuntimeError) oops"}, []}
  end
end
