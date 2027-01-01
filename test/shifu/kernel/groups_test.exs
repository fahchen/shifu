defmodule Shifu.Kernel.GroupsTest do
  # No Session can be brought into some moments, so these are told to the groups by hand.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.Job
  alias Shifu.Kernel.LineForks
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.News
  alias Shifu.Kernel.Queue
  alias Shifu.Kernel.Run
  alias Shifu.Kernel.Runtime
  alias Shifu.SetupHelper

  defmodule Counter do
    use Shifu.Scripted, only: [:apply_entry]
  end

  defp runtime(plugins \\ []) do
    id = "groups #{inspect(make_ref())}"
    {:ok, setup} = SetupHelper.new(id: id, plugins: plugins, tools: %{})

    tape = Shifu.Tape.new(id, Shifu.Tape.Memory)

    %Runtime{
      tape: tape,
      news: News.new(tape),
      line: "main",
      initial: setup.state,
      kernel: setup.state,
      starting?: false,
      forks: %LineForks{session_id: id, line: "main"},
      calls: %Calls{session_id: id, line: "main", config: setup.state.config},
      snapshot_every: 100,
      max_proposals: 100,
      max_run_restarts: 5
    }
  end

  defp with_workers(runtime) do
    name = Names.via({:workers, Runtime.line(runtime)})
    start_supervised!({Task.Supervisor, name: name}, id: make_ref())
    runtime
  end

  # What somebody waits for, and what the thread finds again by itself.
  defp asked,
    do: %Job{about: {:request, {:take, Entry.input_received("m1", "hi")}}, from: {self(), :tag}}

  defp look, do: %Job{about: :look}

  defp in_a_task(fun, job \\ asked()) do
    supervisor = start_supervised!(Task.Supervisor, id: make_ref())
    task = Task.Supervisor.async_nolink(supervisor, fun)
    %{runtime() | group: %Groups{job: job, by: task}}
  end

  # The next look starts the job again.
  defp waits(runtime, jobs) do
    assert %{group: %Groups{by: nil, timer: timer}} = runtime
    assert Enum.map(:queue.to_list(runtime.asked), & &1.about) == Enum.map(jobs, & &1.about)
    assert_receive {:timeout, ^timer, Groups} = over
    assert {:ok, %{group: nil, advancing?: true, asked: asked}} = Groups.news(runtime, over)
    assert asked == runtime.asked
  end

  test "the background Run waits for its supervisor if that is gone" do
    runtime = runtime()
    assert Runtime.open_background(runtime) == runtime
    assert_receive :try_again
  end

  test "a job whose task is ended is started again after a while" do
    runtime = in_a_task(fn -> Process.sleep(:infinity) end)
    Process.exit(runtime.group.by.pid, :kill)
    assert_receive {:DOWN, _ref, :process, _pid, :killed} = down
    assert {:ok, again} = Groups.news(runtime, down)
    waits(again, [asked()])

    # It may be gone before anybody watches it.
    assert {:ok, again} = Groups.news(runtime, put_elem(down, 4, :noproc))
    waits(again, [asked()])
  end

  test "so is one that has lost the process of a plugin" do
    runtime = in_a_task(fn -> :gone end, look())
    assert_receive {ref, :gone} when is_reference(ref)
    assert {:ok, runtime} = Groups.news(runtime, {ref, :gone})
    waits(runtime, [])
    refute_received {:DOWN, _ref, :process, _pid, _reason}
  end

  test "a task that breaks by itself is a mistake in the kernel" do
    runtime = in_a_task(fn -> exit(:oops) end)
    assert_receive {:DOWN, _ref, :process, _pid, :oops} = down
    assert catch_exit(Groups.news(runtime, down)) == {:shifu_kernel, :oops}
  end

  test "nothing else is about it" do
    runtime = in_a_task(fn -> Process.sleep(:infinity) end)

    for message <- [:wake, {make_ref(), :gone}, {:DOWN, make_ref(), :process, self(), :killed}],
        do: assert(Groups.news(runtime, message) == :none)
  end

  test "a job waits for the processes of the plugins, and for the supervisor of the tasks" do
    runtime = runtime([{Counter, apply_entry: fn session, _entry -> session end}])
    assert {:ok, runtime} = Groups.start(with_workers(runtime), asked())
    waits(runtime, [asked()])

    # Also if there is nobody to ask: without that supervisor the Session may be closing.
    assert {:ok, runtime} = Groups.start(runtime(), asked())
    waits(runtime, [asked()])

    runtime = runtime([{Counter, apply_entry: fn session, _entry -> session end}])
    seen = Entry.put_position(Entry.input_received("m1", "hi"), {"main", 1}, DateTime.utc_now())
    behind = %{runtime | behind: {runtime.kernel, [seen]}}
    assert {:ok, runtime} = Groups.start(behind, asked())
    waits(runtime, [asked()])
  end

  describe "the process of a Run" do
    test "is started again if it breaks, and what it was at is found again" do
      runtime = with_workers(runtime())
      workers = Names.via({:workers, Runtime.line(runtime)})
      {:ok, pid} = Run.start(workers, self())
      monitor = Process.monitor(pid)
      runtime = %{runtime | run: {pid, monitor}}

      ref = Run.work(pid, fn -> Process.sleep(:infinity) end)
      at_work = %{runtime | group: %Groups{job: look(), by: {pid, ref}}}
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed} = down
      assert Groups.news(at_work, down) == :none

      assert %{run: {:broken, ^pid}, group: nil, advancing?: true} =
               Runtime.run_broke(at_work, pid)

      # What goes on beside it is not about it.
      beside = %{runtime | group: %Groups{job: asked(), by: nil}}
      assert %{run: {:broken, ^pid}, group: group} = Runtime.run_broke(beside, pid)
      assert group == beside.group
      # One that is over by now.
      assert Runtime.run_broke(beside, self()) == beside
    end

    test "says what came of its work, and passes over what comes too late" do
      workers = start_supervised!(Task.Supervisor)
      {:ok, pid} = Run.start(workers, self())
      send(pid, {make_ref(), {:ok, :late}})
      ref = Run.work(pid, fn -> :found end)
      assert_receive {^ref, :found}

      monitor = Process.monitor(pid)
      assert Run.stop(pid) == :ok
      assert_receive {:DOWN, ^monitor, :process, ^pid, :shutdown}
    end

    test "shows nothing of what it works on" do
      workers = start_supervised!(Task.Supervisor)
      {:ok, pid} = Run.start(workers, self())

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          monitor = Process.monitor(pid)
          whisper = "whisper"
          _ref = Run.work(pid, fn -> String.to_integer(whisper) end)
          assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
          Process.sleep(20)
        end)

      assert log =~ "Last message"
      refute log =~ "whisper"
    end
  end

  test "a fork that is closed refuses what waits, and a stop" do
    lines =
      Lines.add_all(%Lines{}, [
        Entry.put_position(Entry.fork_started({"main", 0}), {"1", 1}, DateTime.utc_now()),
        Entry.put_position(Entry.fork_closed(:closed), {"1", 2}, DateTime.utc_now())
      ])

    runtime = %{
      runtime()
      | line: "1",
        kernel: %{runtime().kernel | lines: lines},
        outdated?: false
    }

    pushed = Runtime.push(runtime, Entry.input_received("m1", "hi"), {self(), :pushed})
    assert %{queue: queue} = Runtime.refuse_pushed(pushed)
    assert Queue.count(queue) == 0
    assert_receive {:pushed, {:rejected, :fork_closed}}

    assert %{stops: []} = Runtime.stop(runtime, Entry.stop_requested(:run), {self(), :stopped})
    assert_receive {:stopped, {:rejected, :fork_closed}}
  end
end
