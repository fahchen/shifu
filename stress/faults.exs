# 50 Sessions with tools, processes of plugins and rewinds, while any of their
# processes is killed at random.
#
#     mix run stress/faults.exs [--duration 1800] [--sessions 50] [--ops 40]
#       [--kill-every 700] [--pause 40] [--seed N] [--stall 60] [--limit S] [--log]
#
# `--duration` is in seconds, `--kill-every` the milliseconds between two kills in a
# Session, on average. The seed gives the same choices again, not the same timing.
# A Session passes if, at rest: its Tape has no gap, each call has one outcome on
# each line, no call has run twice, what was answered `:ok` is written, `status/1`
# is what a replay gives, also once it is opened again, and no process is left.

Code.require_file("support.exs", __DIR__)
Code.require_file("workload.exs", __DIR__)

defmodule Stress.Faults do
  @moduledoc """
  Sessions whose processes are killed.
  """

  alias Shifu.Kernel.Names
  alias Stress.Workload

  # Branches: once `Shifu.fork/3` is there, add their processes here and forks to
  # `Stress.Workload.play/3`.
  @kinds [
    :session,
    :agent,
    :tape_writer,
    :branch_supervisor,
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

        with pid when pid != nil <- find(kind, session.id) do
          Process.exit(pid, :kill)
          Workload.add({:killed, kind}, 1)
        end

        kill(session)
    end
  end

  defp find(:plugin_children, id),
    do: Names.whereis({:plugin, id, Enum.random([Stress.Procs, {Stress.Procs, :b}])})

  defp find(:child, id), do: Names.whereis({:child, id, Enum.random([:a, :b])})

  defp find(:call, id) do
    match = [{{{:call, id, :_}, :"$1", :_}, [], [:"$1"]}]
    Shifu.Registry |> Registry.select(match) |> random()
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
