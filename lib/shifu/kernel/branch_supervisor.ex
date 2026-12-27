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
  """

  use Supervisor

  alias Shifu.Kernel.Branch
  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugins

  @doc """
  Starts the processes of a line. Takes the options of `Shifu.Kernel.Branch`, and
  `:given` for `Shifu.Kernel.PluginManager`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    name = Names.via({:branch_supervisor, Keyword.fetch!(opts, :id)})
    Supervisor.start_link(__MODULE__, opts, name: name)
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
