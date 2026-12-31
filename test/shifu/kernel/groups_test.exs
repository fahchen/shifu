defmodule Shifu.Kernel.GroupsTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Groups
  alias Shifu.Kernel.Runtime
  alias Shifu.SetupHelper

  # A supervisor of tasks can be killed before a task of a group gets to a plugin. No
  # Session can be brought into that moment, so this is told to the groups by hand.
  test "a group whose task is ended before it gets to a plugin starts over" do
    id = "groups news"
    {:ok, setup} = SetupHelper.new(id: id, plugins: [], tools: %{})
    supervisor = start_supervised!(Task.Supervisor, restart: :temporary)
    task = EntryPipeline.start(supervisor, fn -> Process.sleep(:infinity) end, %{})
    Process.exit(task.task.pid, :kill)
    assert_receive {:DOWN, _ref, :process, _pid, :killed} = down

    group = %Groups{task: task, job: & &1, then: & &1, again: & &1}

    runtime = %Runtime{
      line: "main",
      initial: setup.state,
      kernel: setup.state,
      starting?: false,
      calls: %Calls{session_id: id, line: "main", config: setup.state.config},
      snapshot_every: 100,
      max_proposals: 100,
      group: group
    }

    # There is no supervisor of this Session, so it waits for one.
    assert {:ok, %{group: %Groups{task: nil}}} = Groups.news(runtime, down)
    assert_receive :resume_group
  end
end
