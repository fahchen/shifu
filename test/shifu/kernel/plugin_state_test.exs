defmodule Shifu.Kernel.PluginStateTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.PluginState

  @events [:started, :failed, :ended, :restarted]

  # Every state with what each event makes of it, `nil` if it can't happen.
  @moves %{
    no_processes: [nil, nil, nil, nil],
    starting: [:running, :stopped, nil, nil],
    running: [nil, nil, :stopped, nil],
    stopped: [nil, nil, nil, :starting]
  }

  test "begins with whether there are processes" do
    assert PluginState.new(true) == :starting
    assert PluginState.new(false) == :no_processes
  end

  test "changes only like this" do
    for {state, after_events} <- @moves, {event, next} <- Enum.zip(@events, after_events) do
      expected = if next, do: {:ok, next}, else: :error
      assert {state, event, PluginState.next(state, event)} == {state, event, expected}
    end
  end
end
