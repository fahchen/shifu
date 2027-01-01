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
# opened again, what each fork has concluded with is on the line it is from, a fork that was
# closed has no process, an idle one gets none when the Session is opened again, and in the end
# none is left.

Code.require_file("support.exs", __DIR__)
Code.require_file("workload.exs", __DIR__)

defmodule Stress.Faults do
  @moduledoc """
  Sessions whose processes are killed.
  """

  alias Shifu.Kernel.Names
  alias Stress.Workload

  @kinds [
    :session,
    :forks,
    :thread,
    :plugins,
    :plugin,
    :plugin_children,
    :child,
    :workers,
    :run,
    :task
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

        line = line(spec.id)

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
    match = [{{{:session, {id, :"$1"}}, :_, :_}, [], [:"$1"]}]

    case Registry.select(Shifu.Registry, match) do
      [] -> id
      forks -> Enum.random([id, {id, Enum.random(forks)}])
    end
  end

  defp find(kind, line) when kind in [:plugin, :plugin_children],
    do: Names.whereis({kind, line, Enum.random([Stress.Procs, {Stress.Procs, :b}])})

  defp find(:child, line), do: Names.whereis({:child, line, Enum.random([:a, :b, :c])})

  # That of the foreground or that of the background.
  defp find(:run, line) do
    with supervisor when supervisor != nil <- Names.whereis({:workers, line}) do
      children = DynamicSupervisor.which_children(supervisor)
      random(for {_id, pid, _type, [Shifu.Kernel.Run]} <- children, is_pid(pid), do: pid)
    end
  catch
    :exit, _gone -> nil
  end

  # One that runs a tool or a callback, computes a group of entries, or replays the Tape.
  defp find(:task, line) do
    with supervisor when supervisor != nil <- Names.whereis({:workers, line}),
         do: random(Task.Supervisor.children(supervisor))
  catch
    :exit, _gone -> nil
  end

  defp find(kind, id), do: Names.whereis({kind, id})

  defp random([]), do: nil
  defp random(list), do: Enum.random(list)
end

Stress.Faults.main(System.argv())
