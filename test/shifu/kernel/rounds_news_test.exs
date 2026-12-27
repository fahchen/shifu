defmodule Shifu.Kernel.RoundsNewsTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.Calls
  alias Shifu.Kernel.EntryPipeline
  alias Shifu.Kernel.Rounds
  alias Shifu.Kernel.Runtime
  alias Shifu.Kernel.Subscribers
  alias Shifu.SetupHelper
  alias Shifu.Tape

  # A supervisor of tasks can be killed before a task of a round gets to a plugin. No
  # Session can be brought into that moment, so this is told to the rounds by hand.
  test "a round whose task is ended before it gets to a plugin starts over" do
    id = "rounds news"
    {:ok, setup} = SetupHelper.new(id: id, plugins: [], tools: %{})
    supervisor = start_supervised!(Task.Supervisor, restart: :temporary)
    task = EntryPipeline.start(supervisor, fn -> Process.sleep(:infinity) end, %{})
    Process.exit(task.task.pid, :kill)
    assert_receive {:DOWN, _ref, :process, _pid, :killed} = down

    round = %Rounds{task: task, job: & &1, then: & &1, again: & &1}

    runtime = %Runtime{
      initial: setup.state,
      kernel: setup.state,
      starting?: false,
      tape: Tape.new(id, {Tape.Memory, server: self()}),
      subscribers: Subscribers.new(id),
      calls: %Calls{session_id: id, tools: %{}},
      snapshot_every: 100,
      max_proposals: 100,
      round: round
    }

    # There is no supervisor of this Session, so it waits for one.
    assert {:ok, %{round: %Rounds{task: nil}}} = Rounds.news(runtime, down)
    assert_receive :resume_round
  end
end
