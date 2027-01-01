defmodule Shifu.Kernel.PluginStateTest do
  use ExUnit.Case, async: true

  alias Shifu.Kernel.PluginState

  test "starts with the processes, if there are any" do
    assert PluginState.new(true) == :starting
    assert PluginState.new(false) == :no_processes
  end

  test "moves on with what happens to the processes" do
    moves = %{
      {:starting, :started} => {:ok, :running},
      {:starting, :failed} => {:ok, :stopped},
      {:running, :ended} => {:ok, :stopped},
      {:running, :failed} => {:ok, :stopped}
    }

    for state <- [:no_processes, :starting, :running, :stopped],
        event <- [:started, :failed, :ended] do
      assert PluginState.next(state, event) == Map.get(moves, {state, event}, :error)
    end
  end
end
