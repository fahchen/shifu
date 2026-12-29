defmodule Shifu.Kernel.Branches do
  @moduledoc """
  The branches that a line has opened, each under a `Shifu.Kernel.BranchSupervisor`
  of its own.

  To the line that opened it, a branch is what runs a call: the branch reports what
  came of it, and it is ended once that is written. So nothing here waits for a
  branch.
  """

  alias Shifu.Kernel.BranchSupervisor
  alias Shifu.Kernel.Names

  @doc """
  The supervisor of a branch, which is started unless it is there. `opts` are those of
  `Shifu.Kernel.BranchSupervisor.start_link/1`, `parent` the line it is under.

  It is `:unavailable` while the supervisor of the branches is away, and `{:killed,
  reason}` if somebody killed the branch as it started, which may go well the next time.
  Another error would be the same again: the supervisor of the branch has waited for
  whatever was still ending.
  """
  @spec start(Names.line(), keyword()) ::
          {:ok, pid()} | {:error, term()} | {:killed, term()} | :unavailable
  def start(parent, opts) do
    spec = Supervisor.child_spec({BranchSupervisor, opts}, restart: :temporary)

    case DynamicSupervisor.start_child(Names.via({:branches, parent}), spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {if(killed?(reason), do: :killed, else: :error), reason}
    end
  catch
    :exit, _not_there -> :unavailable
  end

  defp killed?({:shutdown, {:failed_to_start_child, _id, reason}}), do: killed?(reason)
  defp killed?(reason), do: reason == :killed

  @doc """
  Ends a branch with everything below it, without waiting for that. Its `Branches`
  would answer nobody else while it ended the branch itself.
  """
  @spec stop(pid()) :: :ok
  def stop(supervisor) do
    {:ok, _pid} =
      Task.start(fn ->
        try do
          Supervisor.stop(supervisor, :shutdown)
        catch
          # It was gone already.
          :exit, _gone -> :ok
        end
      end)

    :ok
  end

  @doc "Ends the branches of a line that are not among those of `open`."
  @spec sweep(Names.line(), String.t(), [String.t()]) :: :ok
  def sweep(parent, session_id, open) do
    # First, as it waits for one that is being started, which has its name after that.
    children = DynamicSupervisor.which_children(Names.via({:branches, parent}))
    wanted = Enum.map(open, &Names.whereis({:branch_supervisor, Names.line(session_id, &1)}))

    for {_id, pid, _type, _modules} <- children,
        pid not in wanted,
        do: stop(pid)

    :ok
  catch
    # It isn't there, so it has none.
    :exit, _not_there -> :ok
  end
end
