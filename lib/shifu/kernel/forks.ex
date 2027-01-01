defmodule Shifu.Kernel.Forks do
  @moduledoc """
  The forks that a line has opened, each under a `Shifu.Kernel.SessionSupervisor`
  of its own.

  A fork keeps its processes while it is idle, until it is closed or the Session ends. When
  they are started, `Shifu.Kernel.ForkFlow` says. Nothing here waits for a fork.
  """

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.SessionSupervisor

  @doc """
  The supervisor of a fork, which is started unless it is there. `opts` are those of
  `Shifu.Kernel.Thread.start_link/1`, `parent` the line it is under.

  It is `:unavailable` while the supervisor of the forks is away, and `{:killed,
  reason}` if somebody killed the fork as it started, which may go well the next time.
  Another error would be the same again: the supervisor of the fork has waited for
  whatever was still ending.
  """
  @spec start(Names.line(), keyword()) ::
          {:ok, pid()} | {:error, term()} | {:killed, term()} | :unavailable
  def start(parent, opts) do
    case DynamicSupervisor.start_child(
           Names.via({:forks, parent}),
           {SessionSupervisor, {:fork, opts}}
         ) do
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
  Ends a fork with everything below it, without waiting for that. Its `Forks`
  would answer nobody else while it ended the fork itself.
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
end
