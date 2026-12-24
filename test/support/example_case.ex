defmodule Shifu.ExampleCase do
  @moduledoc """
  For tests that play a Session with `Shifu.World` and break it on the way.
  """

  use ExUnit.CaseTemplate

  alias Shifu.FaultyTape
  alias Shifu.Flaky
  alias Shifu.Invariants
  alias Shifu.Kernel.Names
  alias Shifu.Tape
  alias Shifu.World

  # A Session of a scenario has between 5 and 40 groups. What breaks later than
  # its last one breaks nothing.
  @appends 16

  # What else happens differs from seed to seed.
  @seeds 3

  using do
    quote do
      import Shifu.ExampleCase
      @moduletag :capture_log
    end
  end

  @doc """
  Plays a scenario over and over. Each time something else happens right after a
  group is written, before the agent gets to act on it: the agent breaks, or all
  processes of the Session do, or a stop arrives. That is tried with the first
  group, the second and so on. Returns what is wrong.

  Takes the options of `Shifu.World.play/1`. The Tapes are in memory, unless
  there is a `:tape`. With `:faults` there is also a `Shifu.Flaky` that breaks that
  many times.
  """
  @spec break_everywhere([module() | {module(), keyword()}], keyword()) :: [term()]
  def break_everywhere(plugins, scenario) do
    walks =
      for what <- [:kill_agent, :kill_session, :stop], group <- 1..@appends, do: {what, group}

    for(break <- [:nothing | walks], seed <- 1..@seeds, do: {break, seed})
    |> Task.async_stream(&problems(plugins, scenario, &1), ordered: false, timeout: 60_000)
    |> Enum.flat_map(fn {:ok, problems} -> problems end)
  end

  defp problems(plugins, scenario, {break, seed}) do
    id = "#{inspect(break)} #{System.unique_integer([:positive])}"
    {:ok, server} = Tape.Memory.start_link([])
    {:ok, faults} = FaultyTape.start_link([])
    plan(faults, id, break)

    {count, scenario} = Keyword.pop(scenario, :faults, 0)
    plugins = Enum.concat(plugins, flaky(count))
    {{adapter, opts}, scenario} = Keyword.pop(scenario, :tape, {Tape.Memory, server: server})
    tape = {FaultyTape, [adapter: adapter, faults: faults] ++ opts}
    seed = :erlang.phash2({scenario, break, seed})
    played = World.play([id: id, plugins: plugins, tape: tape, seed: seed] ++ scenario)

    for problem <- Invariants.check(played, Enum.map(plugins, &name/1)),
        do: {break, problem, Enum.map_join(played.entries, "\n", &show/1)}
  end

  defp flaky(0), do: []

  defp flaky(count) do
    {:ok, faults} = Flaky.start_link(count)
    [{Flaky, faults: faults, timeout: 20}]
  end

  defp show(entry), do: "#{entry.position} #{entry.type} #{inspect(entry.data)}"

  defp name(spec), do: with({plugin, _opts} <- spec, do: plugin)

  defp plan(_faults, _id, :nothing), do: :ok

  defp plan(faults, id, {what, group}),
    do: FaultyTape.after_group(faults, group, fn -> strike(what, id) end)

  # Runs in the agent.
  defp strike(:kill_agent, _id), do: Process.exit(self(), :kill)

  defp strike(:kill_session, id) do
    Process.exit(Names.whereis({:session, id}), :kill)
    Process.exit(self(), :kill)
  end

  # The stop is there before anything the agent sends itself.
  defp strike(:stop, id) do
    {:message_queue_len, waiting} = Process.info(self(), :message_queue_len)
    spawn(fn -> Shifu.stop(Shifu.agent(id), "right now", :run) end)
    arrived(waiting)
  end

  defp arrived(waiting) do
    with {:message_queue_len, ^waiting} <- Process.info(self(), :message_queue_len),
         do: arrived(waiting)
  end
end
