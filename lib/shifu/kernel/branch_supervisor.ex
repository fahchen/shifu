defmodule Shifu.Kernel.BranchSupervisor do
  @moduledoc """
  The processes of one line of a Session.

      BranchSupervisor         rest_for_one
      ├─ Thread                coordinates the line
      ├─ Plugins               one Plugin for each, and the processes they bring along
      ├─ Workers               a task for each try of a call or a callback, and one for the group
      │                        of entries that is computed, or the replay of the Tape
      └─ Forks              one BranchSupervisor per fork of this line

  Every line has this, a fork as the main one. `Plugins` has only those processes that
  plugins bring along which the line doesn't share with the one it was opened from.

  They start in that order and end in the reverse one. If one breaks, those after it are
  ended and all of them start again. So without the thread nothing goes on, and the next one
  computes the line from the Tape: forks that weren't done are opened again, and of a call
  that ran nobody knows what it did, unless its tool has it run again. If that happens more
  than 10 times in 5 seconds, the line is given up.

  When this supervisor closes, it doesn't answer, which tells the thread so.

  Killed, it leaves the supervisors below ending what they hold, under the names the
  next ones take. So the next one is started once they are gone, which holds up the
  `Shifu.Kernel.SessionSupervisor` and nothing that they would wait for. One that
  takes longer than 5 seconds is killed.
  """

  use Supervisor

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.Plugins
  alias Shifu.Kernel.Thread

  # In milliseconds, for each of those left by the one before.
  @patience 5_000

  @doc """
  Starts the processes of a line. Takes the options of `Shifu.Kernel.Thread`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    line = line(opts)
    # Its forks first, as when it closes.
    parts = [:forks, :workers, :plugins, :thread]
    for part <- parts, do: gone(Names.whereis({part, line}))
    name = Names.via({:branch_supervisor, line})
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
    line = line(opts)
    idle = Keyword.take(opts, [:hibernate_after])
    workers = [name: Names.via({:workers, line})] ++ idle
    forks = [name: Names.via({:forks, line})] ++ idle

    children = [
      {Thread, opts},
      {Plugins, line},
      Supervisor.child_spec({Task.Supervisor, workers}, id: :workers),
      # Last, so forks are ended first: they may need what is above.
      Supervisor.child_spec({DynamicSupervisor, forks}, id: :forks)
    ]

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 10, max_seconds: 5)
  end

  defp line(opts), do: Names.line(Keyword.fetch!(opts, :id), Keyword.fetch!(opts, :line))
end
