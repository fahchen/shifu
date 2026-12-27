defmodule Shifu.Kernel.BranchSupervisor do
  @moduledoc """
  The processes of one line of a Session.

      BranchSupervisor         one_for_one
      ├─ Branch                coordinates the line
      ├─ EntryPipelines        ask plugins about entries, and `init`
      ├─ Plugins               the processes that plugins bring along
      └─ ToolRunners           run calls

  They start in that order and end in the reverse one. Each is started again alone,
  so calls and the processes of plugins go on when the branch breaks. When this
  supervisor closes, it doesn't answer, which tells the branch so.

  Killed, it leaves the supervisors below ending what they hold, under the names the
  next ones take. So the next one is started once they are gone, which holds up the
  `Shifu.Kernel.SessionSupervisor` and nothing that they would wait for. One that
  takes longer than 5 seconds is killed.
  """

  use Supervisor

  alias Shifu.Kernel.Branch
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugins

  # In milliseconds, for each of those left by the one before.
  @patience 5_000

  @doc """
  Starts the processes of a line. Takes the options of `Shifu.Kernel.Branch`, and
  `:given` for `Shifu.Kernel.PluginManager`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)
    for part <- [:tool_runners, :plugins, :entry_pipelines], do: gone(Names.whereis({part, id}))
    name = Names.via({:branch_supervisor, id})
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  defp gone(nil), do: :ok

  defp gone(pid) do
    monitor = Process.monitor(pid)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      @patience ->
        Process.exit(pid, :kill)
        gone(pid)
    end
  end

  @impl Supervisor
  def init(opts) do
    id = opts[:id]
    idle = Keyword.take(opts, [:hibernate_after])
    tool_runners = [name: Names.via({:tool_runners, id})] ++ idle

    children = [
      {Branch, opts},
      Supervisor.child_spec({Task.Supervisor, name: Names.via({:entry_pipelines, id})},
        id: :entry_pipelines
      ),
      {Plugins, {id, opts[:given]}},
      # The function of each call goes through it, with the Session as of the request.
      Supervisor.child_spec({DynamicSupervisor, tool_runners}, id: :tool_runners)
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
