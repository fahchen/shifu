defmodule Shifu.Kernel.ExecutionTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Execution
  alias Shifu.Kernel.Names
  alias Shifu.PluginCrash

  @moduletag :capture_log

  setup do
    %{supervisor: start_supervised!(Task.Supervisor)}
  end

  # Each try tells the test, and ends as that says.
  defp start(supervisor, fields \\ []) do
    test = self()

    run = fn try ->
      send(test, {:try, try, self()})
      receive(do: ({:return, outcome} -> outcome))
    end

    job = %{
      id: "job",
      run: run,
      timeout: :infinity,
      max_retries: 0,
      retry_delay: 0,
      max_retry_delay: 60_000
    }

    Execution.start(supervisor, Map.merge(job, Map.new(fields)))
  end

  defp trying(number) do
    assert_receive {:try, ^number, pid}
    pid
  end

  # What the next message that is about it says.
  defp news(execution) do
    receive do
      {:try, _number, _pid} = message ->
        news = news(execution)
        send(self(), message)
        news

      message ->
        with :none <- Execution.news(execution, message), do: news(execution)
    after
      2_000 -> flunk("nothing about it")
    end
  end

  defp ends(execution, try, outcome) do
    send(trying(try), {:return, outcome})
    news(execution)
  end

  defp dead(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
  end

  test "ends with what the function returns", %{supervisor: supervisor} do
    execution = start(supervisor)
    assert Execution.news(execution, :something_else) == :none
    assert ends(execution, 1, {:ok, 1, []}) == {:done, {:ok, 1, []}}
    # Nothing of the task is left in the mailbox.
    refute_received _anything
  end

  describe "a failure" do
    test "is the end without another try", %{supervisor: supervisor} do
      assert supervisor |> start() |> ends(1, {:error, :no, []}) == {:done, {:error, :no, []}}
    end

    test "is told, and tried again as often as it may be", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 2)
      assert {:retrying, :one, execution} = ends(execution, 1, {:error, :one, []})
      assert {:goes_on, execution} = news(execution)
      assert {:retrying, :two, execution} = ends(execution, 2, {:error, :two, []})
      assert {:goes_on, execution} = news(execution)
      # The last one has no need of what it runs any more.
      assert execution.job.run == nil
      assert ends(execution, 3, {:error, :three, []}) == {:done, {:error, :three, []}}
      refute_received _anything
    end

    test "may be followed by a success", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1)
      assert {:retrying, :one, execution} = ends(execution, 1, {:error, :one, []})
      assert {:goes_on, execution} = news(execution)
      assert ends(execution, 2, {:ok, 2, []}) == {:done, {:ok, 2, []}}
    end

    test "is only what is an error", %{supervisor: supervisor} do
      for outcome <- [{:unknown, :no_answer, []}, {:ok, nil, []}] do
        execution = start(supervisor, max_retries: 1)
        assert ends(execution, 1, outcome) == {:done, outcome}
      end
    end

    test "may say that another try is of no use", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1)
      outcome = {:error, {:no_retry, :wrong_key}, []}
      assert ends(execution, 1, outcome) == {:done, outcome}
    end
  end

  test "that nobody waits for any more has no other try, though it broke before",
       %{supervisor: supervisor} do
    execution = start(supervisor, max_retries: 1)
    Process.exit(trying(1), :kill)
    assert {:gone, :killed, execution} = news(execution)
    assert {:goes_on, execution} = Execution.interrupt(execution)
    assert Execution.broke(execution, :killed) == {:done, {:interrupted, 1, []}}
  end

  test "that nobody waits for any more doesn't wait for its next try", %{supervisor: supervisor} do
    execution = start(supervisor, max_retries: 1, retry_delay: 60_000)
    assert {:retrying, :one, execution} = ends(execution, 1, {:error, :one, []})
    assert Execution.interrupt(execution) == {:done, {:interrupted, 1, []}}
  end

  describe "the wait for the next try" do
    # How long it waits after each of the failures.
    defp waits(supervisor, fields, reasons) do
      execution = start(supervisor, [max_retries: length(reasons)] ++ fields)

      reasons
      |> Enum.with_index(1)
      |> Enum.map_reduce(execution, fn {reason, try}, execution ->
        assert {:retrying, ^reason, waiting} = ends(execution, try, {:error, reason, []})
        left = Process.read_timer(waiting.timer)
        # As if that was over.
        Process.cancel_timer(waiting.timer)
        again = Execution.news(waiting, {:timeout, waiting.timer, Execution})
        assert {:goes_on, execution} = again
        {left, execution}
      end)
      |> elem(0)
    end

    defp about(ms), do: (ms - 1_000)..ms

    test "doubles, up to a longest one", %{supervisor: supervisor} do
      fields = [retry_delay: 10_000, max_retry_delay: 35_000]
      assert [one, two, three, four] = waits(supervisor, fields, [:a, :b, :c, :d])
      assert one in about(10_000)
      assert two in about(20_000)
      assert three in about(35_000)
      assert four in about(35_000)
    end

    test "is never shorter than the first one", %{supervisor: supervisor} do
      fields = [retry_delay: 10_000, max_retry_delay: 5_000]
      assert [one, two] = waits(supervisor, fields, [:a, :b])
      assert one in about(10_000)
      assert two in about(10_000)
    end

    test "is as long as the reason asks for", %{supervisor: supervisor} do
      fields = [retry_delay: 10_000, max_retry_delay: 30_000]
      reasons = [{:retry_after, 30_000, :limit}, {:retry_after, 1, :limit}]
      assert [one, two] = waits(supervisor, fields, reasons)
      assert one in about(30_000)
      assert two in about(20_000)
    end

    test "doesn't begin if that is too long", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1, max_retry_delay: 30_000)
      outcome = {:error, {:retry_after, 30_001, :limit}, []}
      assert ends(execution, 1, outcome) == {:done, outcome}
    end
  end

  describe "the time limit" do
    test "ends the try, which is a failure", %{supervisor: supervisor} do
      execution = start(supervisor, timeout: 30, max_retries: 1)
      first = trying(1)
      assert {:goes_on, execution} = news(execution)
      assert {:retrying, :timeout, execution} = news(execution)
      refute Process.alive?(first)
      # The next one has as much time, from when it begins.
      assert {:goes_on, execution} = news(execution)
      trying(2)
      assert {:goes_on, execution} = news(execution)
      assert news(execution) == {:done, {:error, :timeout, []}}
    end

    test "doesn't take a result back that was there first", %{supervisor: supervisor} do
      execution = start(supervisor, timeout: 60_000)
      worker = trying(1)
      send(worker, {:return, {:ok, 1, []}})
      dead(worker)
      over = {:timeout, execution.timer, Execution}
      assert {:goes_on, execution} = Execution.news(execution, over)
      assert news(execution) == {:done, {:ok, 1, []}}
    end

    test "can be shorter from now on, and may be over by that", %{supervisor: supervisor} do
      execution = start(supervisor, timeout: 60_000)
      trying(1)
      execution = Execution.set_timeout(execution, 1)
      assert {:goes_on, execution} = news(execution)
      assert news(execution) == {:done, {:error, :timeout, []}}
    end

    test "can be longer, or gone, and the try goes on", %{supervisor: supervisor} do
      execution = start(supervisor, timeout: 1_000)
      worker = trying(1)
      longer = Execution.set_timeout(execution, 60_000)
      assert Process.read_timer(longer.timer) in 58_000..60_000
      assert Process.read_timer(execution.timer) == false
      none = Execution.set_timeout(longer, :infinity)
      assert none.timer == nil
      send(worker, {:return, {:ok, 1, []}})
      assert news(none) == {:done, {:ok, 1, []}}
    end

    test "that is changed during the wait is for the tries to come", %{supervisor: supervisor} do
      execution = start(supervisor, timeout: 60_000, max_retries: 1)
      assert {:retrying, :one, execution} = ends(execution, 1, {:error, :one, []})
      execution = Execution.set_timeout(execution, 30)
      assert {:goes_on, execution} = news(execution)
      trying(2)
      assert {:goes_on, execution} = news(execution)
      assert news(execution) == {:done, {:error, :timeout, []}}
    end
  end

  describe "a stop" do
    test "ends the work, whatever that traps", %{supervisor: supervisor} do
      test = self()

      run = fn 1 ->
        Process.flag(:trap_exit, true)
        send(test, {:try, 1, self()})
        Process.sleep(:infinity)
      end

      execution = start(supervisor, run: run, max_retries: 5)
      worker = trying(1)
      assert {:goes_on, execution} = Execution.stop(execution)
      # Another one changes nothing.
      assert {:goes_on, execution} = Execution.stop(execution)
      assert news(execution) == {:done, {:cancelled, nil, []}}
      refute Process.alive?(worker)
      refute_received _anything
    end

    test "during the wait is the end at once", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1, retry_delay: 60_000)
      assert {:retrying, :one, execution} = ends(execution, 1, {:error, :one, []})
      assert Execution.stop(execution) == {:done, {:cancelled, nil, []}}
      assert Process.read_timer(execution.timer) == false
    end

    test "leaves a result that was there first", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1)
      worker = trying(1)
      send(worker, {:return, {:error, :oops, []}})
      dead(worker)
      assert {:goes_on, execution} = Execution.stop(execution)
      # There is no other try, though.
      assert news(execution) == {:done, {:error, :oops, []}}
    end

    test "leaves a time limit that was over first", %{supervisor: supervisor} do
      execution = start(supervisor, timeout: 1, max_retries: 1)
      assert {:goes_on, execution} = news(execution)
      assert {:goes_on, execution} = Execution.stop(execution)
      assert news(execution) == {:done, {:error, :timeout, []}}
    end
  end

  describe "a task that dies" do
    test "leaves it open whether something broke", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1)
      Process.exit(trying(1), :kill)
      assert {:gone, :killed, execution} = news(execution)
      killed = {:exit, "killed"}
      assert {:retrying, ^killed, execution} = Execution.broke(execution, :killed)
      assert {:goes_on, execution} = news(execution)
      assert ends(execution, 2, {:ok, 2, []}) == {:done, {:ok, 2, []}}
    end

    test "with a process it is linked to says why", %{supervisor: supervisor} do
      test = self()

      run = fn 1 ->
        send(test, {:try, 1, self()})
        spawn_link(fn -> exit(:oops) end)
        Process.sleep(:infinity)
      end

      execution = start(supervisor, run: run)
      assert {:gone, :oops, execution} = news(execution)
      assert Execution.broke(execution, :oops) == {:done, {:error, {:exit, ":oops"}, []}}
    end

    test "isn't tried again if a stop has come by then", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1)
      Process.exit(trying(1), :kill)
      assert {:gone, :killed, execution} = news(execution)
      assert {:goes_on, execution} = Execution.stop(execution)
      outcome = {:error, {:exit, "killed"}, []}
      assert Execution.broke(execution, :killed) == {:done, outcome}
    end
  end

  describe "without its supervisor" do
    test "it waits for that, and counts no try" do
      name = Names.via({:workers, "#{__MODULE__} #{System.unique_integer()}"})
      execution = start(name)
      assert execution.state == :blocked
      assert {:goes_on, %{state: :blocked} = execution} = news(execution)
      start_supervised!({Task.Supervisor, name: name}, id: name)
      assert {:goes_on, execution} = news(execution)
      assert ends(execution, 1, {:ok, 1, []}) == {:done, {:ok, 1, []}}
    end

    test "a stop ends it" do
      name = Names.via({:workers, "#{__MODULE__} #{System.unique_integer()}"})
      assert name |> start() |> Execution.stop() == {:done, {:cancelled, nil, []}}
    end
  end

  test "can be killed in any state", %{supervisor: supervisor} do
    execution = start(supervisor, timeout: 60_000)
    worker = trying(1)
    assert Execution.kill(execution) == :ok
    dead(worker)
    assert Process.read_timer(execution.timer) == false

    execution = start(supervisor, max_retries: 1, retry_delay: 60_000)
    assert {:retrying, :one, execution} = ends(execution, 1, {:error, :one, []})
    assert Execution.kill(execution) == :ok
    assert Process.read_timer(execution.timer) == false
  end

  describe "a callback" do
    @blame %PluginCrash{plugin: Enum, callback: :map, about: :input_received, reason: nil}

    test "that takes too long is the crash of its plugin", %{supervisor: supervisor} do
      execution = start(supervisor, timeout: 20, blame: @blame)
      assert {:goes_on, execution} = news(execution)
      assert news(execution) == {:done, {:error, %{@blame | reason: :timeout}, []}}
    end

    test "that takes its task down is that, too", %{supervisor: supervisor} do
      execution = start(supervisor, max_retries: 1, blame: @blame)
      Process.exit(trying(1), :kill)
      assert {:gone, :killed, execution} = news(execution)
      crash = %{@blame | reason: {:exit, :killed}}
      assert {:retrying, ^crash, execution} = Execution.broke(execution, :killed)
      assert {:goes_on, execution} = news(execution)
      assert ends(execution, 2, {:ok, 2, []}) == {:done, {:ok, 2, []}}
    end
  end

  test "can begin with the next try before its time", %{supervisor: supervisor} do
    execution = start(supervisor, max_retries: 1, retry_delay: 60_000)
    assert Execution.retry_now(execution) == execution
    assert {:retrying, :one, waits} = ends(execution, 1, {:error, :one, []})
    execution = Execution.retry_now(waits)
    assert Process.read_timer(waits.timer) == false
    assert ends(execution, 2, {:error, :two, []}) == {:done, {:error, :two, []}}
  end

  test "tells why a process ended" do
    assert Execution.crashed(:killed) == {:error, {:exit, "killed"}, []}
    crash = {%RuntimeError{message: "oops"}, []}
    assert Execution.crashed(crash) == {:error, {:exit, "** (RuntimeError) oops"}, []}
  end

  test "ends the tasks whose owner is gone", %{supervisor: supervisor} do
    test = self()

    owner =
      spawn(fn ->
        task = Task.Supervisor.async_nolink(supervisor, fn -> Process.sleep(:infinity) end)
        send(test, {:orphan, task.pid})
      end)

    assert_receive {:orphan, orphan}
    monitor = Process.monitor(owner)
    assert_receive {:DOWN, ^monitor, :process, ^owner, _reason}
    mine = Task.Supervisor.async_nolink(supervisor, fn -> Process.sleep(:infinity) end)

    monitor = Process.monitor(orphan)
    assert Execution.end_orphans(supervisor) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^orphan, :killed}
    assert Process.alive?(mine.pid)
  end

  test "waits for a task that doesn't say yet who owns it", %{supervisor: supervisor} do
    {gone, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^gone, _reason}

    # Children like a task that has not got its function: without `$callers`.
    silent =
      Supervisor.child_spec({Agent, fn -> Process.delete(:"$callers") end}, restart: :temporary)

    {:ok, orphan} = DynamicSupervisor.start_child(supervisor, silent)
    {:ok, leaving} = DynamicSupervisor.start_child(supervisor, silent)

    sweeper =
      Task.async(fn ->
        receive do: (:go -> Execution.end_orphans(supervisor))
      end)

    session = :trace.session_create(:end_orphans, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.process(session, sweeper.pid, true, [:call])
    1 = :trace.function(session, {Process, :sleep, 1}, true, [])
    send(sweeper.pid, :go)
    # It waits, so it has looked at both.
    assert_receive {:trace, _sweeper, :call, {Process, :sleep, [1]}}

    monitor = Process.monitor(orphan)
    :ok = Agent.stop(leaving)

    :ok =
      Agent.update(orphan, fn state -> with nil <- Process.put(:"$callers", [gone]), do: state end)

    assert Task.await(sweeper) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^orphan, :killed}
  end
end
