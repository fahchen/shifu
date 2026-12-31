# 50 Sessions with tools, processes of plugins, rewinds and forks, while any of
# their processes is killed at random, those of forks too.
#
#     mix run stress/faults.exs [--duration 1800] [--sessions 50] [--ops 40]
#       [--kill-every 700] [--pause 40] [--seed N] [--stall 60] [--limit S] [--log]
#
# `--duration` is in seconds, `--kill-every` the milliseconds between two kills in a
# Session, on average. The seed gives the same choices again, not the same timing.
# A Session passes if, at rest: its Tape has no gap, each call has one outcome on
# each line, no call has run twice, what was answered `:ok` is written, `status/1`
# of the main line and of each open fork is what a replay gives, also once it is
# opened again, a fork that has ended has no process, and none is left.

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
             :plugin,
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
        hang: 2_000
      )

    Workload.run(options, &spec(options, &1), &play/1)
    Stress.say("passed: #{inspect(Workload.counts(), limit: :infinity, pretty: true)}")
  end

  defp spec(options, id) do
    {:ok, memory} = Shifu.Tape.Memory.start_link([])
    %{id: id, tape: {Shifu.Tape.Memory, server: memory}, memory: memory, options: options}
  end

  defp play(spec) do
    killer = killer(spec)
    acked = Workload.play(spec, spec.options.ops, fn _spec, _line, _target -> :ok end)
    send(killer, {:enough, self()})

    receive do
      :stopped -> Workload.finish(spec, acked)
    end
  end

  defp killer(spec) do
    spawn_link(fn ->
      Stress.seed(spec.options, {:kills, spec.id})
      kill(spec)
    end)
  end

  defp kill(spec) do
    receive do
      {:enough, from} -> send(from, :stopped)
    after
      :rand.uniform(2 * spec.options.kill_every) ->
        kind = Enum.random(@kinds)

        line = if kind in @of_session, do: spec.id, else: line(spec.id)

        with pid when pid != nil <- find(kind, line) do
          Process.exit(pid, :kill)
          Workload.add({:killed, kind}, 1)
          if is_tuple(line), do: Workload.add(:killed_in_forks, 1)
        end

        kill(spec)
    end
  end

  # The main line, or half of the time one of the forks.
  defp line(id) do
    match = [{{{:branch_supervisor, {id, :"$1"}}, :_, :_}, [], [:"$1"]}]

    case Registry.select(Shifu.Registry, match) do
      [] -> id
      forks -> Enum.random([id, {id, Enum.random(forks)}])
    end
  end

  defp find(kind, line) when kind in [:plugin, :plugin_children],
    do: Names.whereis({kind, line, Enum.random([Stress.Procs, {Stress.Procs, :b}])})

  defp find(:child, line), do: Names.whereis({:child, line, Enum.random([:a, :b, :c])})

  defp find(:call, {id, line}), do: random(calls(id, line))
  defp find(:call, id), do: random(calls(id, "main"))

  # A task that asks plugins about entries, or for `init`.
  defp find(:entry_pipeline, id) do
    with supervisor when supervisor != nil <- Names.whereis({:entry_pipelines, id}),
         do: random(Task.Supervisor.children(supervisor))
  catch
    :exit, _gone -> nil
  end

  defp find(kind, id), do: Names.whereis({kind, id})

  defp calls(id, line) do
    match = [{{{:call, id, {line, :_}}, :"$1", :_}, [], [:"$1"]}]
    Registry.select(Shifu.Registry, match)
  end

  defp random([]), do: nil
  defp random(list), do: Enum.random(list)
end

Stress.Faults.main(System.argv())
