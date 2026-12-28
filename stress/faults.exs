# 50 Sessions with tools, processes of plugins, rewinds and branches, while any of
# their processes is killed at random, those of branches too.
#
#     mix run stress/faults.exs [--duration 1800] [--sessions 50] [--ops 40]
#       [--kill-every 700] [--pause 40] [--seed N] [--stall 60] [--limit S] [--log]
#
# `--duration` is in seconds, `--kill-every` the milliseconds between two kills in a
# Session, on average. The seed gives the same choices again, not the same timing.
# A Session passes if, at rest: its Tape has no gap, each call has one outcome on
# each line, no call has run twice, what was answered `:ok` is written, `status/1`
# of the main line and of each open branch is what a replay gives, also once it is
# opened again, a branch that has ended has no process, and none is left.

Code.require_file("support.exs", __DIR__)
Code.require_file("workload.exs", __DIR__)

defmodule Stress.Faults do
  @moduledoc """
  Sessions whose processes are killed.
  """

  alias Shifu.Kernel.Names
  alias Stress.Workload

  # The first three are of the Session, each line has the others.
  @of_session [:session, :agent, :tape_writer]

  @kinds @of_session ++
           [
             :branch_supervisor,
             :branches,
             :branch,
             :entry_pipelines,
             :entry_pipeline,
             :plugins,
             :plugin_manager,
             :plugin_children,
             :child,
             :tool_runners,
             :call
           ]

  @spec main([String.t()]) :: :ok
  def main(argv) do
    options =
      Stress.options(argv,
        duration: 1_800,
        sessions: 50,
        ops: 40,
        kill_every: 700,
        pause: 40,
        hang: 2_000,
        storage_timeout: 5_000
      )

    Workload.run(options, &session(options, &1), &play/1)
    Stress.say("passed: #{inspect(Workload.counts(), limit: :infinity, pretty: true)}")
  end

  defp session(options, id) do
    {:ok, memory} = Shifu.Tape.Memory.start_link([])
    %{id: id, tape: {Shifu.Tape.Memory, server: memory}, memory: memory, options: options}
  end

  defp play(session) do
    killer = killer(session)
    acked = Workload.play(session, session.options.ops, fn _session, _agent, _target -> :ok end)
    send(killer, {:enough, self()})

    receive do
      :stopped -> Workload.finish(session, acked)
    end
  end

  defp killer(session) do
    spawn_link(fn ->
      Stress.seed(session.options, {:kills, session.id})
      kill(session)
    end)
  end

  defp kill(session) do
    receive do
      {:enough, from} -> send(from, :stopped)
    after
      :rand.uniform(2 * session.options.kill_every) ->
        kind = Enum.random(@kinds)

        line = if kind in @of_session, do: session.id, else: line(session.id)

        with pid when pid != nil <- find(kind, line) do
          Process.exit(pid, :kill)
          Workload.add({:killed, kind}, 1)
          if is_tuple(line), do: Workload.add(:killed_in_branches, 1)
        end

        kill(session)
    end
  end

  # The main line, or half of the time one of the branches.
  defp line(id) do
    match = [{{{:branch_supervisor, {id, :"$1"}}, :_, :_}, [], [:"$1"]}]

    case Registry.select(Shifu.Registry, match) do
      [] -> id
      branches -> Enum.random([id, {id, Enum.random(branches)}])
    end
  end

  defp find(:plugin_children, line),
    do: Names.whereis({:plugin, line, Enum.random([Stress.Procs, {Stress.Procs, :b}])})

  defp find(:child, line), do: Names.whereis({:child, line, Enum.random([:a, :b, :c])})

  defp find(:call, line) do
    calls =
      for {{:call, ^line, _call}, pid} <-
            Registry.select(Shifu.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]),
          do: pid

    random(calls)
  end

  # A task that asks plugins about entries, or for `init`.
  defp find(:entry_pipeline, id) do
    with supervisor when supervisor != nil <- Names.whereis({:entry_pipelines, id}),
         do: random(Task.Supervisor.children(supervisor))
  catch
    :exit, _gone -> nil
  end

  defp find(kind, id), do: Names.whereis({kind, id})

  defp random([]), do: nil
  defp random(list), do: Enum.random(list)
end

Stress.Faults.main(System.argv())
