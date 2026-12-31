defmodule Shifu.Kernel.GroupsTest do
  # No Session can be brought into some moments, so these are told to the groups by hand.
  # There are no processes of this Session.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Shifu.Entry
  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.News
  alias Shifu.Kernel.Runtime
  alias Shifu.SetupHelper

  defmodule Counter do
    use Shifu.Scripted, only: [:apply_entry]
  end

  defp runtime(plugins \\ []) do
    id = "groups"
    {:ok, setup} = SetupHelper.new(id: id, plugins: plugins, tools: %{})

    tape = Shifu.Tape.new(id, Shifu.Tape.Memory)

    %Runtime{
      tape: tape,
      news: News.new(tape),
      line: "main",
      initial: setup.state,
      kernel: setup.state,
      starting?: false,
      calls: %Calls{session_id: id, line: "main", config: setup.state.config},
      snapshot_every: 100,
      max_proposals: 100
    }
  end

  defp going_on(fun) do
    supervisor = start_supervised!(Task.Supervisor, id: make_ref())
    task = Task.Supervisor.async_nolink(supervisor, fun)
    %{runtime() | group: %Groups{task: task, job: & &1, then: & &1, again: & &1}}
  end

  defp waits(runtime) do
    assert %{group: %Groups{task: nil, timer: timer}} = runtime
    assert timer != nil
    assert_receive :resume_group
  end

  test "a group whose task is ended starts over after a while" do
    runtime = going_on(fn -> Process.sleep(:infinity) end)
    Process.exit(runtime.group.task.pid, :kill)
    assert_receive {:DOWN, _ref, :process, _pid, :killed} = down
    assert {:ok, again} = Groups.news(runtime, down)
    waits(again)

    # It may be gone before anybody watches it.
    assert {:ok, again} = Groups.news(runtime, put_elem(down, 4, :noproc))
    waits(again)
  end

  test "so does one that has lost the process of a plugin" do
    runtime = going_on(fn -> :gone end)
    assert_receive {ref, :gone} when is_reference(ref)
    assert {:ok, runtime} = Groups.news(runtime, {ref, :gone})
    waits(runtime)
    refute_received {:DOWN, _ref, :process, _pid, _reason}
  end

  test "a task that breaks by itself is a mistake in the kernel" do
    runtime = going_on(fn -> exit(:oops) end)
    assert_receive {:DOWN, _ref, :process, _pid, :oops} = down
    assert catch_exit(Groups.news(runtime, down)) == {:shifu_kernel, :oops}
  end

  test "nothing else is about it" do
    runtime = going_on(fn -> Process.sleep(:infinity) end)

    for message <- [:wake, {make_ref(), :gone}, {:DOWN, make_ref(), :process, self(), :killed}],
        do: assert(Groups.news(runtime, message) == :none)
  end

  test "a group waits for the processes of the plugins, and for the supervisor of the tasks" do
    runtime = runtime([{Counter, apply_entry: fn session, _entry -> session end}])
    never = fn _nothing -> flunk("nobody can be asked") end
    waits(Groups.run(runtime, [:apply_entry], never, never))
    # Also if there is nobody to ask: without that supervisor the Session may be closing.
    waits(Groups.run(runtime(), [:apply_entry], never, never))

    seen = Entry.put_position(Entry.input_received("m1", "hi"), {"main", 1}, DateTime.utc_now())
    behind = %{runtime | behind: {runtime.kernel, [seen]}}
    waits(Groups.run(behind, [:apply_entry], never, never))
  end
end
