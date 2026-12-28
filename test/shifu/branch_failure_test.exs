defmodule Shifu.BranchFailureTest do
  @moduledoc "Branches of which a supervisor or the storage fails."

  use Shifu.SessionCase, async: true

  import Shifu.Forked

  alias Shifu.Forked
  alias Shifu.Kernel.Names

  setup do
    %{toolbox: Forked.toolbox(self())}
  end

  defp open(context),
    do: start(context, plugins: Forked.plugins(), toolbox: context.toolbox)

  # A branch whose model waits until the test says what to answer.
  defp running(context, agent, id, opts \\ []) do
    :ok = Shifu.fork(agent, "wait #{id}", [id: id, from: 0] ++ opts)
    assert_receive {:waiting, ^id, model, _context}, 2_000
    {model, name(context, id)}
  end

  test "a branch that is given up takes those below with it", context do
    agent = open(context)
    {_model, outer} = running(context, agent, "a")
    {_model, inner} = running(context, agent, "b", branch: outer)

    Process.exit(Names.whereis({:branch_supervisor, {context.id, outer}}), :kill)
    assert {:error, _reason} = await(fn -> outcome(context, "a") end)

    assert Shifu.status(agent, branch: inner) == {:rejected, :branch_finished}
    assert Map.get(Shifu.status(agent), :branches, %{}) == %{}

    # From the Tape alone, too.
    :ok = Shifu.close_session(context.id)
    agent = open(context)
    assert Shifu.status(agent, branch: inner) == {:rejected, :branch_finished}
    assert Map.get(Shifu.status(agent), :branches, %{}) == %{}
  end
end
